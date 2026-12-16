import Foundation
import Testing
@testable import TokenBarDock

@MainActor
struct TemperatureRecorderTests {
    /// A fixed zone, so local midnight is the same wherever the tests run.
    static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "Europe/Berlin")!
        return calendar
    }()

    /// 2026-11-29 10:00 in Berlin.
    static let morning = calendar.date(from: DateComponents(year: 2026, month: 11, day: 29, hour: 10))!
    static let midnight = calendar.date(from: DateComponents(year: 2026, month: 11, day: 30))!

    static func file() -> URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("temperature-\(UUID().uuidString)", isDirectory: true)
            .appendingPathComponent("temperature-history.json")
    }

    static func remove(_ url: URL) {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }

    static func recorder(_ url: URL? = nil, now: Date = morning) -> TemperatureRecorder {
        let recorder = TemperatureRecorder(fileURL: url, calendar: self.calendar, now: now)
        recorder.start()
        return recorder
    }

    /// Feeds readings two seconds apart, as the widget monitor takes them. `uptime` moves with the wall clock unless
    /// given.
    @discardableResult
    static func feed(
        _ recorder: TemperatureRecorder,
        _ readings: [Double?],
        from start: Date = morning,
        uptime: TimeInterval = 1000) -> Date
    {
        for (index, celsius) in readings.enumerated() {
            recorder.record(
                celsius,
                at: start.addingTimeInterval(Double(index) * 2),
                uptime: uptime + Double(index) * 2)
        }
        return start.addingTimeInterval(Double(readings.count) * 2)
    }

    static func day(_ recorder: TemperatureRecorder, _ date: Date = morning) -> TemperatureDay? {
        recorder.history.day(containing: date, calendar: self.calendar)
    }

    static func mode(_ url: URL) -> mode_t {
        var status = stat()
        return stat(url.path, &status) == 0 ? status.st_mode & 0o7777 : 0
    }

    // MARK: Peaks and time spent hot

    @Test
    func `the day keeps its hottest reading and when it was first taken`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [60, 72, 81.26, 81.26, 70])
        let day = Self.day(recorder)
        #expect(day?.day == "2026-11-29")
        // Kept to a tenth of a degree.
        #expect(day?.peak == 81.3)
        #expect(day?.at == Self.morning.addingTimeInterval(4))
        #expect(day?.secondsAt90 == 0)
        #expect(day?.secondsAt95 == 0)
    }

    @Test
    func `time at or above each threshold counts from reading to reading`() {
        let recorder = Self.recorder()
        // The time between two readings counts at the earlier one: 92 and 96, 96 and 95, then 80.
        Self.feed(recorder, [92, 92, 96, 96, 95, 80, 80])
        let day = Self.day(recorder)
        #expect(day?.peak == 96)
        #expect(day?.secondsAt90 == 10)
        #expect(day?.secondsAt95 == 6)
    }

    @Test
    func `nothing is recorded while recording is off or for a missing reading`() {
        let recorder = TemperatureRecorder(fileURL: nil, calendar: Self.calendar, now: Self.morning)
        Self.feed(recorder, [80, 80, 80])
        #expect(recorder.history.days.isEmpty)
        #expect(!recorder.overview.isRecording)
        recorder.start()
        Self.feed(recorder, [nil, nil, nil])
        #expect(recorder.history.days.isEmpty)
    }

    // MARK: Rejecting readings

    @Test
    func `readings that are not temperatures are ignored`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [60, 60, .nan, .infinity, -1, 61])
        #expect(Self.day(recorder)?.peak == 61)
        Self.feed(recorder, [130.5, 1000, 62], from: Self.morning.addingTimeInterval(12), uptime: 1012)
        #expect(Self.day(recorder)?.peak == 62)
        // The limits themselves are accepted.
        #expect(TemperatureHistory.plausibleCelsius.contains(0))
        #expect(TemperatureHistory.plausibleCelsius.contains(130))
    }

    @Test
    func `a single wild reading is not recorded`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [62, 63, 127, 64, 63])
        let day = Self.day(recorder)
        #expect(day?.peak == 64)
        #expect(day?.secondsAt95 == 0)
    }

    @Test
    func `a wild first reading after launch or a pause is not recorded`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [128, 55, 56])
        #expect(Self.day(recorder)?.peak == 56)
        recorder.markGap()
        Self.feed(recorder, [120, 55, 54], from: Self.morning.addingTimeInterval(600), uptime: 1600)
        #expect(Self.day(recorder)?.peak == 56)
    }

    @Test
    func `a steep rise that lasts is recorded with its own time`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [55, 55, 99])
        // Held until the next reading agrees.
        #expect(Self.day(recorder)?.peak == 55)
        Self.feed(recorder, [97], from: Self.morning.addingTimeInterval(6), uptime: 1006)
        let day = Self.day(recorder)
        #expect(day?.peak == 99)
        #expect(day?.at == Self.morning.addingTimeInterval(4))
        // The two seconds from the 99 reading to the 97 one were spent hot.
        #expect(day?.secondsAt95 == 2)
    }

    @Test
    func `a rise of up to twenty degrees counts at once`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [60, 60, 80])
        #expect(Self.day(recorder)?.peak == 80)
    }

    @Test
    func `a reading held when sampling pauses is dropped`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [55, 55, 101])
        recorder.markGap()
        Self.feed(recorder, [100, 100], from: Self.morning.addingTimeInterval(600), uptime: 1600)
        let day = Self.day(recorder)
        #expect(day?.peak == 100)
        #expect(day?.at == Self.morning.addingTimeInterval(600))
    }

    @Test
    func `no time counts across a pause, even one the monotonic clock did not see`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [99, 99])
        // A sleep: the wall clock moved an hour, the monotonic clock two seconds.
        Self.feed(recorder, [99, 99], from: Self.morning.addingTimeInterval(3600), uptime: 1004)
        #expect(Self.day(recorder)?.secondsAt95 == 4)
        // A long silence without a sleep.
        Self.feed(recorder, [99, 99], from: Self.morning.addingTimeInterval(7200), uptime: 4600)
        #expect(Self.day(recorder)?.secondsAt95 == 6)
    }

    @Test
    func `a reading delivered out of order changes nothing`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [99, 99, 99])
        recorder.record(70, at: Self.morning.addingTimeInterval(3), uptime: 1003)
        Self.feed(recorder, [99], from: Self.morning.addingTimeInterval(6), uptime: 1006)
        #expect(Self.day(recorder)?.secondsAt95 == 6)
    }

    // MARK: Days and clocks

    @Test
    func `midnight starts a new day and splits the time spent hot`() {
        let recorder = Self.recorder()
        let start = Self.midnight.addingTimeInterval(-3)
        // 23:59:57, 23:59:59, 00:00:01.
        Self.feed(recorder, [99, 98, 96], from: start)
        let before = Self.day(recorder)
        let after = Self.day(recorder, Self.midnight)
        #expect(before?.peak == 99)
        #expect(after?.peak == 96)
        #expect(after?.at == Self.midnight.addingTimeInterval(1))
        #expect(before?.secondsAt95 == 3)
        #expect(after?.secondsAt95 == 1)
        #expect(recorder.overview.today(now: Self.midnight.addingTimeInterval(1), calendar: Self.calendar) == after)
    }

    @Test
    func `a new day has no peak until it has a reading`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [90, 90])
        let tomorrow = Self.morning.addingTimeInterval(86400)
        #expect(recorder.overview.today(now: tomorrow, calendar: Self.calendar) == nil)
        let recent = recorder.overview.recentDays(now: tomorrow, calendar: Self.calendar)
        #expect(recent.count == 7)
        #expect(recent[0].record == nil)
        #expect(recent[1].record?.peak == 90)
        #expect(recent[6].record == nil)
    }

    @Test
    func `a clock turned back keeps counting by the monotonic clock`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [97, 97])
        // The clock goes back an hour between two readings two seconds apart.
        Self.feed(recorder, [97, 97], from: Self.morning.addingTimeInterval(-3600), uptime: 1004)
        let day = Self.day(recorder)
        #expect(day?.secondsAt95 == 6)
        // An equal reading re-dates a peak that is now in the future.
        #expect(day?.at == Self.morning.addingTimeInterval(-3600))
    }

    @Test
    func `days older than ninety are dropped`() {
        let recorder = Self.recorder()
        Self.feed(recorder, [70, 70])
        let later = Self.morning.addingTimeInterval(91 * 86400)
        Self.feed(recorder, [60, 60], from: later, uptime: 9000)
        #expect(recorder.history.days.map(\.peak) == [60])
    }

    // MARK: Storage

    @Test
    func `the history survives a relaunch and is readable by its owner only`() {
        let url = Self.file()
        defer { Self.remove(url) }
        let recorder = Self.recorder(url)
        Self.feed(recorder, [92, 96, 96, 80])
        recorder.stop()
        #expect(Self.mode(url) == 0o600)
        #expect(Self.mode(url.deletingLastPathComponent()) == 0o700)

        let relaunched = Self.recorder(url, now: Self.morning.addingTimeInterval(60))
        #expect(relaunched.history == recorder.history)
        #expect(Self.day(relaunched)?.peak == 96)
        // A later, cooler run keeps the peak and adds to the time spent hot.
        Self.feed(relaunched, [95, 95], from: Self.morning.addingTimeInterval(600), uptime: 20)
        #expect(Self.day(relaunched)?.peak == 96)
        #expect(Self.day(relaunched)?.secondsAt95 == (Self.day(recorder)?.secondsAt95 ?? 0) + 2)
    }

    @Test
    func `wider modes left on the file are narrowed at launch`() {
        let url = Self.file()
        defer { Self.remove(url) }
        let recorder = Self.recorder(url)
        Self.feed(recorder, [70, 70])
        recorder.stop()
        chmod(url.path, 0o644)
        chmod(url.deletingLastPathComponent().path, 0o755)
        var events: [TemperatureRecorderEvent] = []
        _ = TemperatureRecorder(fileURL: url, calendar: Self.calendar, now: Self.morning) { events.append($0) }
        #expect(Self.mode(url) == 0o600)
        #expect(Self.mode(url.deletingLastPathComponent()) == 0o700)
        #expect(events == [.protected(.folder, previousMode: 0o755), .protected(.file, previousMode: 0o644)])
    }

    @Test
    func `impossible and future records are dropped on load, and an unreadable file is reported`() throws {
        let url = Self.file()
        defer { Self.remove(url) }
        let good = TemperatureDay(day: "2026-11-28", peak: 80, at: Self.morning.addingTimeInterval(-86400))
        var bad = good
        bad.day = "2026-11-27"
        bad.peak = 500
        var upsideDown = good
        upsideDown.day = "2026-11-26"
        upsideDown.secondsAt95 = 60
        var future = good
        future.day = "2027-03-01"
        #expect(TemperatureRecorder.persist(TemperatureHistory(days: [good, bad, upsideDown, future]), to: url) == nil)
        #expect(Self.recorder(url).history.days == [good])

        try Data("not json".utf8).write(to: url)
        var events: [TemperatureRecorderEvent] = []
        let recorder = TemperatureRecorder(fileURL: url, calendar: Self.calendar, now: Self.morning) {
            events.append($0)
        }
        #expect(recorder.history.days.isEmpty)
        #expect(events.contains(.storedHistoryUnreadable))
    }

    @Test
    func `changes are written at most once a minute while readings arrive`() {
        let url = Self.file()
        defer { Self.remove(url) }
        let recorder = Self.recorder(url)
        func stored() -> Double? {
            recorder.queue.sync {}
            return TemperatureRecorder.load(from: url, now: Self.morning, calendar: Self.calendar)?.days.first?.peak
        }
        // The first change is written right away.
        Self.feed(recorder, [60, 60])
        #expect(stored() == 60)
        // A hotter reading within the minute waits.
        recorder.record(70, at: Self.morning.addingTimeInterval(4), uptime: 1004)
        #expect(stored() == 60)
        // A minute after the first write, the next reading writes it, though that reading changes nothing.
        for second in stride(from: 6, through: 64, by: 2) {
            recorder.record(50, at: Self.morning.addingTimeInterval(Double(second)), uptime: 1000 + Double(second))
        }
        #expect(stored() == 70)
    }

    @Test
    func `a pause writes what is unsaved`() {
        let url = Self.file()
        defer { Self.remove(url) }
        let recorder = Self.recorder(url)
        Self.feed(recorder, [60, 60, 75])
        recorder.markGap()
        recorder.queue.sync {}
        let stored = TemperatureRecorder.load(from: url, now: Self.morning, calendar: Self.calendar)
        #expect(stored?.days.first?.peak == 75)
    }

    @Test
    func `a failed write is reported once and not retried by every further gap`() throws {
        let url = Self.file()
        let folder = url.deletingLastPathComponent()
        defer { Self.remove(url) }
        // A file where the folder should be: every write fails.
        try Data().write(to: folder)
        var events: [TemperatureRecorderEvent] = []
        let recorder = TemperatureRecorder(fileURL: url, calendar: Self.calendar, now: Self.morning) {
            events.append($0)
        }
        recorder.start()
        Self.feed(recorder, [60, 60])
        recorder.markGap()
        recorder.markGap()
        recorder.stop()
        #expect(events.count(where: \.isFailure) == 1)
        // Once writing works again, the unsaved day lands.
        try FileManager.default.removeItem(at: folder)
        recorder.stop()
        #expect(TemperatureRecorder.load(from: url, now: Self.morning, calendar: Self.calendar)?.days.first?.peak == 60)
    }

    @Test
    func `readings that change nothing write nothing`() {
        let url = Self.file()
        defer { Self.remove(url) }
        let recorder = Self.recorder(url)
        Self.feed(recorder, [60, 60])
        recorder.queue.sync {}
        try? FileManager.default.removeItem(at: url)
        Self.feed(recorder, [50, 50, 50], from: Self.morning.addingTimeInterval(120), uptime: 1120)
        recorder.markGap()
        recorder.queue.sync {}
        // Cooler readings, a minute on and at a pause, change nothing, so nothing was written again.
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test
    func `SIGTERM saves a peak not yet written`() {
        let url = Self.file()
        defer { Self.remove(url) }
        let recorder = Self.recorder(url)
        Self.feed(recorder, [60, 60, 78])
        recorder.queue.sync {}
        #expect(TemperatureRecorder.load(from: url, now: Self.morning, calendar: Self.calendar)?.days.first?.peak == 60)
        // What the shared SIGTERM handler runs.
        #expect(TerminationSaves.saveAll(url: url).isEmpty)
        #expect(TemperatureRecorder.load(from: url, now: Self.morning, calendar: Self.calendar)?.days.first?.peak == 78)
        #expect(Self.mode(url) == 0o600)
    }

    @Test
    func `clearing deletes the file and keeps recording`() {
        let url = Self.file()
        defer { Self.remove(url) }
        let recorder = Self.recorder(url)
        Self.feed(recorder, [60, 60, 78])
        #expect(recorder.clear())
        #expect(recorder.history.days.isEmpty)
        #expect(!FileManager.default.fileExists(atPath: url.path))
        // Neither a termination write nor a pause brings it back.
        TerminationSaves.saveAll(url: url)
        recorder.markGap()
        recorder.queue.sync {}
        #expect(!FileManager.default.fileExists(atPath: url.path))
        Self.feed(recorder, [66, 66], from: Self.morning.addingTimeInterval(600), uptime: 1600)
        #expect(Self.day(recorder)?.peak == 66)
    }

    @Test
    func `a clear that cannot delete keeps the whole history and says so`() throws {
        let url = Self.file()
        let folder = url.deletingLastPathComponent()
        defer {
            chmod(folder.path, 0o700)
            Self.remove(url)
        }
        var events: [TemperatureRecorderEvent] = []
        let recorder = TemperatureRecorder(fileURL: url, calendar: Self.calendar, now: Self.morning) {
            events.append($0)
        }
        recorder.start()
        Self.feed(recorder, [60, 60])
        recorder.queue.sync {}
        try #require(chmod(folder.path, 0o500) == 0)
        #expect(!recorder.clear())
        #expect(Self.day(recorder)?.peak == 60)
        #expect(events.contains(.clearFailed(errno: EACCES)))
        #expect(FileManager.default.fileExists(atPath: url.path))
    }

    @Test
    func `turning recording off keeps the stored days`() {
        let url = Self.file()
        defer { Self.remove(url) }
        let recorder = Self.recorder(url)
        Self.feed(recorder, [60, 60, 78])
        recorder.stop()
        #expect(!recorder.overview.isRecording)
        #expect(recorder.overview.history.days.first?.peak == 78)
        #expect(recorder.overview.today(now: Self.morning, calendar: Self.calendar) == nil)
        #expect(Self.recorder(url).history.days.first?.peak == 78)
    }

    @Test
    func `the default file sits in Token Bar's support folder`() {
        let url = TemperatureRecorder.defaultFileURL()
        #expect(url?.lastPathComponent == "temperature-history.json")
        #expect(url?.deletingLastPathComponent().lastPathComponent == "Best Dock Energy")
    }
}
