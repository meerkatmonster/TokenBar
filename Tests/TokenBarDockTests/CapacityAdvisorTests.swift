import Foundation
import Testing
@testable import TokenBarDock

struct CapacityAdvisorTests {
    private static let gigabyte: UInt64 = 1_073_741_824
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }()

    private static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    /// Hourly history ending now: `days` days with `hoursPerDay` recorded hours each.
    private static func history(
        days: Int,
        hoursPerDay: Int = 8,
        totalGigabytes: UInt64 = 24,
        usedGigabytes: Double = 12,
        elevatedShare: Double = 0,
        criticalShare: Double = 0,
        swapGigabytes: Double = 0,
        diskTotal: UInt64 = 500_000_000_000,
        diskUsedStart: UInt64 = 200_000_000_000,
        diskGrowthPerDay: UInt64 = 0)
        -> CapacityHistory
    {
        var buckets: [CapacityBucket] = []
        for day in 0..<days {
            for hour in 0..<hoursPerDay {
                let age = TimeInterval((days - 1 - day) * 86400 + (hoursPerDay - 1 - hour) * 3600)
                let used = UInt64(usedGigabytes * Double(Self.gigabyte))
                buckets.append(CapacityBucket(
                    hour: CapacityHistory.hourStart(for: Self.now.addingTimeInterval(-age)),
                    sampleCount: 100,
                    memoryUsedSum: Double(used) * 100,
                    memoryUsedPeak: used,
                    memoryTotal: totalGigabytes * Self.gigabyte,
                    pressureElevatedSamples: Int(elevatedShare * 100),
                    pressureCriticalSamples: Int(criticalShare * 100),
                    swapUsedPeak: UInt64(swapGigabytes * Double(Self.gigabyte)),
                    diskUsed: diskUsedStart + diskGrowthPerDay * UInt64(day),
                    diskTotal: diskTotal))
            }
        }
        return CapacityHistory(buckets: buckets)
    }

    private static func advise(_ history: CapacityHistory) -> CapacityAdvice {
        CapacityAdvisor.advise(history: history, now: Self.now, calendar: Self.calendar)
    }

    @Test
    func `advice waits for a week of history`() {
        let advice = Self.advise(Self.history(days: 3, elevatedShare: 0.9))
        #expect(advice.memory.verdict == .collecting)
        #expect(advice.disk.verdict == .collecting)
        #expect(advice.daysObserved <= 4)
        #expect(advice.summary.contains("Still learning"))
    }

    @Test
    func `a Mac with headroom is left alone`() {
        let advice = Self.advise(Self.history(days: 14))
        #expect(advice.memory.verdict == .comfortable)
        #expect(advice.memory.recommendedGigabytes == nil)
        #expect(advice.memory.headline == "24 GB is comfortable for how you use this Mac")
        #expect(advice.disk.verdict == .comfortable)
        #expect(advice.summary == "This Mac has comfortable headroom for how you use it.")
    }

    @Test
    func `full memory alone is not a reason to upgrade`() {
        // macOS fills memory with caches; with no pressure and no swap, 21 of 24 GB in use is fine.
        let advice = Self.advise(Self.history(days: 14, usedGigabytes: 21))
        #expect(advice.memory.verdict == .comfortable)
    }

    @Test
    func `occasional pressure is called tight, not an upgrade`() {
        let advice = Self.advise(Self.history(days: 14, usedGigabytes: 20, elevatedShare: 0.05))
        #expect(advice.memory.verdict == .tight)
        #expect(advice.memory.recommendedGigabytes == nil)
        #expect(advice.summary.contains("No upgrade needed yet"))
    }

    @Test
    func `consistent memory pressure recommends the next size that fits demand`() {
        // 22 GB in use plus 3 GB swapped: 25 GB of demand, 30 GB with headroom, so 32 GB.
        let advice = Self.advise(Self.history(days: 14, usedGigabytes: 22, elevatedShare: 0.2, swapGigabytes: 3))
        #expect(advice.memory.verdict == .upgrade)
        #expect(advice.memory.recommendedGigabytes == 32)
        #expect(advice.memory.headline == "Consider 32 GB of memory (this Mac has 24 GB)")
        #expect(advice.memory.details.contains("Memory pressure was elevated 20% of the time."))
        #expect(advice.summary == "This Mac is regularly short on memory. A model with more memory would help.")
    }

    @Test
    func `heavy swapping on most days recommends more memory even without pressure`() {
        let advice = Self.advise(Self.history(days: 10, usedGigabytes: 23, swapGigabytes: 9))
        #expect(advice.memory.verdict == .upgrade)
        // 32 GB of demand with headroom is about 38 GB: the next size up is 48.
        #expect(advice.memory.recommendedGigabytes == 48)
    }

    @Test
    func `the recommended memory is always a real step up`() {
        // Demand below the current size still recommends the next tier, never the same one.
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: 10 * Double(Self.gigabyte), currentGigabytes: 16) == 24)
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: 70 * Double(Self.gigabyte), currentGigabytes: 64) == 96)
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: 9 * Double(Self.gigabyte), currentGigabytes: 8) == 16)
    }

    @Test
    func `a nearly full disk recommends more storage`() {
        let advice = Self.advise(Self.history(days: 14, diskUsedStart: 465_000_000_000))
        #expect(advice.disk.verdict == .upgrade)
        // 465 GB used wants about 744 GB to sit at 60% full: the next size is 1 TB.
        #expect(advice.disk.recommendedGigabytes == 1000)
        #expect(advice.disk.headline == "Consider 1 TB of storage (this Mac has 500 GB)")
    }

    @Test
    func `a disk filling quickly is flagged before it is full`() {
        // 80% full and growing 2 GB a day: about 50 days of room left.
        let advice = Self.advise(Self.history(
            days: 20,
            diskUsedStart: 362_000_000_000,
            diskGrowthPerDay: 2_000_000_000))
        #expect(advice.disk.verdict == .upgrade)
        // 38 GB gained over a little more than 19 days: just under 60 GB a month.
        #expect(advice.disk.details.contains("Growing by about 59 GB a month."))
        #expect(advice.disk.details.contains { $0.contains("fills in about") })
    }

    @Test
    func `a steady half full disk is plenty`() {
        let advice = Self.advise(Self.history(days: 14))
        #expect(advice.disk.headline == "500 GB of storage is plenty")
        #expect(advice.disk.details.contains("Usage has been steady."))
    }

    @Test
    func `disk advice counts only the days that have disk readings`() {
        // Six recorded hours a day, all inside one UTC calendar day, so test days match calendar days.
        // Two weeks of memory readings, but the disk was read on only the last seven of those days.
        let buckets = Self.history(days: 14, hoursPerDay: 6).buckets.map { bucket in
            var copy = bucket
            if bucket.hour < Self.now.addingTimeInterval(-7 * 86400 + 3600) {
                copy.diskUsed = 0
                copy.diskTotal = 0
            }
            return copy
        }
        let advice = Self.advise(CapacityHistory(buckets: buckets))
        #expect(advice.memory.details.contains("Based on 14 days of use."))
        #expect(advice.disk.verdict == .comfortable)
        #expect(advice.disk.details.contains("Based on 7 days of use."))
    }

    @Test
    func `sparse disk readings are not enough for disk advice`() {
        // Memory every day for two weeks; disk readings on only three of those days.
        let buckets = Self.history(days: 14, hoursPerDay: 6, diskUsedStart: 480_000_000_000).buckets.map { bucket in
            var copy = bucket
            if bucket.hour < Self.now.addingTimeInterval(-3 * 86400 + 3600) {
                copy.diskUsed = 0
                copy.diskTotal = 0
            }
            return copy
        }
        let advice = Self.advise(CapacityHistory(buckets: buckets))
        #expect(advice.memory.verdict == .comfortable)
        #expect(advice.disk.verdict == .collecting)
        #expect(advice.disk.details == ["3 of 7 days of disk readings recorded so far."])
    }

    @Test
    func `old disk readings are not advice about the disk now`() {
        // The disk was last read five days ago; memory readings continued since.
        let buckets = Self.history(days: 20, diskUsedStart: 480_000_000_000).buckets.map { bucket in
            var copy = bucket
            if bucket.hour > Self.now.addingTimeInterval(-5 * 86400) {
                copy.diskUsed = 0
                copy.diskTotal = 0
            }
            return copy
        }
        let advice = Self.advise(CapacityHistory(buckets: buckets))
        #expect(advice.disk.verdict == .collecting)
    }

    @Test
    func `disk growth is measured across the disk readings only`() {
        // Disk readings start ten days ago (2 GB a day since); memory readings go back twenty days.
        let buckets = Self.history(
            days: 20,
            hoursPerDay: 6,
            diskUsedStart: 300_000_000_000,
            diskGrowthPerDay: 2_000_000_000).buckets.map { bucket in
                var copy = bucket
                if bucket.hour < Self.now.addingTimeInterval(-10 * 86400 + 3600) {
                    copy.diskUsed = 0
                    copy.diskTotal = 0
                }
                return copy
            }
        let advice = Self.advise(CapacityHistory(buckets: buckets))
        #expect(advice.disk.details.contains("Based on 10 days of use."))
        #expect(advice.disk.details.contains { $0.hasPrefix("Growing by about") })
    }

    @Test
    func `only the last thirty days count`() {
        // Heavy pressure two months ago, calm since.
        var old = Self.history(days: 14, elevatedShare: 0.5).buckets
        old = old.map { bucket in
            var shifted = bucket
            shifted.hour = bucket.hour.addingTimeInterval(-60 * 86400)
            return shifted
        }
        let recent = Self.history(days: 14).buckets
        let advice = Self.advise(CapacityHistory(buckets: old + recent))
        #expect(advice.memory.verdict == .comfortable)
    }

    @Test
    func `readings accumulate into hourly buckets`() {
        var history = CapacityHistory()
        let start = CapacityHistory.hourStart(for: Self.now)
        let sample = CapacitySample(
            memoryUsed: 10 * Self.gigabyte, memoryTotal: 24 * Self.gigabyte, pressure: .warning,
            swapUsed: Self.gigabyte, diskUsed: 100, diskTotal: 500)
        history.record(sample, at: start.addingTimeInterval(60))
        history.record(
            CapacitySample(memoryUsed: 14 * Self.gigabyte, memoryTotal: 24 * Self.gigabyte, pressure: .critical),
            at: start.addingTimeInterval(120))
        history.record(sample, at: start.addingTimeInterval(3700))

        #expect(history.buckets.count == 2)
        let first = history.buckets[0]
        #expect(first.sampleCount == 2)
        #expect(first.memoryUsedPeak == 14 * Self.gigabyte)
        #expect(first.memoryUsedAverage == Double(12 * Self.gigabyte))
        #expect(first.pressureElevatedSamples == 2)
        #expect(first.pressureCriticalSamples == 1)
        #expect(first.swapUsedPeak == Self.gigabyte)
        // A reading without disk data keeps the last known disk figures.
        #expect(first.diskTotal == 500)
    }

    @Test
    func `history older than the retention period is dropped`() {
        var history = CapacityHistory()
        let sample = CapacitySample(memoryUsed: Self.gigabyte, memoryTotal: 24 * Self.gigabyte)
        history.record(sample, at: Self.now.addingTimeInterval(-100 * 86400))
        history.record(sample, at: Self.now.addingTimeInterval(-10 * 86400))
        history.record(sample, at: Self.now)
        #expect(history.buckets.count == 2)
    }

    @Test
    func `history survives a save and load`() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capacity-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }

        var history = CapacityHistory()
        history.record(
            CapacitySample(memoryUsed: 9 * Self.gigabyte, memoryTotal: 24 * Self.gigabyte, swapUsed: 5),
            at: Date())
        #expect(CapacityRecorder.write(history, to: url))
        #expect(CapacityRecorder.load(from: url) == history)
        #expect(CapacityRecorder.load(from: url.appendingPathExtension("missing")) == nil)
    }

    @Test
    func `percentiles use the nearest rank`() {
        #expect(CapacityAdvisor.percentile(0.95, of: (1...100).map(Double.init)) == 95)
        #expect(CapacityAdvisor.percentile(0.5, of: [3, 1, 2]) == 2)
        #expect(CapacityAdvisor.percentile(0.95, of: [7]) == 7)
        #expect(CapacityAdvisor.percentile(0.95, of: []) == 0)
    }

    @Test
    func `a live reading describes this machine`() throws {
        let sample = try #require(CapacityRecorder.sampleNow())
        #expect(sample.memoryTotal > 0)
        #expect(sample.memoryUsed <= sample.memoryTotal)
        #expect(sample.diskUsed <= sample.diskTotal)
    }

    @MainActor
    @Test
    func `the menu states the verdict in plain words`() {
        let advice = Self.advise(Self.history(days: 14, usedGigabytes: 22, elevatedShare: 0.2, swapGigabytes: 3))
        let menu = SystemStatsMenu.make(snapshot: SystemStatsSnapshot(), processes: [], unit: .celsius, advice: advice)
        let text = menu.items.map(\.title).joined(separator: "\n").replacingOccurrences(of: "\n", with: " ")
        #expect(text.contains("Is This Mac Enough?"))
        #expect(text.contains("Memory: Consider 32 GB of memory"))
        #expect(SystemStatsMenu.wrapped("one two three four", width: 9) == "one two\nthree\nfour")
    }
}
