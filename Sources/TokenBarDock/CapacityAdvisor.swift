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
    /// Swap allocated, at its largest in the hour. Swap can stay allocated long after the workload that needed it
    /// has gone, so this alone does not mean the Mac is swapping.
    public var swapUsedPeak: UInt64
    /// Latest disk reading in the hour.
    public var diskUsed: UInt64
    public var diskTotal: UInt64
    /// The first and last reading in the hour, so a reading just before local midnight and one just after count
    /// for both days even when they share an hour. Nil in history recorded before these were kept.
    public var firstSampleAt: Date?
    public var lastSampleAt: Date?
    /// Bytes moved to and from swap between readings in the hour: active swapping, as opposed to swap that is
    /// merely allocated. Nil in history recorded before this was measured, and until a reading has a predecessor.
    public var swapTrafficBytes: UInt64?
    /// The largest memory in use plus swap allocated at the same reading. Nil in older history, where only the
    /// two separate peaks were kept.
    public var demandPeak: UInt64?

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
        diskTotal: UInt64 = 0,
        firstSampleAt: Date? = nil,
        lastSampleAt: Date? = nil,
        swapTrafficBytes: UInt64? = nil,
        demandPeak: UInt64? = nil)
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
        self.firstSampleAt = firstSampleAt
        self.lastSampleAt = lastSampleAt
        self.swapTrafficBytes = swapTrafficBytes
        self.demandPeak = demandPeak
    }

    public var memoryUsedAverage: Double {
        self.sampleCount > 0 ? self.memoryUsedSum / Double(self.sampleCount) : 0
    }

    /// Memory the workload asked for at the hour's busiest reading, counting swap. Older history kept only the
    /// separate peaks, whose sum can overstate it.
    public var demand: UInt64 {
        self.demandPeak ?? Self.saturatingSum(self.memoryUsedPeak, self.swapUsedPeak)
    }

    /// The local days this hour's readings fall on: one, or two when the readings straddle local midnight.
    func days(in calendar: Calendar) -> Set<Date> {
        [
            calendar.startOfDay(for: self.firstSampleAt ?? self.hour),
            calendar.startOfDay(for: self.lastSampleAt ?? self.hour),
        ]
    }

    /// The local day the hour's first reading falls on.
    func day(in calendar: Calendar) -> Date {
        calendar.startOfDay(for: self.firstSampleAt ?? self.hour)
    }

    /// More samples than one a second cannot come from an hour of recording.
    static let maximumSampleCount = 3600
    /// Far beyond any Mac's memory, swap or disk: a figure above it was not measured.
    static let maximumBytes: UInt64 = 1 << 50

    /// Whether the bucket holds values a recording could have produced by `now`.
    func isValid(now: Date) -> Bool {
        self.hour <= now && self.isWellFormed
    }

    /// Whether the bucket holds values a recording could have produced, whenever it was taken.
    var isWellFormed: Bool {
        let seconds = self.hour.timeIntervalSinceReferenceDate
        let hourEnd = self.hour.addingTimeInterval(3600)
        guard seconds.isFinite,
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
              self.memoryUsedSum <= Double(self.memoryUsedPeak) * Double(self.sampleCount) * (1 + 1e-9),
              (self.swapTrafficBytes ?? 0) <= Self.maximumBytes,
              // Demand at one reading lies between the memory peak and the sum of both peaks.
              self.demandPeak.map({
                  $0 >= self.memoryUsedPeak && $0 <= Self.saturatingSum(self.memoryUsedPeak, self.swapUsedPeak)
              }) ?? true
        else { return false }
        // Readings belong to the hour, the first no later than the last.
        if let first = self.firstSampleAt, let last = self.lastSampleAt {
            return first >= self.hour && first <= last && last < hourEnd
        }
        return self.firstSampleAt == nil && self.lastSampleAt == nil
    }

    /// Adds one reading taken at `date`, which lies in this bucket's hour.
    mutating func add(_ sample: CapacitySample, at date: Date) {
        // Whole seconds are plenty to place a reading in its day, and survive the file's encoding unchanged.
        let date = Date(timeIntervalSinceReferenceDate: date.timeIntervalSinceReferenceDate.rounded(.down))
        // A bucket from older history has no simultaneous demand; its separate peaks stand in for it.
        let previousDemand = self.sampleCount > 0 ? self.demand : 0
        let isLatest = date >= (self.lastSampleAt ?? .distantPast)
        // Counts loaded from disk were validated; saturating keeps a hand-built bucket from trapping.
        self.sampleCount = Self.incremented(self.sampleCount)
        self.memoryUsedSum += Double(sample.memoryUsed)
        self.memoryUsedPeak = max(self.memoryUsedPeak, sample.memoryUsed)
        if sample.pressure != .normal {
            self.pressureElevatedSamples = Self.incremented(self.pressureElevatedSamples)
        }
        if sample.pressure == .critical {
            self.pressureCriticalSamples = Self.incremented(self.pressureCriticalSamples)
        }
        self.swapUsedPeak = max(self.swapUsedPeak, sample.swapUsed)
        self.demandPeak = max(previousDemand, Self.saturatingSum(sample.memoryUsed, sample.swapUsed))
        if let traffic = sample.swapTraffic {
            self.swapTrafficBytes = Self.saturatingSum(self.swapTrafficBytes ?? 0, traffic)
        }
        // The latest reading's totals stand for the hour; after a clock change that is the newest by time.
        if isLatest {
            self.memoryTotal = sample.memoryTotal
            if sample.diskTotal > 0 {
                self.diskUsed = sample.diskUsed
                self.diskTotal = sample.diskTotal
            }
        }
        self.firstSampleAt = min(self.firstSampleAt ?? date, date)
        self.lastSampleAt = max(self.lastSampleAt ?? date, date)
    }

    /// Two records of the same hour combined into one, as if every reading had gone into a single bucket.
    func merged(with other: CapacityBucket) -> CapacityBucket {
        // The later record (by its last reading, or failing that its position) has the current totals.
        let otherIsLater = (other.lastSampleAt ?? .distantFuture) >= (self.lastSampleAt ?? .distantPast)
        let (earlier, later) = otherIsLater ? (self, other) : (other, self)
        let disk = later.diskTotal > 0 ? later : earlier
        var merged = self
        merged.sampleCount = Self.saturatingSum(self.sampleCount, other.sampleCount)
        merged.memoryUsedSum = self.memoryUsedSum + other.memoryUsedSum
        merged.memoryUsedPeak = max(self.memoryUsedPeak, other.memoryUsedPeak)
        merged.memoryTotal = later.memoryTotal
        merged.pressureElevatedSamples = Self.saturatingSum(
            self.pressureElevatedSamples, other.pressureElevatedSamples)
        merged.pressureCriticalSamples = Self.saturatingSum(
            self.pressureCriticalSamples, other.pressureCriticalSamples)
        merged.swapUsedPeak = max(self.swapUsedPeak, other.swapUsedPeak)
        merged.diskUsed = disk.diskUsed
        merged.diskTotal = disk.diskTotal
        merged.firstSampleAt = Self.combined(self.firstSampleAt, other.firstSampleAt, min)
        merged.lastSampleAt = Self.combined(self.lastSampleAt, other.lastSampleAt, max)
        if self.swapTrafficBytes != nil || other.swapTrafficBytes != nil {
            merged.swapTrafficBytes = Self.saturatingSum(self.swapTrafficBytes ?? 0, other.swapTrafficBytes ?? 0)
        }
        merged.demandPeak = self.demandPeak == nil && other.demandPeak == nil
            ? nil
            : max(self.demand, other.demand)
        return merged
    }

    /// Both timestamps combined, or nil unless both are present: a bucket with only one cannot place its readings.
    private static func combined(_ first: Date?, _ second: Date?, _ pick: (Date, Date) -> Date) -> Date? {
        guard let first, let second else { return nil }
        return pick(first, second)
    }

    private static func incremented(_ count: Int) -> Int {
        count == .max ? count : count + 1
    }

    private static func saturatingSum(_ first: Int, _ second: Int) -> Int {
        let (sum, overflow) = first.addingReportingOverflow(second)
        return overflow ? .max : sum
    }

    private static func saturatingSum(_ first: UInt64, _ second: UInt64) -> UInt64 {
        let (sum, overflow) = first.addingReportingOverflow(second)
        return overflow ? .max : sum
    }
}

