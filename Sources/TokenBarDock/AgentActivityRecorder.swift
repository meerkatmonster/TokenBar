import Foundation
import TokenBarPauseKit

// MARK: - Daily peak of concurrently active agents

/// Today's peak of concurrently active Orca agents, kept per local day for about 90 days.
///
/// Orca keeps no concurrency history, so Token Bar records what it sees while it runs:
/// - **Seeding.** The first reading after launch (or after a pause in polling) counts the agents active now, dated
///   from the latest of their state start times: they have all been active together since then. That gives the
///   right figure for agents still running; agents that started and finished while Token Bar was not looking are
///   missed, which is why the panel says the peak counts while Token Bar runs.
/// - **Midnight.** When readings run on across local midnight, the new day starts from the count active at the
///   last reading of the old one, dated midnight.
/// - **Clock changes.** A reading never dates a peak before the previous reading or before its own day began, and a
///   clock turned back simply starts a fresh run of readings, so no peak is dated in the future or in the wrong day.
///
/// Stored in `~/Library/Application Support/Best Dock Energy/agent-activity.json` (folder 0700, file 0600) with the same
/// hardened read and atomic write as the capacity history. It is written when the peak changes, on `stop()`, and on
/// SIGTERM once ``saveOnTerminationSignal()`` (or `CapacityRecorder.saveOnTerminationSignal()`) has been called.
/// It holds counts and times only.
@MainActor
public final class AgentActivityRecorder {
    public private(set) var history: AgentActivityHistory

    private let fileURL: URL?
    private let calendar: Calendar
    private let trace: (@MainActor (AgentActivityRecorderEvent) -> Void)?
    /// Serial: every write runs here in the order it was asked for.
    let queue = DispatchQueue(label: "TokenBarDock.AgentActivityRecorder", qos: .utility)

    /// The previous reading, while readings run on without a gap.
    private var lastReading: (count: Int, at: Date)?
    /// Changes made, the count covered by the newest queued write, and the count known to be on disk.
    private var changeCount = 0
    private var queuedCount = 0
    private var savedCount = 0
    private var reportedFailure: CapacitySaveFailure?
    /// Bumped by `stop()`, so a queued save finishing afterwards does not overwrite what `stop()` settled.
    private var generation = 0

    /// The longest pause between two readings that still counts as one run. The feed polls at least every minute.
    static let maximumReadingGap: TimeInterval = 90
    /// Larger than 90 days of records can be; anything bigger was not written by this app.
    nonisolated static let maximumFileSize = 256 * 1024

    public init(
        fileURL: URL? = AgentActivityRecorder.defaultFileURL(),
        calendar: Calendar = .autoupdatingCurrent,
        now: Date = Date(),
        trace: (@MainActor (AgentActivityRecorderEvent) -> Void)? = nil)
    {
        self.fileURL = fileURL
        self.calendar = calendar
        self.trace = trace
        self.history = AgentActivityHistory()
        guard let fileURL else { return }
        for protection in PrivateFileStore.protect(at: fileURL) {
            switch protection {
            case let .narrowed(item, previousMode): trace?(.protected(.init(item), previousMode: previousMode))
            case let .failed(item, code): trace?(.protectFailed(.init(item), errno: code))
            }
        }
        if let loaded = Self.load(from: fileURL, now: now, calendar: calendar) {
            self.history = loaded
        } else if PrivateFileStore.itemExists(at: fileURL) {
            trace?(.storedHistoryUnreadable)
        }
    }

    deinit {
        TerminationSaves.shared.set(nil, for: ObjectIdentifier(self))
    }

    /// Makes SIGTERM write an unsaved peak before the process ends. Shares one handler with the capacity recorder.
    public nonisolated static func saveOnTerminationSignal() {
        TerminationSaves.installSignalHandler()
    }

    // MARK: Readings

