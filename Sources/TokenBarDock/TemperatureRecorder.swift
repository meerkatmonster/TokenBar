import Foundation
import TokenBarPauseKit

// MARK: - Spike rejection

/// Decides which temperature readings are believable enough to record.
///
/// Readings that are not numbers or fall outside ``TemperatureHistory/plausibleCelsius`` are ignored. A single wild
/// reading from one die sensor would otherwise stay as the day's peak for good, so a reading that is more than
/// ``maximumUnconfirmedRise`` above the one before it, or has none before it (the first after a launch or a pause),
/// is held until the next reading agrees: that one must be no more than the same amount below it. Real heat does
/// not leave a chip within one two-second sample, so a rise that lasts is recorded one reading late with its own
/// time, and only a spike that is gone by the next reading is lost.
struct TemperatureSampleFilter {
    struct Sample: Equatable {
        var celsius: Double
        var at: Date
        /// Monotonic seconds, which a changed clock does not move.
        var uptime: TimeInterval
    }

    struct Accepted: Equatable {
        var sample: Sample
        /// The accepted reading before this one, when no pause lies between them.
        var previous: Sample?
    }

    static let maximumUnconfirmedRise: Double = 20
    /// The widget samples every two seconds; a longer silence than this is a pause, and nothing carries across it.
    static let maximumSampleGap: TimeInterval = 10

    private var last: Sample?
    private var held: Sample?

    mutating func reset() {
        self.last = nil
        self.held = nil
    }

    /// The readings `sample` settles: none, itself, or a held one followed by itself.
    mutating func feed(_ sample: Sample) -> [Accepted] {
        guard sample.celsius.isFinite, TemperatureHistory.plausibleCelsius.contains(sample.celsius) else { return [] }
        if let reference = self.held ?? self.last {
            // Delivered out of order: it says nothing new about now.
            guard sample.uptime > reference.uptime else { return [] }
            if !Self.isContinuous(reference, sample) {
                self.reset()
            }
        }
        var accepted: [Accepted] = []
        if let held = self.held {
            self.held = nil
            if sample.celsius >= held.celsius - Self.maximumUnconfirmedRise {
                accepted.append(self.accept(held))
            }
        }
        if let last = self.last, sample.celsius - last.celsius <= Self.maximumUnconfirmedRise {
            accepted.append(self.accept(sample))
        } else {
            self.held = sample
        }
        return accepted
    }

    private mutating func accept(_ sample: Sample) -> Accepted {
        let previous = self.last.flatMap { Self.isContinuous($0, sample) ? $0 : nil }
        self.last = sample
        return Accepted(sample: sample, previous: previous)
    }

    /// Both clocks must agree there was no pause: the monotonic one does not run while the Mac sleeps, so the wall
    /// clock catches that; a wall clock turned back says nothing and is not held against the pair.
    private static func isContinuous(_ earlier: Sample, _ later: Sample) -> Bool {
        let elapsed = later.uptime - earlier.uptime
        return elapsed > 0 && elapsed <= self.maximumSampleGap
            && later.at.timeIntervalSince(earlier.at) <= elapsed + self.maximumSampleGap
    }
}

// MARK: - Daily peak temperature

/// Each day's hottest chip temperature, when it happened, and the time spent hot, kept for about 90 days.
///
/// It takes no readings of its own: the host hands it the ones the widget monitor already takes, and calls
/// ``markGap()`` whenever those stop (the temperature widget is off screen, the display sleeps, the screen locks).
///
/// Stored in `~/Library/Application Support/Best Dock Energy/temperature-history.json` (folder 0700, file 0600) with the
/// same hardened read and atomic write as the capacity history. Changes are written at most once every
/// ``saveInterval`` while readings arrive, when they pause, on `stop()`, and on SIGTERM once
/// `CapacityRecorder.saveOnTerminationSignal()` has been called. It holds temperatures and times only.
@MainActor
public final class TemperatureRecorder {
    public private(set) var history: TemperatureHistory
    /// Off until ``start()``: readings handed over while off are dropped, and stored days are kept.
    public private(set) var isRecording = false