/// A single reading fed into the history.
public struct CapacitySample: Equatable, Sendable {
    public var memoryUsed: UInt64
    public var memoryTotal: UInt64
    public var pressure: SystemMemoryPressure
    /// Swap allocated at the reading.
    public var swapUsed: UInt64
    public var diskUsed: UInt64
    public var diskTotal: UInt64
    /// Bytes moved to and from swap since the previous reading; nil when there was none to compare with.
    public var swapTraffic: UInt64?
    /// When the reading was taken, on the sampling queue rather than when it reached the main actor.
    public var takenAt: Date

    public init(
        memoryUsed: UInt64,
        memoryTotal: UInt64,
        pressure: SystemMemoryPressure = .normal,
        swapUsed: UInt64 = 0,
        diskUsed: UInt64 = 0,
        diskTotal: UInt64 = 0,
        swapTraffic: UInt64? = nil,
        takenAt: Date = Date())
    {
        self.memoryUsed = memoryUsed
        self.memoryTotal = memoryTotal
        self.pressure = pressure
        self.swapUsed = swapUsed
        self.diskUsed = diskUsed
        self.diskTotal = diskTotal
        self.swapTraffic = swapTraffic
        self.takenAt = takenAt
    }
}

/// Hourly memory and disk history, the raw material for upgrade advice.
///
/// Buckets are kept in chronological order with one bucket per hour, however the clock moves: a reading for an
/// hour already recorded (after the clock is turned back, say) joins that hour's bucket.
public struct CapacityHistory: Codable, Equatable, Sendable {
    /// Long enough to see a habit, short enough that an old workload does not haunt the advice.
    public static let retention: TimeInterval = 90 * 86400

