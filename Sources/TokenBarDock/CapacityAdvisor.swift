import Foundation

/// One hour of memory and disk readings, kept as running totals so months of history stay small.
public struct CapacityBucket: Codable, Equatable, Sendable {
    /// Start of the hour this bucket covers.
    public var hour: Date
    public var sampleCount: Int
    /// Sum of memory-in-use readings, for the hour's average.
    public var memoryUsedSum: Double
    public var memoryUsedPeak: UInt64
    public var memoryTotal: UInt64
    /// Samples taken while macOS reported elevated (warning or critical) memory pressure.
    public var pressureElevatedSamples: Int
    public var pressureCriticalSamples: Int
    public var swapUsedPeak: UInt64
    /// Latest disk reading in the hour.
    public var diskUsed: UInt64
    public var diskTotal: UInt64

    public init(
        hour: Date,
        sampleCount: Int = 0,
        memoryUsedSum: Double = 0,
        memoryUsedPeak: UInt64 = 0,
        memoryTotal: UInt64 = 0,
        pressureElevatedSamples: Int = 0,
        pressureCriticalSamples: Int = 0,
        swapUsedPeak: UInt64 = 0,
        diskUsed: UInt64 = 0,
        diskTotal: UInt64 = 0)
    {
        self.hour = hour
        self.sampleCount = sampleCount
        self.memoryUsedSum = memoryUsedSum
        self.memoryUsedPeak = memoryUsedPeak
        self.memoryTotal = memoryTotal
        self.pressureElevatedSamples = pressureElevatedSamples
        self.pressureCriticalSamples = pressureCriticalSamples
        self.swapUsedPeak = swapUsedPeak
        self.diskUsed = diskUsed
        self.diskTotal = diskTotal
    }

    public var memoryUsedAverage: Double {
        self.sampleCount > 0 ? self.memoryUsedSum / Double(self.sampleCount) : 0
    }

    /// More samples than one a second cannot come from an hour of recording.
    static let maximumSampleCount = 3600
    /// Far beyond any Mac's memory, swap or disk: a figure above it was not measured.
    static let maximumBytes: UInt64 = 1 << 50

    /// Whether the bucket holds values a recording could have produced.
    func isValid(now: Date) -> Bool {
        let seconds = self.hour.timeIntervalSinceReferenceDate
        guard seconds.isFinite, self.hour <= now,
              (1...Self.maximumSampleCount).contains(self.sampleCount),
              (0...self.sampleCount).contains(self.pressureElevatedSamples),
              // A critical reading also counts as elevated.
              (0...self.pressureElevatedSamples).contains(self.pressureCriticalSamples),
              (1...Self.maximumBytes).contains(self.memoryTotal),
              self.memoryUsedPeak <= self.memoryTotal,
              self.swapUsedPeak <= Self.maximumBytes,
              self.diskTotal <= Self.maximumBytes,
              self.diskUsed <= self.diskTotal,
              self.memoryUsedSum.isFinite, self.memoryUsedSum >= 0,
              // The hour's average cannot exceed its peak (with room for floating-point rounding).
              self.memoryUsedSum <= Double(self.memoryUsedPeak) * Double(self.sampleCount) * (1 + 1e-9)
        else { return false }
        return true
    }
}

/// A single reading fed into the history.
public struct CapacitySample: Equatable, Sendable {
    public var memoryUsed: UInt64
    public var memoryTotal: UInt64
    public var pressure: SystemMemoryPressure
    public var swapUsed: UInt64
    public var diskUsed: UInt64
    public var diskTotal: UInt64

    public init(
        memoryUsed: UInt64,
        memoryTotal: UInt64,
        pressure: SystemMemoryPressure = .normal,
        swapUsed: UInt64 = 0,
        diskUsed: UInt64 = 0,
        diskTotal: UInt64 = 0)
    {
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.pressure = pressure
        self.swapUsed = swapUsed
        self.diskUsed = diskUsed
        self.diskTotal = diskTotal
    }
}

/// Hourly memory and disk history, the raw material for upgrade advice.
public struct CapacityHistory: Codable, Equatable, Sendable {
    /// Long enough to see a habit, short enough that an old workload does not haunt the advice.
    public static let retention: TimeInterval = 90 * 86400

    public private(set) var buckets: [CapacityBucket]

    public init(buckets: [CapacityBucket] = []) {
        self.buckets = buckets.sorted { $0.hour < $1.hour }
    }

