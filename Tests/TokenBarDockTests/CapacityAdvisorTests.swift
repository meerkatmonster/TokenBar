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
        swapTrafficGigabytesPerHour: Double? = nil,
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
                    diskTotal: diskTotal,
                    swapTrafficBytes: swapTrafficGigabytesPerHour.map { UInt64($0 * Double(Self.gigabyte)) }))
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
        // Half a gigabyte moved to or from swap in each of eight hours: 4 GB of swapping a day.
        let advice = Self.advise(Self.history(
            days: 10, usedGigabytes: 23, swapGigabytes: 9, swapTrafficGigabytesPerHour: 0.5))
        #expect(advice.memory.verdict == .upgrade)
        // 32 GB of demand with headroom is about 38 GB: the next size up is 48.
        #expect(advice.memory.recommendedGigabytes == 48)
        // Readings fall on both sides of midnight, so the day count includes partial days.
        #expect(advice.memory.details.contains { $0.hasPrefix("Heavy swapping on") })
    }

    @Test(arguments: [nil, 0.0] as [Double?])
    func `swap that stays allocated without swapping is not a reason to upgrade`(trafficPerHour: Double?) {
        // 3 GB left in swap by an earlier workload, every day, with no pressure. Nil traffic is history recorded
        // before traffic was measured; zero is a Mac that measured it and found none.
        let advice = Self.advise(Self.history(days: 7, swapGigabytes: 3, swapTrafficGigabytesPerHour: trafficPerHour))
        #expect(advice.memory.verdict == .comfortable)
        #expect(advice.memory.recommendedGigabytes == nil)
        #expect(!advice.memory.details.contains { $0.hasPrefix("Heavy swapping") })
    }

    @Test
    func `in older history allocated swap counts as swapping only under memory pressure`() {
        // Pressure on 5% of readings is below the upgrade mark alone; with 9 GB in swap at the same time it is not.
        let advice = Self.advise(Self.history(days: 7, elevatedShare: 0.05, swapGigabytes: 9))
        #expect(advice.memory.verdict == .upgrade)
        // Readings fall on both sides of midnight, so the day count includes partial days.
        #expect(advice.memory.details.contains { $0.hasPrefix("Heavy swapping on") })
        // Measured traffic replaces the guess: the same allocation with none moving is only tight.
        let measured = Self.advise(Self.history(
            days: 7, elevatedShare: 0.05, swapGigabytes: 9, swapTrafficGigabytesPerHour: 0))
        #expect(measured.memory.verdict == .tight)
    }

    @Test
    func `demand counts memory and swap at the same reading, not their separate peaks`() throws {
        var history = CapacityHistory()
        let hour = CapacityHistory.hourStart(for: Self.now)
        history.record(
            CapacitySample(memoryUsed: 20 * Self.gigabyte, memoryTotal: 24 * Self.gigabyte, swapUsed: 0),
            at: hour.addingTimeInterval(60))
        history.record(
            CapacitySample(
                memoryUsed: 4 * Self.gigabyte, memoryTotal: 24 * Self.gigabyte, swapUsed: 10 * Self.gigabyte),
            at: hour.addingTimeInterval(120))
        let bucket = try #require(history.buckets.first)
        #expect(bucket.demand == 20 * Self.gigabyte)
        // Older history kept only the peaks; their sum stands in, and a new reading starts from it.
        let legacy = CapacityBucket(
            hour: hour, sampleCount: 1, memoryUsedSum: Double(20 * Self.gigabyte), memoryUsedPeak: 20 * Self.gigabyte,
            memoryTotal: 24 * Self.gigabyte, swapUsedPeak: 10 * Self.gigabyte)
        #expect(legacy.demand == 30 * Self.gigabyte)
        var continued = CapacityHistory(buckets: [legacy])
        continued.record(
            CapacitySample(memoryUsed: Self.gigabyte, memoryTotal: 24 * Self.gigabyte), at: hour.addingTimeInterval(60))
        #expect(continued.buckets.first?.demandPeak == 30 * Self.gigabyte)
    }

    @Test
    func `swap traffic is the change in the kernel's running count`() {
        let meter = CapacityRecorder.SwapTrafficMeter()
        #expect(meter.next(1000) == nil)
        #expect(meter.next(1500) == 500)
        #expect(meter.next(1500) == 0)
        // A count that went backwards or could not be read gives no figure, and the next one starts again.
        #expect(meter.next(1200) == nil)
        #expect(meter.next(nil) == nil)
        #expect(meter.next(2000) == nil)
        #expect(meter.next(2100) == 100)
    }

    @Test
    func `the recommended memory is always a real step up`() {
        // Demand below the current size still recommends the next tier, never the same one.
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: 10 * Double(Self.gigabyte), currentGigabytes: 16) == 24)
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: 70 * Double(Self.gigabyte), currentGigabytes: 64) == 96)
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: 9 * Double(Self.gigabyte), currentGigabytes: 8) == 16)
    }

    @Test
    func `no recommendation names the current size or one below demand`() {
        let gigabyte = Double(Self.gigabyte)
        // Already the largest size: nothing to recommend.
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: 100 * gigabyte, currentGigabytes: 512) == nil)
        #expect(CapacityAdvisor.recommendedDisk(usedBytes: 7_900_000_000_000, currentGigabytes: 8000) == nil)
        // Full headroom is out of reach but the largest size holds the demand: that size, not the smallest step.
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: 450 * gigabyte, currentGigabytes: 192) == 512)
        // Even the largest size is below the demand itself.
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: 600 * gigabyte, currentGigabytes: 192) == nil)
        // 3.9 TB used on a 4 TB disk wants 6.24 TB: 8 TB. 5.6 TB on 6 TB wants 8.96 TB: 8 TB is the largest step.
        #expect(CapacityAdvisor.recommendedDisk(usedBytes: 3_900_000_000_000, currentGigabytes: 4000) == 8000)
        #expect(CapacityAdvisor.recommendedDisk(usedBytes: 5_600_000_000_000, currentGigabytes: 6000) == 8000)
    }

    @Test
    func `memory short at the largest size says so instead of naming a size`() {
        let advice = Self.advise(Self.history(days: 7, totalGigabytes: 512, usedGigabytes: 500, elevatedShare: 0.5))
        #expect(advice.memory.verdict == .upgrade)
        #expect(advice.memory.recommendedGigabytes == nil)
        #expect(advice.memory.headline == "Short on memory, and 512 GB is already the largest size")
        #expect(advice.summary == "This Mac is regularly short on memory, and no larger memory size would cover it.")
    }

    @Test
    func `memory beyond the largest size says the largest falls short`() {
        // 192 GB with 450 GB of demand: 512 GB holds it, with less than the usual headroom, and says so.
        let near = Self.advise(Self.history(
            days: 7, totalGigabytes: 192, usedGigabytes: 180, elevatedShare: 0.5, swapGigabytes: 270))
        #expect(near.memory.recommendedGigabytes == 512)
        #expect(near.memory.details.contains {
            $0.hasPrefix("512 GB is the largest size: it covers the busiest hours, with less headroom")
        })
        let beyond = Self.advise(Self.history(
            days: 7, totalGigabytes: 192, usedGigabytes: 190, elevatedShare: 0.5, swapGigabytes: 400))
        #expect(beyond.memory.recommendedGigabytes == nil)
        #expect(beyond.memory.headline == "Short on memory, beyond the largest size (512 GB)")
    }

    @Test
    func `a full disk at the largest size says so instead of naming a size`() {
        let advice = Self.advise(Self.history(
            days: 7, diskTotal: 8_000_000_000_000, diskUsedStart: 7_600_000_000_000))
        #expect(advice.disk.verdict == .upgrade)
        #expect(advice.disk.recommendedGigabytes == nil)
        #expect(advice.disk.headline == "Short on storage, and 8 TB is already the largest size")
        #expect(advice.summary
            == "This Mac is running out of disk space, and no larger built-in storage size is available.")
        let partial = Self.advise(Self.history(
            days: 7, diskTotal: 6_000_000_000_000, diskUsedStart: 5_600_000_000_000))
        #expect(partial.disk.recommendedGigabytes == 8000)
        #expect(partial.disk.details.contains("8 TB is the largest size: it would be about 70% full."))
    }

    @Test
    func `terabytes read the same in the headline and the details`() {
        #expect(CapacityAdvisor.diskSize(3997) == "4 TB")
        #expect(CapacityAdvisor.decimalGigabytes(3_997_000_000_000) == "4 TB")
        #expect(CapacityAdvisor.diskSize(3500) == "3.5 TB")
        #expect(CapacityAdvisor.diskSize(1000) == "1 TB")
        #expect(CapacityAdvisor.diskSize(500) == "500 GB")
        #expect(CapacityAdvisor.decimalGigabytes(999_600_000_000) == "1 TB")
        let advice = Self.advise(Self.history(
            days: 14, diskTotal: 3_997_000_000_000, diskUsedStart: 3_700_000_000_000))
        #expect(advice.disk.headline == "Consider 8 TB of storage (this Mac has 4 TB)")
        #expect(advice.disk.details.first == "3.7 TB of 4 TB used (93%), not counting space macOS can free up.")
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
    func `a reading for an hour before the oldest bucket is filed first`() {
        var history = CapacityHistory()
        let hour = CapacityHistory.hourStart(for: Self.now)
        let sample = CapacitySample(memoryUsed: Self.gigabyte, memoryTotal: 24 * Self.gigabyte)
        history.record(sample, at: hour.addingTimeInterval(7200))
        history.record(sample, at: hour)
        history.record(sample, at: hour.addingTimeInterval(3600))
        #expect(history.buckets.map(\.hour) == [hour, hour.addingTimeInterval(3600), hour.addingTimeInterval(7200)])
    }

    @Test
    func `the latest reading of an hour sets its disk figures, whatever order they arrive in`() {
        var history = CapacityHistory()
        let hour = CapacityHistory.hourStart(for: Self.now)
        let memory = 24 * Self.gigabyte
        history.record(
            CapacitySample(memoryUsed: Self.gigabyte, memoryTotal: memory, diskUsed: 300, diskTotal: 1000),
            at: hour.addingTimeInterval(1800))
        // The clock is turned back: this reading is older and must not replace the newer disk figure.
        history.record(
            CapacitySample(memoryUsed: Self.gigabyte, memoryTotal: memory, diskUsed: 100, diskTotal: 1000),
            at: hour.addingTimeInterval(600))
        #expect(history.buckets.count == 1)
        #expect(history.buckets.first?.diskUsed == 300)
        #expect(history.buckets.first?.firstSampleAt == hour.addingTimeInterval(600))
        #expect(history.buckets.first?.lastSampleAt == hour.addingTimeInterval(1800))
    }

    @Test
    func `stored records of one hour combine into one bucket`() {
        let hour = CapacityHistory.hourStart(for: Self.now)
        let first = CapacityBucket(
            hour: hour, sampleCount: 2, memoryUsedSum: 4, memoryUsedPeak: 3, memoryTotal: 10,
            pressureElevatedSamples: 1, swapUsedPeak: 5, diskUsed: 20, diskTotal: 100,
            firstSampleAt: hour.addingTimeInterval(60), lastSampleAt: hour.addingTimeInterval(120),
            swapTrafficBytes: 7)
        let second = CapacityBucket(
            hour: hour, sampleCount: 3, memoryUsedSum: 6, memoryUsedPeak: 2, memoryTotal: 10,
            pressureElevatedSamples: 2, pressureCriticalSamples: 1, swapUsedPeak: 1, diskUsed: 30, diskTotal: 100,
            firstSampleAt: hour.addingTimeInterval(30), lastSampleAt: hour.addingTimeInterval(900))
        let history = CapacityHistory(buckets: [first, second])
        #expect(history.buckets.count == 1)
        let merged = history.buckets[0]
        #expect(merged.sampleCount == 5)
        #expect(merged.memoryUsedSum == 10)
        #expect(merged.memoryUsedPeak == 3)
        #expect(merged.pressureElevatedSamples == 3)
        #expect(merged.pressureCriticalSamples == 1)
        #expect(merged.swapUsedPeak == 5)
        // The record whose last reading is newer has the hour's disk figures.
        #expect(merged.diskUsed == 30)
        #expect(merged.firstSampleAt == hour.addingTimeInterval(30))
        #expect(merged.lastSampleAt == hour.addingTimeInterval(900))
        #expect(merged.swapTrafficBytes == 7)
        #expect(merged.isValid(now: Self.now))
    }

    @Test
    func `history saved before the new fields loads and keeps recording`() throws {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("capacity-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.json")
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let hour = CapacityHistory.hourStart(for: Self.now).addingTimeInterval(-3600)
        let json = """
        {"buckets":[{"hour":\(hour.timeIntervalSince1970),"sampleCount":2,"memoryUsedSum":8,"memoryUsedPeak":5,
        "memoryTotal":10,"pressureElevatedSamples":0,"pressureCriticalSamples":0,"swapUsedPeak":3,"diskUsed":1,
        "diskTotal":2}]}
        """
        try Data(json.utf8).write(to: url)
        var history = try #require(CapacityRecorder.load(from: url, now: Self.now))
        let bucket = try #require(history.buckets.first)
        #expect(bucket.firstSampleAt == nil)
        #expect(bucket.swapTrafficBytes == nil)
        #expect(bucket.demand == 8)
        history.record(CapacitySample(memoryUsed: 1, memoryTotal: 10, swapTraffic: 4), at: hour.addingTimeInterval(60))
        #expect(history.buckets.count == 1)
        #expect(history.buckets.first?.swapTrafficBytes == 4)
        #expect(CapacityRecorder.write(history, to: url))
        #expect(CapacityRecorder.load(from: url, now: Self.now) == history)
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
    func `advice survives stored counts too large to add up`() throws {
        // Hand-built buckets bypass load validation; the advisor must still not trap on overflow.
        let buckets = Self.history(days: 14).buckets.map { bucket in
            var copy = bucket
            copy.sampleCount = .max
            copy.pressureElevatedSamples = .max
            copy.pressureCriticalSamples = .max
            return copy
        }
        var history = CapacityHistory(buckets: buckets)
        let advice = Self.advise(history)
        #expect(advice.memory.verdict == .upgrade)
        #expect(advice.memory.details.contains("Memory pressure was elevated 100% of the time."))
        history.record(
            CapacitySample(memoryUsed: Self.gigabyte, memoryTotal: 24 * Self.gigabyte, pressure: .critical),
            at: try #require(history.buckets.last).hour.addingTimeInterval(60))
        #expect(history.buckets.last?.sampleCount == .max)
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
        // The kernel's swap counters are readable, so a second reading of a run reports the traffic between them.
        #expect(CapacityRecorder.SwapTrafficMeter.readTotal() != nil)
        let meter = CapacityRecorder.SwapTrafficMeter()
        #expect(CapacityRecorder.sampleNow(swapTraffic: meter)?.swapTraffic == nil)
        #expect(CapacityRecorder.sampleNow(swapTraffic: meter)?.swapTraffic != nil)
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

struct CapacityRecorderTests {
    private static let gigabyte: UInt64 = 1_073_741_824

    private static func temporaryFile() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("capacity-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("history.json")
    }

    private static func mode(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return try #require(attributes[.posixPermissions] as? Int)
    }

    static func readings(in history: CapacityHistory) -> Int {
        history.buckets.reduce(0) { $0 + $1.sampleCount }
    }

    private static func sampleHistory() -> CapacityHistory {
        var history = CapacityHistory()
        history.record(
            CapacitySample(memoryUsed: 9 * Self.gigabyte, memoryTotal: 24 * Self.gigabyte, diskUsed: 10, diskTotal: 20),
            at: Date().addingTimeInterval(-3600))
        return history
    }

    @Test
    func `the history file and its folder are readable by the owner only`() throws {
        let url = Self.temporaryFile()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }

        #expect(CapacityRecorder.write(Self.sampleHistory(), to: url))
        #expect(try Self.mode(of: folder) == 0o700)
        #expect(try Self.mode(of: url) == 0o600)

        // Wider permissions left by an earlier build are tightened, and the replacement keeps 0600.
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        #expect(CapacityRecorder.write(Self.sampleHistory(), to: url))
        #expect(try Self.mode(of: folder) == 0o700)
        #expect(try Self.mode(of: url) == 0o600)
        #expect(try FileManager.default.contentsOfDirectory(atPath: folder.path) == ["history.json"])
    }

    @Test
    func `loading refuses links, folders, and oversized files`() throws {
        let url = Self.temporaryFile()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        #expect(CapacityRecorder.write(Self.sampleHistory(), to: url))
        #expect(CapacityRecorder.load(from: url) != nil)

        let link = folder.appendingPathComponent("link.json")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: url)
        #expect(CapacityRecorder.load(from: link) == nil)

        let directory = folder.appendingPathComponent("directory.json", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        #expect(CapacityRecorder.load(from: directory) == nil)

        let large = folder.appendingPathComponent("large.json")
        var padded = try Data(contentsOf: url)
        padded.append(Data(repeating: 0x20, count: CapacityRecorder.maximumFileSize))
        try padded.write(to: large)
        #expect(CapacityRecorder.load(from: large) == nil)
    }

    @Test
    func `loading drops buckets with impossible values`() throws {
        let url = Self.temporaryFile()
        let folder = url.deletingLastPathComponent()
        defer { try? FileManager.default.removeItem(at: folder) }
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let hour = 1_800_000_000 - 7200
        let total = 24 * Self.gigabyte
        func bucket(
            hour: Int = hour,
            count: String = "60",
            used: UInt64 = 8 * 1_073_741_824,
            elevated: Int = 0,
            critical: Int = 0,
            memoryTotal: String? = nil,
            diskUsed: String = "100",
            diskTotal: String = "200")
            -> String
        {
            """
            {"hour":\(hour),"sampleCount":\(count),"memoryUsedSum":\(Double(used) * 60),"memoryUsedPeak":\(used),
            "memoryTotal":\(memoryTotal ?? String(total)),"pressureElevatedSamples":\(elevated),
            "pressureCriticalSamples":\(critical),"swapUsedPeak":0,"diskUsed":\(diskUsed),"diskTotal":\(diskTotal)}
            """
        }
        let buckets = [
            bucket(),
            bucket(hour: hour + 86400),  // in the future
            bucket(hour: hour - 3600, used: 30 * Self.gigabyte),  // used more than the total
            bucket(hour: hour - 7200, count: "9223372036854775807"),  // absurd count
            bucket(hour: hour - 10800, count: "-5"),  // negative count
            bucket(hour: hour - 14400, elevated: 61),  // more elevated readings than readings
            bucket(hour: hour - 18000, elevated: 1, critical: 2),  // more critical than elevated
            bucket(hour: hour - 21600, memoryTotal: "-1"),  // negative bytes: undecodable bucket
            bucket(hour: hour - 25200, diskUsed: "300"),  // disk used more than the disk
            bucket(hour: hour - 28800, elevated: 10, critical: 5),  // valid
        ]
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("{\"buckets\":[\(buckets.joined(separator: ","))]}".utf8).write(to: url)

        let history = try #require(CapacityRecorder.load(from: url, now: now))
        #expect(history.buckets.map(\.hour.timeIntervalSince1970) == [Double(hour - 28800), Double(hour)])
        #expect(history.buckets.allSatisfy { $0.isValid(now: now) })
    }

    @MainActor
    @Test
    func `stopping writes the samples taken since the last save before returning`() throws {
        let url = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = CapacityRecorder(fileURL: url)
        recorder.start()
        let sample = CapacitySample(memoryUsed: 4 * Self.gigabyte, memoryTotal: 24 * Self.gigabyte)
        for _ in 0..<3 {
            recorder.record(sample)
        }
        // Only the first reading after starting is saved straight away.
        recorder.queue.sync {}
        #expect(CapacityRecorder.load(from: url).map(Self.readings) == 1)
        recorder.stop()

        let saved = try #require(CapacityRecorder.load(from: url))
        #expect(saved == recorder.history)
        #expect(Self.readings(in: saved) == 3)
    }
}

extension CapacityAdvisorTests {
    @Test
    func `with recording off and too little history the advice says recording is off`() {
        let advice = CapacityAdvisor.advise(
            history: Self.history(days: 3, hoursPerDay: 1),
            isRecording: false,
            now: Self.now,
            calendar: Self.calendar)
        #expect(advice.memory.verdict == .off)
        #expect(advice.disk.verdict == .off)
        #expect(advice.hasNoAdviceWhileOff)
        #expect(advice.summary.contains("Recording is off"))
        #expect(!advice.summary.contains("Still learning"))
        #expect(advice.daysStored == 3)
    }

    @Test
    func `with recording off a stored week still gives findings but says it is not updated`() {
        let advice = CapacityAdvisor.advise(
            history: Self.history(days: 14),
            isRecording: false,
            now: Self.now,
            calendar: Self.calendar)
        #expect(advice.memory.verdict == .comfortable)
        #expect(advice.disk.verdict == .comfortable)
        #expect(!advice.hasNoAdviceWhileOff)
        #expect(advice.summary.contains("Recording is off"))
        #expect(advice.summary.contains("not being updated"))
    }

    @Test
    func `days stored counts the whole history, not just the analysis window`() {
        let advice = Self.advise(Self.history(days: 45, hoursPerDay: 1))
        #expect(advice.daysObserved <= 31)
        #expect(advice.daysStored == 45)
        #expect(advice.isRecording)
    }

    @MainActor
    @Test
    func `the menu says recording is off and points to the switch`() {
        let advice = CapacityAdvisor.advise(
            history: CapacityHistory(),
            isRecording: false,
            now: Self.now,
            calendar: Self.calendar)
        let menu = SystemStatsMenu.make(
            snapshot: SystemStatsSnapshot(),
            processes: [],
            unit: .celsius,
            advice: advice,
            showCapacityDetails: {})
        let text = menu.items.map(\.title).joined(separator: "\n").replacingOccurrences(of: "\n", with: " ")
        #expect(text.contains("Is This Mac Enough?"))
        #expect(text.contains("Recording is off"))
        #expect(!text.contains("Still learning"))
        #expect(!text.contains("days recorded so far"))
        #expect(text.contains("Turn On Recording in Settings…"))
    }
}

extension CapacityRecorderTests {
    private static let sample = CapacitySample(
        memoryUsed: 4 * 1_073_741_824,
        memoryTotal: 24 * 1_073_741_824,
        diskUsed: 100_000_000_000,
        diskTotal: 500_000_000_000)

    /// Eight days of readings ending just now: enough for real advice.
    private static func weekOfHistory() -> CapacityHistory {
        var history = CapacityHistory()
        let now = Date()
        for age in stride(from: 8 * 24, through: 1, by: -6) {
            history.record(Self.sample, at: now.addingTimeInterval(-Double(age) * 3600))
        }
        return history
    }

    @MainActor
    @Test
    func `with recording off nothing is sampled or written`() throws {
        let url = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = CapacityRecorder(fileURL: url)
        recorder.start()
        #expect(recorder.isRecording)
        recorder.record(Self.sample)
        recorder.stop()
        #expect(!recorder.isRecording)
        let kept = recorder.history
        #expect(CapacityRecorder.load(from: url) == kept)

        // Readings that still arrive, from the timer or anywhere else, are ignored and nothing is written.
        try FileManager.default.removeItem(at: url)
        for _ in 0..<25 {
            recorder.record(Self.sample)
        }
        recorder.save()
        recorder.stop()
        recorder.queue.sync {}
        #expect(recorder.history == kept)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(recorder.advice.isRecording == false)
        #expect(recorder.advice.summary.contains("Recording is off"))
    }

    @MainActor
    @Test
    func `a reading from a timer that has been replaced is dropped`() {
        let recorder = CapacityRecorder(fileURL: nil)
        recorder.start()
        defer { recorder.stop() }
        recorder.record(Self.sample, generation: -1)
        #expect(recorder.history.buckets.isEmpty)
        recorder.record(Self.sample)
        #expect(recorder.history.buckets.count == 1)
    }

    @MainActor
    @Test(arguments: [true, false])
    func `clearing removes the file and returns the advice to its starting state`(recording: Bool) throws {
        let url = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        #expect(CapacityRecorder.write(Self.weekOfHistory(), to: url))
        let recorder = CapacityRecorder(fileURL: url)
        #expect(recorder.advice.memory.verdict == .comfortable)
        #expect(recorder.advice.daysStored >= 8)
        if recording {
            recorder.start()
        }
        defer { recorder.stop() }
        var updates = 0
        recorder.onUpdate = { updates += 1 }

        recorder.clear()

        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(recorder.history == CapacityHistory())
        #expect(recorder.advice == CapacityAdvisor.advise(history: CapacityHistory(), isRecording: recording))
        #expect(recorder.advice.daysStored == 0)
        #expect(recorder.isRecording == recording)
        #expect(updates == 1)
        // Only the history file goes; the folder is left for the next save.
        #expect(try FileManager.default.contentsOfDirectory(atPath: url.deletingLastPathComponent().path).isEmpty)
    }

    @MainActor
    @Test
    func `a save queued before clearing cannot bring the history back`() throws {
        let url = Self.temporaryFile()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let recorder = CapacityRecorder(fileURL: url)
        recorder.start()
        defer { recorder.stop() }
        for _ in 0..<3 {
            recorder.record(Self.sample)
        }

        // Hold the writer so the save is still waiting when the clear starts.
        let release = DispatchSemaphore(value: 0)
        recorder.queue.async { release.wait() }
        recorder.save()
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.2) { release.signal() }
        recorder.clear()

        recorder.queue.sync {}
        #expect(!FileManager.default.fileExists(atPath: url.path))
        #expect(recorder.history == CapacityHistory())

        // Stopping with nothing recorded since the clear writes nothing either.
        recorder.stop()
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }
}