    /// Today's peak as of `now`.
    /// After the clock was turned back, a peak can be dated later than `now`; that time is impossible, so it is left
    /// out (the count stands) until a reading of the same count dates it again.
    public func peak(now: Date = Date()) -> OrcaAgentsPeak {
        guard let day = self.history.day(Self.dayKey(for: now, calendar: self.calendar)) else { return .none }
        return OrcaAgentsPeak(count: day.peak, at: day.at > now ? nil : day.at)
    }

    /// Records one reading of Orca's agents and returns today's peak. The first reading after launch, or after
    /// ``markGap()``, seeds the day from the agents still active (see the type's documentation).
    @discardableResult
    public func record(_ agents: [OrcaAgent], at now: Date = Date()) -> OrcaAgentsPeak {
        let active = agents.filter(\.state.isActive)
        // All active agents have been active together since the latest of their state start times. An agent
        // whose start is unknown is only known to be active now.
        let together = active.contains { $0.since == nil } ? now : (active.compactMap(\.since).max() ?? now)
        return self.record(activeCount: active.count, together: together, at: now)
    }

    /// Records `count` agents active at `now`, together since `together`.
    @discardableResult
    public func record(activeCount count: Int, together: Date? = nil, at now: Date) -> OrcaAgentsPeak {
        let count = max(0, count)
        let dayStart = self.calendar.startOfDay(for: now)
        let today = Self.dayKey(for: now, calendar: self.calendar)
        var changed = false

        // One run of readings: the previous reading is recent and not after this one (a clock turned back, or a
        // long gap, starts a new run).
        var earliest = dayStart
        if let last = self.lastReading, last.at <= now, now.timeIntervalSince(last.at) <= Self.maximumReadingGap {
            earliest = max(dayStart, last.at)
            // Midnight passed between the two readings: the agents active then carry into the new day.
            if last.at < dayStart, last.count > 0 {
                changed = self.history.raise(today, to: last.count, at: dayStart, now: now) || changed
            }
        }
        if count > 0 {
            let at = min(now, max(earliest, together ?? now))
            changed = self.history.raise(today, to: count, at: at, now: now) || changed
        }
        self.lastReading = (count, now)
        if changed {
            self.history.prune(now: now, calendar: self.calendar)
            self.changeCount += 1
            if let fileURL {
                TerminationSaves.shared.set(
                    Self.pendingWrite(of: self.history, to: fileURL, queue: self.queue),
                    for: ObjectIdentifier(self))
            }
            self.save()
        }
        return self.peak(now: now)
    }

    /// Readings stopped for a while (the display slept, Orca could not be read): the next reading seeds again
    /// instead of assuming agents stayed as they were.
    public func markGap() {
        self.lastReading = nil
    }

    // MARK: Saving

    /// Writes changes not yet on disk before returning. With none, nothing is written.
    public func stop() {
        self.generation += 1
        self.lastReading = nil
        guard self.changeCount > self.savedCount, let fileURL else { return }
        let history = self.history
        let failure: CapacitySaveFailure? = self.queue.sync { Self.persist(history, to: fileURL) }
        if let failure {
            self.queuedCount = self.savedCount
            self.report(failure)
        } else {
            self.queuedCount = self.changeCount
            self.savedCount = self.changeCount
            self.reportRecoveryIfNeeded()
            TerminationSaves.shared.set(nil, for: ObjectIdentifier(self))
        }
    }

    /// Queues a write of changes not yet saved.
    public func save() {
        guard self.changeCount > self.queuedCount, let fileURL else { return }
        let count = self.changeCount
        self.queuedCount = count
        let history = self.history
        let generation = self.generation
        self.queue.async { [weak self] in
            let failure = Self.persist(history, to: fileURL)
            Task { @MainActor in
                self?.finishSave(covering: count, failure: failure, generation: generation)
            }
        }
    }