    private enum CodingKeys: String, CodingKey {
        case buckets
    }

    /// Decodes bucket by bucket, so one malformed bucket (a negative byte count, say) is dropped
    /// rather than costing the whole history.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try container.decode([Lossy<CapacityBucket>].self, forKey: .buckets)
        self.init(buckets: entries.compactMap(\.value))
    }

    /// The history without buckets that are impossible or expired as of `now`.
    func validated(now: Date) -> CapacityHistory {
        var history = CapacityHistory(buckets: self.buckets.filter { $0.isValid(now: now) })
        history.prune(now: now)
        return history
    }

    private struct Lossy<Value: Decodable>: Decodable {
        var value: Value?

        init(from decoder: any Decoder) throws {
            self.value = try? Value(from: decoder)
        }
    }

    public mutating func record(_ sample: CapacitySample, at date: Date = Date()) {
        guard sample.memoryTotal > 0 else { return }
        let hour = Self.hourStart(for: date)
        if self.buckets.last?.hour != hour {
            self.buckets.append(CapacityBucket(hour: hour))
            self.prune(now: date)
        }
        guard var bucket = self.buckets.popLast() else { return }
        // Counts loaded from disk were validated; saturating keeps a hand-built bucket from trapping.
        bucket.sampleCount = Self.incremented(bucket.sampleCount)
        bucket.memoryUsedSum += Double(sample.memoryUsed)
        bucket.memoryUsedPeak = max(bucket.memoryUsedPeak, sample.memoryUsed)
        bucket.memoryTotal = sample.memoryTotal
        if sample.pressure != .normal {
            bucket.pressureElevatedSamples = Self.incremented(bucket.pressureElevatedSamples)
        }
        if sample.pressure == .critical {
            bucket.pressureCriticalSamples = Self.incremented(bucket.pressureCriticalSamples)
        }
        bucket.swapUsedPeak = max(bucket.swapUsedPeak, sample.swapUsed)
        if sample.diskTotal > 0 {
            bucket.diskUsed = sample.diskUsed
            bucket.diskTotal = sample.diskTotal
        }
        self.buckets.append(bucket)
    }

    /// Distinct days with any stored readings, across the whole retention period: what clearing the history removes.
    public func daysStored(calendar: Calendar = .current) -> Int {
        Set(self.buckets.map { calendar.startOfDay(for: $0.hour) }).count
    }

    public mutating func prune(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        self.buckets.removeAll { $0.hour < cutoff }
    }

    private static func incremented(_ count: Int) -> Int {
        count == .max ? count : count + 1
    }

    static func hourStart(for date: Date) -> Date {
        Date(timeIntervalSinceReferenceDate: (date.timeIntervalSinceReferenceDate / 3600).rounded(.down) * 3600)
    }
}

/// How one resource is holding up.
public enum CapacityVerdict: String, Equatable, Sendable {
    /// Not enough history yet to say anything responsible.
    case collecting
    case comfortable
    /// Showing strain, but not consistently enough to recommend spending money.
    case tight
    /// Consistently short: more capacity would help.
    case upgrade
    /// Recording is switched off and the stored history is too thin or too old to judge from.
    case off
}

public struct CapacityFinding: Equatable, Sendable {
    public var verdict: CapacityVerdict
    /// One-line conclusion, e.g. "Consider 32 GB of memory".
    public var headline: String
    /// The evidence behind the headline, one fact per line.
    public var details: [String]
    /// Suggested capacity in gigabytes when the verdict is `.upgrade`.
    public var recommendedGigabytes: Int?

    public init(verdict: CapacityVerdict, headline: String, details: [String] = [], recommendedGigabytes: Int? = nil) {
        self.verdict = verdict
        self.headline = headline
        self.details = details
        self.recommendedGigabytes = recommendedGigabytes
    }
}

public struct CapacityAdvice: Equatable, Sendable {
    public var memory: CapacityFinding
    public var disk: CapacityFinding
    /// Distinct days with readings inside the analysis window.
    public var daysObserved: Int
    public var hoursObserved: Int
    /// Whether new readings are being recorded. When false the advice only reflects history recorded earlier.
    public var isRecording: Bool
    /// Distinct days in the stored history, including days older than the analysis window.
    public var daysStored: Int

