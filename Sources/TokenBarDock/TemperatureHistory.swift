import Foundation

// MARK: - Stored history

/// One local day of chip temperatures.
public struct TemperatureDay: Codable, Equatable, Sendable {
    /// The local calendar day, `yyyy-MM-dd`.
    public var day: String
    /// The hottest reading of the day, in °C.
    public var peak: Double
    /// When that reading was first taken.
    public var at: Date
    /// Seconds read at ``TemperatureHistory/warmCelsius`` or hotter, counting the time at the hot threshold too.
    public var secondsAt90: Double
    /// Seconds read at ``TemperatureHistory/hotCelsius`` or hotter.
    public var secondsAt95: Double

    public init(day: String, peak: Double, at: Date, secondsAt90: Double = 0, secondsAt95: Double = 0) {
        self.day = day
        self.peak = peak
        self.at = at
        self.secondsAt90 = secondsAt90
        self.secondsAt95 = secondsAt95
    }
}

/// Per-day temperatures, oldest first, one record per day.
public struct TemperatureHistory: Codable, Equatable, Sendable {
    public static let retentionDays = 90
    /// The temperature at which the gauge turns red: a fanless Mac is about to slow itself down.
    public static let hotCelsius = SystemStatsSnapshot.throttlingTemperature
    public static let warmCelsius: Double = 90
    /// Readings outside this range are sensor faults, not temperatures.
    public static let plausibleCelsius: ClosedRange<Double> = 0...130
    /// A day lasts 25 hours when the clocks go back; more than this was not written by this app.
    static let maximumSecondsPerDay: Double = 26 * 3600
    static let version = 1

    public private(set) var days: [TemperatureDay]

    public init(days: [TemperatureDay] = []) {
        var byDay: [String: TemperatureDay] = [:]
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
        let entries = try container.decode([AgentActivityHistory.Lossy<TemperatureDay>].self, forKey: .days)
        self.init(days: entries.compactMap(\.value))
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(Self.version, forKey: .version)
        try container.encode(self.days, forKey: .days)
    }

    public func day(_ key: String) -> TemperatureDay? {
        self.days.last { $0.day == key }
    }

    /// The record of the local day `date` falls in.
    public func day(containing date: Date, calendar: Calendar) -> TemperatureDay? {
        self.day(AgentActivityRecorder.dayKey(for: date, calendar: calendar))
    }

    /// Raises `key`'s peak to `celsius` read at `at`, if that is hotter, starting the day when needed. A peak dated
    /// later than `at` (the clock was turned back) is re-dated by an equal reading. Returns whether anything changed.
    mutating func raise(_ key: String, to celsius: Double, at: Date) -> Bool {
        if let index = self.days.firstIndex(where: { $0.day == key }) {
            let stored = self.days[index]
            guard celsius > stored.peak || (celsius == stored.peak && stored.at > at) else { return false }
            self.days[index].peak = celsius
            self.days[index].at = at
            return true
        }
        let index = self.days.firstIndex { $0.day > key } ?? self.days.endIndex
        self.days.insert(TemperatureDay(day: key, peak: celsius, at: at), at: index)
        return true
    }

    /// Adds `seconds` spent at `celsius` to `key`'s totals. Returns whether anything changed.
    mutating func add(seconds: Double, at celsius: Double, to key: String) -> Bool {
        guard seconds > 0, celsius >= Self.warmCelsius,
              let index = self.days.firstIndex(where: { $0.day == key })
        else { return false }
        self.days[index].secondsAt90 = min(Self.maximumSecondsPerDay, self.days[index].secondsAt90 + seconds)
        if celsius >= Self.hotCelsius {
            self.days[index].secondsAt95 = min(Self.maximumSecondsPerDay, self.days[index].secondsAt95 + seconds)
        }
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
    func validated(now: Date, calendar: Calendar) -> TemperatureHistory {
        let latest = calendar.date(byAdding: .day, value: 1, to: now).map {
            AgentActivityRecorder.dayKey(for: $0, calendar: calendar)
        }
        let seconds = 0...Self.maximumSecondsPerDay
        var history = TemperatureHistory(days: self.days.filter { day in
            AgentActivityHistory.isDayKey(day.day) && Self.plausibleCelsius.contains(day.peak)
                && day.at.timeIntervalSince1970 > 0 && day.at.timeIntervalSince1970.isFinite
                && seconds.contains(day.secondsAt90) && seconds.contains(day.secondsAt95)
                && day.secondsAt95 <= day.secondsAt90
                && latest.map { day.day <= $0 } ?? true
        })
        history.prune(now: now, calendar: calendar)
        return history
    }
}

// MARK: - What the panel and menu show

/// The recorded temperatures as the gauge, the widget menu and the hover text read them.
public struct TemperatureOverview: Equatable, Sendable {
    public var history: TemperatureHistory
    /// False when the user has switched recording off: stored days can still be listed, but nothing is shown as
    /// today's running figure.
    public var isRecording: Bool

    public init(history: TemperatureHistory = TemperatureHistory(), isRecording: Bool = true) {
        self.history = history
        self.isRecording = isRecording
    }

    /// Today's record while recording; nil when off or before the first reading of the day.
    public func today(now: Date, calendar: Calendar) -> TemperatureDay? {
        guard self.isRecording else { return nil }
        return self.history.day(containing: now, calendar: calendar)
    }

    /// The last `count` local days, today first, each with its record when there is one.
    public func recentDays(_ count: Int = 7, now: Date, calendar: Calendar) -> [(date: Date, record: TemperatureDay?)] {
        let today = calendar.startOfDay(for: now)
        return (0..<max(0, count)).compactMap { offset in
            guard let date = calendar.date(byAdding: .day, value: -offset, to: today) else { return nil }
            return (date, self.history.day(containing: date, calendar: calendar))
        }
    }
}