    private func finishSave(covering count: Int, failure: CapacitySaveFailure?, generation: Int) {
        guard generation == self.generation else { return }
        if let failure {
            // Still unsaved: the next change or `stop()` writes it again.
            self.queuedCount = min(self.queuedCount, self.savedCount)
            self.report(failure)
        } else {
            self.savedCount = max(self.savedCount, count)
            self.reportRecoveryIfNeeded()
        }
    }

    private func report(_ failure: CapacitySaveFailure) {
        guard failure != self.reportedFailure else { return }
        self.reportedFailure = failure
        self.trace?(.saveFailed(failure))
    }

    private func reportRecoveryIfNeeded() {
        guard self.reportedFailure != nil else { return }
        self.reportedFailure = nil
        self.trace?(.saveRecovered)
    }

    private nonisolated static func pendingWrite(
        of history: AgentActivityHistory,
        to url: URL,
        queue: DispatchQueue) -> TerminationSaves.Pending
    {
        TerminationSaves.Pending(url: url, queue: queue, write: { self.persist(history, to: url) })
    }

    // MARK: Persistence

    public nonisolated static func defaultFileURL(fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(TokenBarProduct.folderName, isDirectory: true)
            .appendingPathComponent("agent-activity.json")
    }

    nonisolated static func load(
        from url: URL,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent) -> AgentActivityHistory?
    {
        guard let data = PrivateFileStore.read(from: url, maximumSize: self.maximumFileSize) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let history = try? decoder.decode(AgentActivityHistory.self, from: data) else { return nil }
        return history.validated(now: now, calendar: calendar)
    }

    nonisolated static func persist(_ history: AgentActivityHistory, to url: URL) -> CapacitySaveFailure? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(history) else { return CapacitySaveFailure(step: .encode) }
        return PrivateFileStore.write(data, to: url)
    }

    /// The local calendar day as `yyyy-MM-dd`, the key a record is filed under.
    nonisolated static func dayKey(for date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0)
    }
}

// MARK: - Stored history

/// One local day's peak.
public struct AgentActivityDay: Codable, Equatable, Sendable {
    /// The local calendar day, `yyyy-MM-dd`.
    public var day: String
    /// The most agents active at once that day.
    public var peak: Int
    /// When that peak was first reached.
    public var at: Date

    public init(day: String, peak: Int, at: Date) {
        self.day = day
        self.peak = peak
        self.at = at
    }
}

/// Per-day peaks, oldest first, one record per day.
public struct AgentActivityHistory: Codable, Equatable, Sendable {
    public static let retentionDays = 90
    /// More agents than any Mac runs at once; a larger stored figure was not written by this app.
    static let maximumPeak = 10000
    static let version = 1

    public private(set) var days: [AgentActivityDay]

    public init(days: [AgentActivityDay] = []) {
        var byDay: [String: AgentActivityDay] = [:]
        for day in days {
            if let existing = byDay[day.day], existing.peak >= day.peak { continue }
            byDay[day.day] = day
        }
        self.days = byDay.values.sorted { $0.day < $1.day }
    }

    private enum CodingKeys: String, CodingKey {
        case version, days
    }