    public private(set) var buckets: [CapacityBucket]

    /// Sorts the buckets and combines any that cover the same hour.
    public init(buckets: [CapacityBucket] = []) {
        var canonical: [CapacityBucket] = []
        canonical.reserveCapacity(buckets.count)
        // Stable, so records of one hour combine in the order they were given.
        for bucket in buckets.enumerated().sorted(by: { ($0.element.hour, $0.offset) < ($1.element.hour, $1.offset) })
            .map(\.element)
        {
            if let last = canonical.last, last.hour == bucket.hour {
                canonical[canonical.count - 1] = last.merged(with: bucket)
            } else {
                canonical.append(bucket)
            }
        }
        self.buckets = canonical
    }

    private enum CodingKeys: String, CodingKey {
        case buckets
    }

    /// Decodes bucket by bucket, so one malformed bucket (a negative byte count, say) is dropped
    /// rather than costing the whole history, and before records of one hour are combined, so it cannot spoil a
    /// valid neighbour either.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let entries = try container.decode([Lossy<CapacityBucket>].self, forKey: .buckets)
        self.init(buckets: entries.compactMap(\.value).filter(\.isWellFormed))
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

    public mutating func record(_ sample: CapacitySample, at date: Date) {
        guard sample.memoryTotal > 0 else { return }
        let hour = Self.hourStart(for: date)
        // Nearly always the newest bucket, so the search starts from the end.
        if let index = self.buckets.lastIndex(where: { $0.hour <= hour }), self.buckets[index].hour == hour {
            self.buckets[index].add(sample, at: date)
            return
        }
        self.prune(now: date)
        let index = self.buckets.lastIndex(where: { $0.hour < hour }).map { $0 + 1 } ?? 0
        var bucket = CapacityBucket(hour: hour)
        bucket.add(sample, at: date)
        self.buckets.insert(bucket, at: index)
    }

    /// Records a reading at the time it was taken.
    public mutating func record(_ sample: CapacitySample) {
        self.record(sample, at: sample.takenAt)
    }

    /// Distinct days with any stored readings, across the whole retention period: what clearing the history removes.
    public func daysStored(calendar: Calendar = .current) -> Int {
        Self.days(of: self.buckets, calendar: calendar).count
    }

    /// The local days the buckets' readings fall on.
    static func days(of buckets: [CapacityBucket], calendar: Calendar) -> Set<Date> {
        buckets.reduce(into: Set<Date>()) { $0.formUnion($1.days(in: calendar)) }
    }