    public init(
        memory: CapacityFinding,
        disk: CapacityFinding,
        daysObserved: Int,
        hoursObserved: Int,
        isRecording: Bool = true,
        daysStored: Int = 0)
    {
        self.memory = memory
        self.disk = disk
        self.daysObserved = daysObserved
        self.hoursObserved = hoursObserved
        self.isRecording = isRecording
        self.daysStored = daysStored
    }

    /// True when recording is off and no finding has enough stored history behind it.
    public var hasNoAdviceWhileOff: Bool {
        !self.isRecording && self.memory.verdict == .off && self.disk.verdict == .off
    }

    /// The overall answer to "would a more capable Mac help?".
    public var summary: String {
        if self.hasNoAdviceWhileOff {
            return "Recording is off. Turn it on in Settings to get advice about this Mac."
        }
        if !self.isRecording {
            return "Recording is off, so this advice uses only history recorded earlier and is not being updated."
        }
        return switch (self.memory.verdict, self.disk.verdict) {
        case (.upgrade, .upgrade):
            "This Mac is regularly short on both memory and disk space. A model with more of each would help."
        case (.upgrade, _):
            "This Mac is regularly short on memory. A model with more memory would help."
        case (_, .upgrade):
            "This Mac is running out of disk space. More storage would help."
        case (.collecting, _), (_, .collecting):
            "Still learning how you use this Mac. Advice appears after about a week of use."
        case (.tight, _), (_, .tight):
            "This Mac is keeping up, with occasional strain. No upgrade needed yet."
        default:
            "This Mac has comfortable headroom for how you use it."
        }
    }
}

/// Turns memory and disk history into upgrade advice.
///
/// Memory "in use" is a poor signal alone: macOS deliberately fills memory with caches. The advisor
/// leans on the signals that mean real shortage — memory pressure reported by the kernel, and swap.
public enum CapacityAdvisor {
    /// Only recent behaviour counts toward the advice.
    public static let window: TimeInterval = 30 * 86400
    /// Days of history needed before advising. A single heavy day is not a habit.
    public static let minimumDays = 7
    public static let minimumHours = 24

    /// Memory sizes Apple sells Macs with, in gigabytes.
    static let memoryTiers = [8, 16, 24, 32, 48, 64, 96, 128, 192, 256, 512]
    /// Storage sizes Apple sells Macs with, in (decimal) gigabytes.
    static let diskTiers = [256, 512, 1000, 2000, 4000, 8000]

    /// Share of readings under elevated pressure that makes memory "tight" and that justifies an upgrade.
    static let tightPressureShare = 0.03
    static let upgradePressureShare = 0.10
    static let upgradeCriticalShare = 0.02
    /// Swap beyond this, on most days, means the workload does not fit in memory.
    static let heavySwapBytes: UInt64 = 2 * 1_073_741_824
    static let heavySwapDayShare = 0.5
    /// Room to leave above measured demand when suggesting a size.
    static let memoryHeadroom = 1.2
    /// The newest disk reading must be this recent for the disk finding to describe the disk as it is now.
    static let diskFreshness: TimeInterval = 2 * 86400
    static let diskTightShare = 0.80
    static let diskUpgradeShare = 0.90
    /// Suggested storage keeps the disk about 60% full.
    static let diskHeadroom = 1.6

    private static let gigabyte = 1_073_741_824.0
    private static let decimalGigabyte = 1_000_000_000.0

    /// With `isRecording` false, a finding that would wait for more data says recording is off instead, since no
    /// more data is coming.
    public static func advise(
        history: CapacityHistory,
        isRecording: Bool = true,
        now: Date = Date(),
        calendar: Calendar = .current)
        -> CapacityAdvice
    {
        let cutoff = now.addingTimeInterval(-self.window)
        let buckets = history.buckets.filter { $0.hour >= cutoff && $0.sampleCount > 0 }
        let days = Set(buckets.map { calendar.startOfDay(for: $0.hour) }).count
        let hasEnough = days >= self.minimumDays && buckets.count >= self.minimumHours

        let collecting = CapacityFinding(
            verdict: .collecting,
            headline: "Collecting data",
            details: ["\(days) of \(self.minimumDays) days recorded so far."])
        func offWhenNotRecording(_ finding: CapacityFinding) -> CapacityFinding {
            guard !isRecording, finding.verdict == .collecting else { return finding }
            return CapacityFinding(verdict: .off, headline: "Recording is off")
        }
        return CapacityAdvice(
            memory: offWhenNotRecording(
                hasEnough ? self.memoryFinding(buckets, days: days, calendar: calendar) : collecting),
            disk: offWhenNotRecording(hasEnough ? self.diskFinding(buckets, now: now, calendar: calendar) : collecting),
            daysObserved: days,
            hoursObserved: buckets.count,
            isRecording: isRecording,
            daysStored: history.daysStored(calendar: calendar))
    }