    private let fileURL: URL?
    private let calendar: Calendar
    private let trace: (@MainActor (TemperatureRecorderEvent) -> Void)?
    /// Serial: every write and the clear's delete run here in the order they were asked for.
    let queue = DispatchQueue(label: "TokenBarDock.TemperatureRecorder", qos: .utility)
    private var filter = TemperatureSampleFilter()
    /// A reading has arrived since the last gap. The host reports a gap every couple of seconds while the widget
    /// stays hidden; only the first one does anything, so a failing write is not retried that often.
    private var hasReadingsSinceGap = false
    /// Changes made, the count covered by the newest queued write, and the count known to be on disk.
    private var changeCount = 0
    private var queuedCount = 0
    private var savedCount = 0
    /// Monotonic time of the last write asked for by a reading.
    private var lastSaveUptime: TimeInterval?
    private var reportedFailure: CapacitySaveFailure?
    /// Bumped by `stop()` and `clear()`, so a queued save finishing afterwards does not undo what they settled.
    private var generation = 0

    static let saveInterval: TimeInterval = 60
    /// Larger than 90 days of records can be; anything bigger was not written by this app.
    nonisolated static let maximumFileSize = 256 * 1024

    public init(
        fileURL: URL? = TemperatureRecorder.defaultFileURL(),
        calendar: Calendar = .autoupdatingCurrent,
        now: Date = Date(),
        trace: (@MainActor (TemperatureRecorderEvent) -> Void)? = nil)
    {
        self.fileURL = fileURL
        self.calendar = calendar
        self.trace = trace
        self.history = TemperatureHistory()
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

    public var overview: TemperatureOverview {
        TemperatureOverview(history: self.history, isRecording: self.isRecording)
    }

    // MARK: Readings

    public func start() {
        guard !self.isRecording else { return }
        self.isRecording = true
        self.filter.reset()
    }

    /// Takes one reading the monitor made. `uptime` is the monitor's monotonic time for it. Returns whether the
    /// history changed.
    @discardableResult
    public func record(_ celsius: Double?, at now: Date = Date(), uptime: TimeInterval) -> Bool {
        guard self.isRecording, let celsius else { return false }
        self.hasReadingsSinceGap = true
        var changed = false
        for accepted in self.filter.feed(.init(celsius: celsius, at: now, uptime: uptime)) {
            changed = self.apply(accepted) || changed
        }
        if changed {
            self.history.prune(now: now, calendar: self.calendar)
            self.changeCount += 1
            if let fileURL {
                TerminationSaves.shared.set(
                    Self.pendingWrite(of: self.history, to: fileURL, queue: self.queue),
                    for: ObjectIdentifier(self))
            }
        }
        // Also reached by readings that change nothing, so an unsaved peak is written a minute later even when the
        // chip has cooled since.
        if self.changeCount > self.queuedCount,
           self.lastSaveUptime.map({ uptime - $0 >= Self.saveInterval || uptime < $0 }) ?? true
        {
            self.lastSaveUptime = uptime
            self.save()
        }
        return changed
    }

    /// Readings stopped for a while: the next one starts afresh, and anything unsaved is written now rather than
    /// waiting for readings that may be hours away.
    public func markGap() {
        guard self.hasReadingsSinceGap else { return }
        self.hasReadingsSinceGap = false
        self.filter.reset()
        self.save()
    }

    private func apply(_ accepted: TemperatureSampleFilter.Accepted) -> Bool {
        let sample = accepted.sample
        // Tenths of a degree are finer than the sensors are accurate, and keep the file from changing for noise.
        let celsius = (sample.celsius * 10).rounded() / 10
        let today = AgentActivityRecorder.dayKey(for: sample.at, calendar: self.calendar)
        var changed = self.history.raise(today, to: celsius, at: sample.at)
        guard let previous = accepted.previous else { return changed }
        // The time between two readings counts at the earlier one's temperature, split at local midnight.
        let elapsed = sample.uptime - previous.uptime
        let earlier = AgentActivityRecorder.dayKey(for: previous.at, calendar: self.calendar)
        let intoToday = max(0, sample.at.timeIntervalSince(self.calendar.startOfDay(for: sample.at)))
        let beforeMidnight = earlier < today ? max(0, elapsed - intoToday) : 0
        changed = self.history.add(seconds: elapsed - beforeMidnight, at: previous.celsius, to: today) || changed
        changed = self.history.add(seconds: beforeMidnight, at: previous.celsius, to: earlier) || changed
        return changed
    }

    // MARK: Saving

    /// Stops recording and writes changes not yet on disk before returning. With none, nothing is written.
    public func stop() {
        self.isRecording = false
        self.filter.reset()
        self.generation += 1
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

    /// Forgets every day, in memory and on disk, and returns true once the file and any temporary file beside it
    /// are gone. When something cannot be deleted, nothing is forgotten, so what the app shows matches what is
    /// still stored; the failure is reported through `trace`.
    @discardableResult
    public func clear() -> Bool {
        let id = ObjectIdentifier(self)
        if let fileURL {
            let failure: Int32? = self.queue.sync {
                let failure = PrivateFileStore.remove(fileURL)
                // Withdrawn on the write queue, so a termination write cannot bring the history back.
                if failure == nil {
                    TerminationSaves.shared.set(nil, for: id)
                }
                return failure
            }
            if let failure {
                self.trace?(.clearFailed(errno: failure))
                return false
            }
        }
        TerminationSaves.shared.set(nil, for: id)
        self.history = TemperatureHistory()
        self.filter.reset()
        self.changeCount = 0
        self.queuedCount = 0
        self.savedCount = 0
        self.lastSaveUptime = nil
        self.generation += 1
        return true
    }

    private func finishSave(covering count: Int, failure: CapacitySaveFailure?, generation: Int) {
        guard generation == self.generation else { return }
        if let failure {
            // Still unsaved: retried a minute later, on the next pause, or by `stop()`.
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
        of history: TemperatureHistory,
        to url: URL,
        queue: DispatchQueue) -> TerminationSaves.Pending
    {
        TerminationSaves.Pending(url: url, queue: queue, write: { self.persist(history, to: url) })
    }

    // MARK: Persistence

    public nonisolated static func defaultFileURL(fileManager: FileManager = .default) -> URL? {
        fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent(TokenBarProduct.folderName, isDirectory: true)
            .appendingPathComponent("temperature-history.json")
    }

    nonisolated static func load(
        from url: URL,
        now: Date = Date(),
        calendar: Calendar = .autoupdatingCurrent) -> TemperatureHistory?
    {
        guard let data = PrivateFileStore.read(from: url, maximumSize: self.maximumFileSize) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        guard let history = try? decoder.decode(TemperatureHistory.self, from: data) else { return nil }
        return history.validated(now: now, calendar: calendar)
    }

    nonisolated static func persist(_ history: TemperatureHistory, to url: URL) -> CapacitySaveFailure? {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(history) else { return CapacitySaveFailure(step: .encode) }
        return PrivateFileStore.write(data, to: url)
    }
}

// MARK: - Events

/// What the recorder reports through its `trace` hook. Carries no temperatures, only file modes and errno, so it is
/// safe to log.
public enum TemperatureRecorderEvent: Equatable, Sendable, CustomStringConvertible {
    case saveFailed(CapacitySaveFailure)
    case saveRecovered
    /// An existing folder or file (`item`) was narrowed to 0700 or 0600 at launch.
    case protected(CapacityRecorderEvent.Item, previousMode: mode_t)
    case protectFailed(CapacityRecorderEvent.Item, errno: Int32)
    /// A file exists but was refused or could not be decoded; the next save replaces it.
    case storedHistoryUnreadable
    /// Clearing could not delete the history file or a temporary copy, so the history was kept.
    case clearFailed(errno: Int32)

    public var isFailure: Bool {
        switch self {
        case .saveFailed, .protectFailed, .storedHistoryUnreadable, .clearFailed: true
        case .saveRecovered, .protected: false
        }
    }

    public var description: String {
        switch self {
        case let .saveFailed(failure):
            "Temperature history save \(failure); kept in memory and retried"
        case .saveRecovered:
            "Temperature history saved again after an earlier failure"
        case let .protected(item, previousMode):
            "Temperature history \(item.rawValue) narrowed from \(String(previousMode, radix: 8)) to "
                + (item == .folder ? "700" : "600")
        case let .protectFailed(item, code):
            "Temperature history \(item.rawValue) could not be narrowed: errno \(code) "
                + "(\(String(cString: strerror(code))))"
        case .storedHistoryUnreadable:
            "Temperature history file was refused or unreadable; the next save replaces it"
        case let .clearFailed(code):
            "Temperature history could not be cleared: errno \(code) (\(String(cString: strerror(code)))); "
                + "the history was kept"
        }
    }
}