    public mutating func prune(now: Date = Date()) {
        let cutoff = now.addingTimeInterval(-Self.retention)
        self.buckets.removeAll { $0.hour < cutoff }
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
        // An upgrade finding without a size means no larger size covers the shortage: say so, not "more would help".
        let memoryHelps = self.memory.recommendedGigabytes != nil
        let diskHelps = self.disk.recommendedGigabytes != nil
        return switch (self.memory.verdict, self.disk.verdict) {
        case (.upgrade, .upgrade) where memoryHelps && diskHelps:
            "This Mac is regularly short on both memory and disk space. A model with more of each would help."
        case (.upgrade, .upgrade):
            "This Mac is regularly short on both memory and disk space, and the largest sizes available would not "
                + "cover all of it."
        case (.upgrade, _) where memoryHelps:
            "This Mac is regularly short on memory. A model with more memory would help."
        case (.upgrade, _):
            "This Mac is regularly short on memory, and no larger memory size would cover it."
        case (_, .upgrade) where diskHelps:
            "This Mac is running out of disk space. More storage would help."
        case (_, .upgrade):
            "This Mac is running out of disk space, and no larger built-in storage size is available."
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
    /// Swap traffic beyond this in a day, on most days, means the workload does not fit in memory. In history
    /// recorded before swap traffic was measured, a day counts only when this much swap was allocated while memory
    /// pressure was elevated: swap can stay allocated for days after the workload that needed it.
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
        // The history holds one bucket per hour in order. Hours after `now` (left by a clock that was turned back)
        // have not happened yet, so they are not evidence.
        let buckets = history.buckets.filter { $0.hour >= cutoff && $0.hour <= now && $0.sampleCount > 0 }
        let days = CapacityHistory.days(of: buckets, calendar: calendar).count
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

        let (heavySwapDays, swapDays) = self.heavySwapDays(buckets, calendar: calendar)
        let heavySwapShare = Double(heavySwapDays) / Double(max(1, swapDays))

        // Demand: what the workload asked for at its busiest, counting what spilled into swap.
        let demand = self.percentile(0.95, of: buckets.map { Double($0.demand) })
        let typicalUse = self.percentile(0.5, of: buckets.map(\.memoryUsedAverage))
        let totalGigabytes = Int((Double(total) / self.gigabyte).rounded())

        var details = [
            "Typical use: \(self.gigabytes(typicalUse)) of \(totalGigabytes) GB.",
            "Busiest hours needed about \(self.gigabytes(demand)), counting swap.",
            "Memory pressure was elevated \(self.percent(elevatedShare)) of the time.",
        ]
        if heavySwapDays > 0 {
            details.append("Heavy swapping on \(heavySwapDays) of \(swapDays) days.")
        }
        details.append("Based on \(days) days of use.")

        let needsUpgrade = elevatedShare >= self.upgradePressureShare
            || criticalShare >= self.upgradeCriticalShare
            || heavySwapShare >= self.heavySwapDayShare
        if needsUpgrade {
            let needed = demand / self.gigabyte * self.memoryHeadroom
            guard let recommended = self.recommendedMemory(demandBytes: demand, currentGigabytes: totalGigabytes)
            else {
                let largest = self.memoryTiers.last ?? totalGigabytes
                let headline = totalGigabytes >= largest
                    ? "Short on memory, and \(totalGigabytes) GB is already the largest size"
                    : "Short on memory, beyond the largest size (\(largest) GB)"
                return CapacityFinding(
                    verdict: .upgrade,
                    headline: headline,
                    details: details + ["No larger memory size covers the busiest hours."])
            }
            if Double(recommended) < needed {
                details.append("\(recommended) GB is the largest size: it covers the busiest hours, with less "
                    + "headroom than the \(self.gigabytes(needed * self.gigabyte)) suggested.")
            }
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

    /// The smallest size Apple sells that covers measured demand with headroom and is a real step up. When none
    /// leaves full headroom, the largest size, provided it still holds the demand itself. Nil when no larger size
    /// does: the current size or one below the demand would not help.
    static func recommendedMemory(demandBytes: Double, currentGigabytes: Int) -> Int? {
        let demand = demandBytes / self.gigabyte
        let larger = self.memoryTiers.filter { $0 > currentGigabytes }
        if let fits = larger.first(where: { Double($0) >= demand * self.memoryHeadroom }) {
            return fits
        }
        return larger.last.flatMap { Double($0) >= demand ? $0 : nil }
    }

    /// Days with swap readings, and those on which the Mac swapped heavily.
    ///
    /// Allocated swap is not swapping: it can stay allocated for days after the workload that needed it. A day
    /// is heavy when enough moved to or from swap. History recorded before that was measured carries only the
    /// allocation, so such an hour counts only when it was large while memory pressure was elevated.
    static func heavySwapDays(_ buckets: [CapacityBucket], calendar: Calendar) -> (heavy: Int, total: Int) {
        var trafficByDay: [Date: UInt64] = [:]
        var allocatedUnderPressure: Set<Date> = []
        for bucket in buckets {
            let day = bucket.day(in: calendar)
            let traffic = trafficByDay[day] ?? 0
            let (sum, overflow) = traffic.addingReportingOverflow(bucket.swapTrafficBytes ?? 0)
            trafficByDay[day] = overflow ? .max : sum
            if bucket.swapTrafficBytes == nil,
               bucket.swapUsedPeak >= self.heavySwapBytes,
               bucket.pressureElevatedSamples > 0
            {
                allocatedUnderPressure.insert(day)
            }
        }
        let heavy = trafficByDay.count { day, traffic in
            traffic >= self.heavySwapBytes || allocatedUnderPressure.contains(day)
        }
        return (heavy, trafficByDay.count)
    }

    // MARK: - Disk

    /// Judges the disk on the hours that actually carry a disk reading. Memory readings can exist without
    /// one, so the memory-day count says nothing about how much disk evidence there is.
    static func diskFinding(_ buckets: [CapacityBucket], now: Date, calendar: Calendar) -> CapacityFinding {
        let readings = buckets.filter { $0.diskTotal > 0 && $0.diskUsed <= $0.diskTotal }
        let days = CapacityHistory.days(of: readings, calendar: calendar).count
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

        // "Used" is the capacity less what macOS would make available for new files, which counts space it can
        // reclaim (caches, purgeable files), so it can read lower than the disk's own figure.
        var details = [
            "\(self.decimalGigabytes(used)) of \(self.decimalGigabytes(total)) used (\(self.percent(usedShare))), "
                + "not counting space macOS can free up.",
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
            guard let recommended = self.recommendedDisk(usedBytes: used, currentGigabytes: totalGigabytes) else {
                return CapacityFinding(
                    verdict: .upgrade,
                    headline: "Short on storage, and \(self.diskSize(totalGigabytes)) is already the largest size",
                    details: details + ["No larger built-in storage is available: free up space or add external "
                        + "storage."])
            }
            let recommendedBytes = Double(recommended) * self.decimalGigabyte
            if used * self.diskHeadroom > recommendedBytes {
                details.append("\(self.diskSize(recommended)) is the largest size: it would be about "
                    + "\(self.percent(used / recommendedBytes)) full.")
            }
            return CapacityFinding(
                verdict: .upgrade,
                headline: "Consider \(self.diskSize(recommended)) of storage "
                    + "(this Mac has \(self.diskSize(totalGigabytes)))",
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

    /// The smallest size Apple sells that keeps the disk about 60% full and is a real step up; when none does,
    /// the largest larger size. Nil when there is no larger size.
    static func recommendedDisk(usedBytes: Double, currentGigabytes: Int) -> Int? {
        let target = usedBytes / self.decimalGigabyte * self.diskHeadroom
        // Marketed sizes are nominal: a "500 GB" disk reports slightly under 500.
        let larger = self.diskTiers.filter { Double($0) > Double(currentGigabytes) * 1.1 }
        return larger.first { Double($0) >= target } ?? larger.last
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

    /// Storage in decimal units, as disks are sold and as Finder shows them. Terabytes keep one decimal, dropped
    /// when it is zero, so a headline size and the detail describing the same disk read alike.
    static func decimalGigabytes(_ bytes: Double) -> String {
        let value = bytes / self.decimalGigabyte
        if value.rounded() >= 1000 {
            let terabytes = String(format: "%.1f", value / 1000)
            return (terabytes.hasSuffix(".0") ? String(terabytes.dropLast(2)) : terabytes) + " TB"
        }
        return value >= 10 ? String(format: "%.0f GB", value) : String(format: "%.1f GB", value)
    }

    static func diskSize(_ gigabytes: Int) -> String {
        self.decimalGigabytes(Double(gigabytes) * self.decimalGigabyte)
    }

    private static func percent(_ share: Double) -> String {
        let value = (share.isFinite ? min(1, max(0, share)) : 0) * 100
        return value > 0 && value < 1 ? "under 1%" : "\(Int(value.rounded()))%"
    }

    private static func duration(days: Double) -> String {
        days < 60 ? "\(Int(days.rounded())) days" : "\(Int((days / 30).rounded())) months"
    }
}