    // MARK: - Memory

    static func memoryFinding(_ buckets: [CapacityBucket], days: Int, calendar: Calendar) -> CapacityFinding {
        // Summed as Double: stored counts cannot overflow, however large.
        let samples = buckets.reduce(0.0) { $0 + Double($1.sampleCount) }
        guard samples > 0, let total = buckets.last?.memoryTotal, total > 0 else {
            return CapacityFinding(verdict: .collecting, headline: "Collecting data")
        }
        let elevatedShare = buckets.reduce(0.0) { $0 + Double($1.pressureElevatedSamples) } / samples
        let criticalShare = buckets.reduce(0.0) { $0 + Double($1.pressureCriticalSamples) } / samples

        // Days on which swap went past the "does not fit" mark.
        var peakSwapByDay: [Date: UInt64] = [:]
        for bucket in buckets {
            let day = calendar.startOfDay(for: bucket.hour)
            peakSwapByDay[day] = max(peakSwapByDay[day] ?? 0, bucket.swapUsedPeak)
        }
        let heavySwapDays = peakSwapByDay.values.count { $0 >= self.heavySwapBytes }
        let heavySwapShare = Double(heavySwapDays) / Double(max(1, peakSwapByDay.count))

        // Demand: what the workload asked for at its busiest, counting what spilled into swap.
        let demand = self.percentile(0.95, of: buckets.map { Double($0.memoryUsedPeak) + Double($0.swapUsedPeak) })
        let typicalUse = self.percentile(0.5, of: buckets.map(\.memoryUsedAverage))
        let totalGigabytes = Int((Double(total) / self.gigabyte).rounded())

        var details = [
            "Typical use: \(self.gigabytes(typicalUse)) of \(totalGigabytes) GB.",
            "Busiest hours needed about \(self.gigabytes(demand)), counting swap.",
            "Memory pressure was elevated \(self.percent(elevatedShare)) of the time.",
        ]
        if heavySwapDays > 0 {
            details.append("Heavy swapping on \(heavySwapDays) of \(peakSwapByDay.count) days.")
        }
        details.append("Based on \(days) days of use.")

        let needsUpgrade = elevatedShare >= self.upgradePressureShare
            || criticalShare >= self.upgradeCriticalShare
            || heavySwapShare >= self.heavySwapDayShare
        if needsUpgrade {
            let recommended = self.recommendedMemory(demandBytes: demand, currentGigabytes: totalGigabytes)
            return CapacityFinding(
                verdict: .upgrade,
                headline: "Consider \(recommended) GB of memory (this Mac has \(totalGigabytes) GB)",
                details: details,
                recommendedGigabytes: recommended)
        }
        if elevatedShare >= self.tightPressureShare || heavySwapDays > 0 || demand >= Double(total) * 0.95 {
            return CapacityFinding(
                verdict: .tight,
                headline: "\(totalGigabytes) GB is enough, with occasional strain",
                details: details)
        }
        return CapacityFinding(
            verdict: .comfortable,
            headline: "\(totalGigabytes) GB is comfortable for how you use this Mac",
            details: details)
    }

    /// The smallest size Apple sells that covers measured demand with headroom, and is a real step up.
    static func recommendedMemory(demandBytes: Double, currentGigabytes: Int) -> Int {
        let target = demandBytes / self.gigabyte * self.memoryHeadroom
        let fits = self.memoryTiers.first { Double($0) >= target && $0 > currentGigabytes }
        return fits ?? self.memoryTiers.first { $0 > currentGigabytes } ?? currentGigabytes
    }

    // MARK: - Disk

