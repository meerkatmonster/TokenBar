import Foundation
import Testing
@testable import TokenBarDock

struct CapacityEdgeCaseTests {
    private static let gibibyte: UInt64 = 1 << 30
    private static let sample = CapacitySample(memoryUsed: 4 * gibibyte, memoryTotal: 16 * gibibyte)
    private static let start = Date(timeIntervalSince1970: 1_767_528_000)
    private static let day: TimeInterval = 86400

    @Test(arguments: [
        ["2026-03-08T06:50:00Z", "2026-03-08T07:10:00Z"],
        ["2026-11-01T05:10:00Z", "2026-11-01T06:10:00Z"],
    ])
    func `the skipped and repeated DST hours are recorded by elapsed time`(timestamps: [String]) throws {
        let formatter = ISO8601DateFormatter()
        let dates = try timestamps.map { timestamp in try #require(formatter.date(from: timestamp)) }
        var history = CapacityHistory()
        for date in dates {
            history.record(Self.sample, at: date)
        }
        #expect(history.buckets.count == 2)
        #expect(history.buckets.last?.hour.timeIntervalSince(history.buckets[0].hour) == 3600)
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "America/New_York"))
        #expect(history.daysStored(calendar: calendar) == 1)
    }

    // QA: demonstrates defect
    @Test
    func `recording counts both local days around midnight after a half hour DST change`() throws {
        let formatter = ISO8601DateFormatter()
        let beforeMidnight = try #require(formatter.date(from: "2026-04-05T13:20:00Z"))
        let afterMidnight = try #require(formatter.date(from: "2026-04-05T13:35:00Z"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Australia/Lord_Howe"))
        try #require(!calendar.isDate(beforeMidnight, inSameDayAs: afterMidnight))
        var history = CapacityHistory()
        history.record(Self.sample, at: beforeMidnight)
        history.record(Self.sample, at: afterMidnight)
        #expect(history.daysStored(calendar: calendar) == 2)
    }

    // QA: demonstrates defect
    @Test
    func `turning the clock back into a recorded hour merges readings in chronological order`() throws {
        let earlier = Self.start
        let later = earlier.addingTimeInterval(3600)
        var history = CapacityHistory()
        for date in [earlier, later, earlier.addingTimeInterval(60), later.addingTimeInterval(60)] {
            history.record(Self.sample, at: date)
        }
        let first = try #require(history.buckets.first)
        let hour = CapacityHistory.hourStart(for: earlier)
        #expect(history.buckets.map(\.hour) == [hour, hour.addingTimeInterval(3600)])
        #expect(first.sampleCount == 2)
        #expect(history.buckets.last?.sampleCount == 2)
    }

    // QA: demonstrates defect
    @Test
    func `advice ignores future samples after a clock correction`() {
        let now = Self.start
        var history = CapacityHistory()
        for day in 1...7 {
            for hour in 0..<4 {
                history.record(Self.sample, at: now.addingTimeInterval(Double(day) * Self.day + Double(hour) * 3600))
            }
        }
        let advice = CapacityAdvisor.advise(history: history, now: now, calendar: Self.utc)
        #expect(advice.hoursObserved == 0)
        #expect(advice.daysObserved == 0)
        #expect(advice.memory.verdict == .collecting)
    }

    @Test
    func `gaps do not prevent advice at exactly seven observed days and twenty four hours`() {
        var history = CapacityHistory()
        let offsets = [0, 1, 4, 7, 11, 15, 20]
        for (index, day) in offsets.enumerated() {
            for hour in 0..<(index < 3 ? 4 : 3) {
                history.record(
                    Self.sample,
                    at: Self.start.addingTimeInterval(Double(day) * Self.day + Double(hour) * 3600))
            }
        }
        let now = Self.start.addingTimeInterval(20 * Self.day + 4 * 3600)
        let advice = CapacityAdvisor.advise(history: history, now: now, calendar: Self.utc)
        #expect(advice.daysObserved == 7)
        #expect(advice.hoursObserved == 24)
        #expect(advice.memory.verdict == .comfortable)
        #expect(advice.disk.verdict == .collecting)
    }

    @Test
    func `a forward jump past retention keeps the fresh bucket and prunes old history`() {
        var history = CapacityHistory()
        history.record(Self.sample, at: Self.start)
        let now = Self.start.addingTimeInterval(91 * Self.day)
        history.record(Self.sample, at: now)
        #expect(history.buckets.map(\.hour) == [CapacityHistory.hourStart(for: now)])
        #expect(history.buckets.first?.sampleCount == 1)
    }

    @Test
    func `the recorder preserves valid entries beside corrupt numeric and type payloads`() throws {
        let url = try Self.fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let good = Self.bucketJSON(at: Self.start)
        let malformed: [(key: String, value: Any)] = [
            ("hour", ["unexpected": true]),
            ("sampleCount", -1),
            ("sampleCount", Int.max),
            ("memoryUsedSum", -1),
            ("memoryUsedSum", "NaN"),
            ("memoryUsedSum", 1e300),
            ("memoryTotal", UInt64.max),
            ("diskTotal", "512"),
            ("pressureCriticalSamples", 2),
        ]
        var entries: [Any] = malformed.map { entry in good.merging([entry.key: entry.value], uniquingKeysWith: { $1 }) }
        entries.insert(good, at: entries.count / 2)
        entries.append([0, 1, 2])
        try JSONSerialization.data(withJSONObject: ["buckets": entries]).write(to: url)
        let loaded = try #require(CapacityRecorder.load(from: url, now: Self.start.addingTimeInterval(3600)))
        #expect(loaded.buckets.count == 1)
        #expect(loaded.buckets.first?.hour == Self.start)
        try Data(#"{"buckets":{}}"#.utf8).write(to: url)
        #expect(CapacityRecorder.load(from: url, now: Self.start) == nil)
    }

    // QA: demonstrates defect
    @Test
    func `the recorder rejects a named pipe without waiting for a writer`() throws {
        let url = try Self.fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try #require(mkfifo(url.path, 0o600) == 0)

        let load = DispatchGroup()
        let started = DispatchSemaphore(value: 0)
        load.enter()
        DispatchQueue.global(qos: .userInitiated).async {
            defer { load.leave() }
            started.signal()
            #expect(CapacityRecorder.load(from: url, now: Self.start) == nil)
        }

        try #require(started.wait(timeout: .now() + .seconds(2)) == .success)
        let result = load.wait(timeout: .now() + .milliseconds(500))
        if result == .timedOut {
            // Let a blocking reader finish before the fixture is removed.
            let writer = open(url.path, O_WRONLY | O_NONBLOCK)
            try #require(writer >= 0)
            defer { close(writer) }
            try #require(load.wait(timeout: .now() + .seconds(2)) == .success)
        }
        #expect(result == .success)
    }

    // QA: demonstrates defect
    @Test
    func `duplicate stored buckets cannot qualify sparse history for upgrade advice`() throws {
        let url = try Self.fixtureURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let days = (0..<7).map { Self.bucketJSON(at: Self.start.addingTimeInterval(Double($0) * Self.day)) }
        let entries = days + Array(repeating: days[0], count: 17)
        try JSONSerialization.data(withJSONObject: ["buckets": entries]).write(to: url)
        let now = Self.start.addingTimeInterval(7 * Self.day)
        let loaded = try #require(CapacityRecorder.load(from: url, now: now))
        let advice = CapacityAdvisor.advise(history: loaded, now: now, calendar: Self.utc)
        #expect(advice.daysObserved == 7)
        #expect(advice.hoursObserved == 7)
        #expect(advice.memory.verdict == .collecting)
    }

    @Test
    func `a byte above headroom moves the recommendation to the next tier`() {
        let memory = 20 * Double(Self.gibibyte)
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: memory, currentGigabytes: 16) == 24)
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: memory + 1, currentGigabytes: 16) == 32)
        #expect(CapacityAdvisor.recommendedDisk(usedBytes: 320_000_000_000, currentGigabytes: 256) == 512)
        #expect(CapacityAdvisor.recommendedDisk(usedBytes: 320_000_000_001, currentGigabytes: 256) == 1000)
    }

    // QA: demonstrates defect
    @Test
    func `headroom above the largest tier does not fall back to the smallest upgrade`() {
        let memory = 450 * Double(Self.gibibyte)
        #expect(CapacityAdvisor.recommendedMemory(demandBytes: memory, currentGigabytes: 192) == 512)
    }

    // QA: demonstrates defect
    @Test
    func `capacity advice at the highest tiers never recommends buying the current size`() {
        let diskTotal: UInt64 = 8_000_000_000_000
        let sample = CapacitySample(
            memoryUsed: 500 * Self.gibibyte,
            memoryTotal: 512 * Self.gibibyte,
            pressure: .critical,
            diskUsed: 7_900_000_000_000,
            diskTotal: diskTotal)
        var history = CapacityHistory()
        for day in 0..<7 {
            for hour in 0..<4 {
                history.record(sample, at: Self.start.addingTimeInterval(Double(day) * Self.day + Double(hour) * 3600))
            }
        }
        let now = Self.start.addingTimeInterval(7 * Self.day)
        let advice = CapacityAdvisor.advise(history: history, now: now, calendar: Self.utc)
        #expect(advice.memory.verdict != .collecting)
        #expect(advice.disk.verdict != .collecting)
        #expect(advice.memory.recommendedGigabytes != 512)
        #expect(advice.disk.recommendedGigabytes != 8000)
    }

    private static var utc: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }

    private static func fixtureURL() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("TokenBarQA-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        return folder.appendingPathComponent("history.json")
    }

    private static func bucketJSON(at hour: Date) -> [String: Any] {
        [
            "hour": hour.timeIntervalSince1970,
            "sampleCount": 1,
            "memoryUsedSum": 4 * self.gibibyte,
            "memoryUsedPeak": 4 * self.gibibyte,
            "memoryTotal": 16 * self.gibibyte,
            "pressureElevatedSamples": 1,
            "pressureCriticalSamples": 1,
            "swapUsedPeak": 0,
            "diskUsed": 0,
            "diskTotal": 0,
        ]
    }
}