    /// Decodes record by record, so one malformed record is dropped on its own.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try container.decode([Lossy<AgentActivityDay>].self, forKey: .days)
        self.init(days: entries.compactMap(\.value))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.version, forKey: .version)
        try container.encode(self.days, forKey: .days)
    }

    public func day(_ key: String) -> AgentActivityDay? {
        self.days.last { $0.day == key }
    }

    /// Raises `key`'s peak to `count` dated `at`, if that is higher. A peak dated after `now` (the clock was turned
    /// back) is re-dated by a reading of the same count, since that reading shows when the count was reached.
    /// Returns whether anything changed.
    mutating func raise(_ key: String, to count: Int, at: Date, now: Date = .distantFuture) -> Bool {
        let count = min(count, Self.maximumPeak)
        if let index = self.days.firstIndex(where: { $0.day == key }) {
            let stored = self.days[index]
            guard count > stored.peak || (count == stored.peak && stored.at > now && at <= now) else { return false }
            self.days[index].peak = count
            self.days[index].at = at
            return true
        }
        guard count > 0 else { return false }
        let index = self.days.firstIndex { $0.day > key } ?? self.days.endIndex
        self.days.insert(AgentActivityDay(day: key, peak: count, at: at), at: index)
        return true
    }

    /// Drops days older than the retention period.
    mutating func prune(now: Date, calendar: Calendar) {
        guard let cutoff = calendar.date(byAdding: .day, value: -Self.retentionDays, to: now) else { return }
        let oldest = AgentActivityRecorder.dayKey(for: cutoff, calendar: calendar)
        self.days.removeAll { $0.day < oldest }
    }

    /// The history without records that are malformed, expired, or more than a day ahead of `now` (left by a clock
    /// that ran fast). A record a day ahead is kept: crossing the date line westward makes yesterday's "tomorrow".
    func validated(now: Date, calendar: Calendar) -> AgentActivityHistory {
        let latest = calendar.date(byAdding: .day, value: 1, to: now).map {
            AgentActivityRecorder.dayKey(for: $0, calendar: calendar)
        }
        var history = AgentActivityHistory(days: self.days.filter { day in
            Self.isDayKey(day.day) && day.peak > 0 && day.peak <= Self.maximumPeak && day.at.timeIntervalSince1970 > 0
                && day.at.timeIntervalSince1970.isFinite && latest.map { day.day <= $0 } ?? true
        })
        history.prune(now: now, calendar: calendar)
        return history
    }

    /// `yyyy-MM-dd` with a plausible month and day.
    static func isDayKey(_ key: String) -> Bool {
        let parts = key.split(separator: "-", omittingEmptySubsequences: false)
        guard parts.count == 3, parts.map(\.count) == [4, 2, 2],
              parts.allSatisfy({ $0.allSatisfy(\.isASCII) && $0.allSatisfy(\.isNumber) }),
              let month = Int(parts[1]), let day = Int(parts[2])
        else { return false }
        return (1...12).contains(month) && (1...31).contains(day)
    }

    /// One array element that decodes to nil instead of failing the whole file. Shared with ``TemperatureHistory``.
    struct Lossy<Value: Decodable>: Decodable {
        var value: Value?

        init(from decoder: any Decoder) throws {
            self.value = try? Value(from: decoder)
        }
    }
}

// MARK: - Events

/// What the recorder reports through its `trace` hook. Carries no counts beyond file modes and errno, so it is safe
/// to log.
public enum AgentActivityRecorderEvent: Equatable, Sendable, CustomStringConvertible {
    case saveFailed(CapacitySaveFailure)
    case saveRecovered
    /// An existing folder or file (`item`) was narrowed to 0700 or 0600 at launch.
    case protected(CapacityRecorderEvent.Item, previousMode: mode_t)
    case protectFailed(CapacityRecorderEvent.Item, errno: Int32)
    /// A file exists but was refused or could not be decoded; the next save replaces it.
    case storedHistoryUnreadable

    public var isFailure: Bool {
        switch self {
        case .saveFailed, .protectFailed, .storedHistoryUnreadable: true
        case .saveRecovered, .protected: false
        }
    }

    public var description: String {
        switch self {
        case let .saveFailed(failure):
            "Agent activity save \(failure); kept in memory and retried"
        case .saveRecovered:
            "Agent activity saved again after an earlier failure"
        case let .protected(item, previousMode):
            "Agent activity \(item.rawValue) narrowed from \(String(previousMode, radix: 8)) to "
                + (item == .folder ? "700" : "600")
        case let .protectFailed(item, code):
            "Agent activity \(item.rawValue) could not be narrowed: errno \(code) (\(String(cString: strerror(code))))"
        case .storedHistoryUnreadable:
            "Agent activity file was refused or unreadable; the next save replaces it"
        }
    }
}