    /// Judges the disk on the hours that actually carry a disk reading. Memory readings can exist without
    /// one, so the memory-day count says nothing about how much disk evidence there is.
    static func diskFinding(_ buckets: [CapacityBucket], now: Date, calendar: Calendar) -> CapacityFinding {
        let readings = buckets.filter { $0.diskTotal > 0 && $0.diskUsed <= $0.diskTotal }
        let days = Set(readings.map { calendar.startOfDay(for: $0.hour) }).count
        guard let latest = readings.last, let earliest = readings.first,
              latest.hour >= now.addingTimeInterval(-self.diskFreshness),
              days >= self.minimumDays
        else {
            return CapacityFinding(
                verdict: .collecting,
                headline: "Collecting data",
                details: ["\(days) of \(self.minimumDays) days of disk readings recorded so far."])
        }
        let total = Double(latest.diskTotal)
        let used = Double(latest.diskUsed)
        let usedShare = used / total
        let totalGigabytes = Int((total / self.decimalGigabyte).rounded())

        var details = [
            "\(self.decimalGigabytes(used)) of \(self.decimalGigabytes(total)) used (\(self.percent(usedShare))).",
        ]

        // Growth per day across the window, and how long the free space lasts at that rate.
        let span = latest.hour.timeIntervalSince(earliest.hour) / 86400
        var daysUntilFull: Double?
        if span >= Double(self.minimumDays) {
            let growthPerDay = (used - Double(earliest.diskUsed)) / span
            if growthPerDay > 50_000_000 {
                details.append("Growing by about \(self.decimalGigabytes(growthPerDay * 30)) a month.")
                daysUntilFull = (total - used) / growthPerDay
                if let daysUntilFull, daysUntilFull < 365 {
                    details.append("At that rate it fills in about \(self.duration(days: daysUntilFull)).")
                }
            } else {
                details.append("Usage has been steady.")
            }
        }
        details.append("Based on \(days) days of use.")

        let fillsSoon = (daysUntilFull ?? .infinity) < 90
        if usedShare >= self.diskUpgradeShare || (usedShare >= self.diskTightShare && fillsSoon) {
            let recommended = self.recommendedDisk(usedBytes: used, currentGigabytes: totalGigabytes)
            return CapacityFinding(
                verdict: .upgrade,
                headline: "Consider \(self.diskSize(recommended)) of storage (this Mac has \(self.diskSize(totalGigabytes)))",
                details: details,
                recommendedGigabytes: recommended)
        }
        if usedShare >= self.diskTightShare || fillsSoon {
            return CapacityFinding(
                verdict: .tight,
                headline: "Disk space is getting tight",
                details: details)
        }
        return CapacityFinding(
            verdict: .comfortable,
            headline: "\(self.diskSize(totalGigabytes)) of storage is plenty",
            details: details)
    }

    static func recommendedDisk(usedBytes: Double, currentGigabytes: Int) -> Int {
        let target = usedBytes / self.decimalGigabyte * self.diskHeadroom
        // Marketed sizes are nominal: a "500 GB" disk reports slightly under 500.
        let fits = self.diskTiers.first { Double($0) >= target && Double($0) > Double(currentGigabytes) * 1.1 }
        return fits ?? self.diskTiers.first { Double($0) > Double(currentGigabytes) * 1.1 } ?? currentGigabytes
    }

    // MARK: - Helpers

    /// Nearest-rank percentile of unsorted values; 0 for an empty list.
    static func percentile(_ fraction: Double, of values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let rank = Int((fraction * Double(sorted.count)).rounded(.up)) - 1
        return sorted[min(sorted.count - 1, max(0, rank))]
    }

    private static func gigabytes(_ bytes: Double) -> String {
        let value = bytes / self.gigabyte
        return value >= 10 ? String(format: "%.0f GB", value) : String(format: "%.1f GB", value)
    }

    private static func decimalGigabytes(_ bytes: Double) -> String {
        let value = bytes / self.decimalGigabyte
        if value >= 1000 { return String(format: "%.1f TB", value / 1000) }
        return value >= 10 ? String(format: "%.0f GB", value) : String(format: "%.1f GB", value)
    }

    private static func diskSize(_ gigabytes: Int) -> String {
        gigabytes >= 1000 ? "\(gigabytes / 1000) TB" : "\(gigabytes) GB"
    }

    private static func percent(_ share: Double) -> String {
        let value = (share.isFinite ? min(1, max(0, share)) : 0) * 100
        return value > 0 && value < 1 ? "under 1%" : "\(Int(value.rounded()))%"
    }

    private static func duration(days: Double) -> String {
        days < 60 ? "\(Int(days.rounded())) days" : "\(Int((days / 30).rounded())) months"
    }
}
