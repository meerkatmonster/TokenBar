import Foundation
import Testing
@testable import TokenBarDock

struct SystemStatsEdgeCaseTests {
    @Test
    func `an interface switch drops the old baseline and ignores a reset in just one direction`() {
        let previous: [NetworkCounterSource.InterfaceCounters] = [
            .init(name: "en0", received: 9000, sent: 1200),
            .init(name: "utun2", received: .max - 3, sent: 100),
            .init(name: "en3", received: 200, sent: 200),
        ]
        let next: [NetworkCounterSource.InterfaceCounters] = [
            .init(name: "en1", received: 1_000_000, sent: 2_000_000),
            .init(name: "utun2", received: 2, sent: 130),
            .init(name: "en3", received: 225, sent: 210),
        ]
        let moved = NetworkCounterSource.transferred(from: previous, to: next)
        #expect(moved.received == 25)
        #expect(moved.sent == 30)
        let later: [NetworkCounterSource.InterfaceCounters] = [
            .init(name: "en1", received: 1_000_040, sent: 2_000_010),
            .init(name: "utun2", received: 7, sent: 140),
        ]
        let movedAfterSwitch = NetworkCounterSource.transferred(from: next, to: later)
        #expect(movedAfterSwitch.received == 40)
        #expect(movedAfterSwitch.sent == 10)
    }

    @Test(arguments: [0.0, -0.25, Double.nan])
    func `a nonpositive or undefined network sample interval yields no rate`(interval: TimeInterval) {
        #expect(NetworkCounterSource.rate(bytes: 1024, interval: interval) == nil)
    }

    @Test
    func `the sample following a wrapped CPU interval computes normally`() throws {
        let before = SystemStatsReader.CPUTicks(user: UInt64(UInt32.max), system: 100, idle: 900, nice: 0)
        let wrapped = SystemStatsReader.CPUTicks(user: 0, system: 101, idle: 902, nice: 0)
        let after = SystemStatsReader.CPUTicks(user: 13, system: 107, idle: 982, nice: 1)
        #expect(SystemStatsReader.usage(from: before, to: wrapped) == nil)
        let normal = try #require(SystemStatsReader.usage(from: wrapped, to: after))
        #expect(abs(normal.total - 20) < 1e-9)
        #expect(abs(normal.user - 14) < 1e-9)
        #expect(abs(normal.system - 6) < 1e-9)
    }

    @Test
    func `unit transitions do not show four digit lower units and preserve Celsius rounding`() {
        let kibibyte = 1024.0
        let mebibyte = kibibyte * 1024
        let gibibyte = mebibyte * 1024
        #expect(SystemStatsFormatting.rate(0) == "0 KB/s")
        #expect(SystemStatsFormatting.rate(999.49 * kibibyte) == "999 KB/s")
        #expect(SystemStatsFormatting.rate(999.5 * kibibyte) == "1.0 MB/s")
        #expect(SystemStatsFormatting.rate(mebibyte) == "1.0 MB/s")
        #expect(SystemStatsFormatting.rate(999.49 * mebibyte) == "999 MB/s")
        #expect(SystemStatsFormatting.rate(999.5 * mebibyte) == "1.0 GB/s")
        #expect(SystemStatsFormatting.rate(gibibyte) == "1.0 GB/s")
        #expect(SystemStatsFormatting.gigabytes(UInt64(gibibyte)) == "1.0 GB")
        #expect(SystemStatsFormatting.temperature(-0.5, unit: .celsius) == "-1°C")
        #expect(SystemStatsFormatting.temperature(99.49, unit: .celsius) == "99°C")
        #expect(SystemStatsFormatting.temperature(99.5, unit: .celsius) == "100°C")
    }

    // QA: demonstrates defect
    @Test
    func `process parsing discards nonfinite and negative CPU readings`() {
        let sample = ["110 nan 1024 Invalid", "120 inf 1024 Invalid", "130 -1 1024 Invalid", "140 9,5 1024 Valid"]
        let processes = SystemProcessSampler.parse(sample.joined(separator: "\n"))
        #expect(processes.map(\.pid) == [140])
        #expect(processes.last?.cpuPercent == 9.5)
    }
}

struct DockCalendarEdgeCaseTests {
    @Test
    func `a multi day all day event stays current until its exclusive end`() throws {
        let zone = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let calendar = Self.calendar(in: zone)
        let event = try Self.event(start: "2026-06-09T07:00:00Z", end: "2026-06-12T07:00:00Z", allDay: true)
        let now = event.end.addingTimeInterval(-60)
        let snapshot = DockCalendarSnapshot(access: .granted, events: [event])
        #expect(snapshot.nextEvent(now: now) == event)
        #expect(snapshot.nextEvent(now: event.end) == nil)
        #expect(DockCalendarFormatting.caption(for: event, now: now, calendar: calendar) == "TODAY")
        #expect(DockCalendarFormatting.timeRange(for: event, locale: Self.locale, timeZone: zone) == "All day")
    }

    @Test
    func `calendar captions and displayed times follow the selected time zone across midnight`() throws {
        let utc = try #require(TimeZone(secondsFromGMT: 0))
        let west = try #require(TimeZone(identifier: "America/Los_Angeles"))
        let event = try Self.event(start: "2026-06-10T00:15:00Z", end: "2026-06-10T00:45:00Z")
        let now = event.start.addingTimeInterval(-1800)
        #expect(DockCalendarFormatting.caption(for: event, now: now, calendar: Self.calendar(in: utc)) == "TOMORROW")
        #expect(DockCalendarFormatting.caption(for: event, now: now, calendar: Self.calendar(in: west)) == "UP NEXT")
        #expect(DockCalendarFormatting.timeRange(for: event, locale: Self.locale, timeZone: utc).contains("12:15"))
        #expect(DockCalendarFormatting.timeRange(for: event, locale: Self.locale, timeZone: west).contains("5:15"))
        let nextDay = try Self.event(start: "2026-06-10T07:00:00Z", end: "2026-06-11T07:00:00Z", allDay: true)
        #expect(DockCalendarFormatting.caption(for: nextDay, now: now, calendar: Self.calendar(in: west)) == "TOMORROW")
    }

    @Test
    func `an overnight event remains ongoing after midnight ahead of the next event`() throws {
        let zone = try #require(TimeZone(secondsFromGMT: 0))
        let event = try Self.event(start: "2026-06-09T23:30:00Z", end: "2026-06-10T01:30:00Z")
        let next = try Self.event(start: "2026-06-10T09:00:00Z", end: "2026-06-10T10:00:00Z")
        let now = event.end.addingTimeInterval(-3600)
        let snapshot = DockCalendarSnapshot(access: .granted, events: [event, next])
        #expect(snapshot.nextEvent(now: now) == event)
        #expect(snapshot.remainingTodayCount(now: now, calendar: Self.calendar(in: zone)) == 1)
        #expect(DockCalendarFormatting.caption(for: event, now: now, calendar: Self.calendar(in: zone)) == "NOW")
        let range = DockCalendarFormatting.timeRange(for: event, locale: Self.locale, timeZone: zone)
        #expect(range.contains("11:30"))
        #expect(range.range(of: #"(?<!\d)1:30"#, options: .regularExpression) != nil)
    }

    // QA: demonstrates defect
    @Test
    func `a timed event spanning the repeated local hour has a distinguishable start and end`() throws {
        let zone = try #require(TimeZone(identifier: "America/New_York"))
        let event = try Self.event(start: "2026-11-01T05:30:00Z", end: "2026-11-01T06:30:00Z")
        #expect(event.end.timeIntervalSince(event.start) == 3600)
        let formatted = DockCalendarFormatting.timeRange(for: event, locale: Self.locale, timeZone: zone)
        let instant = DockCalendarEvent(title: event.title, start: event.start, end: event.start)
        #expect(formatted != DockCalendarFormatting.timeRange(for: instant, locale: Self.locale, timeZone: zone))
    }

    private static let locale = Locale(identifier: "en_US")

    private static func event(start: String, end: String, allDay: Bool = false) throws -> DockCalendarEvent {
        let formatter = ISO8601DateFormatter()
        return try DockCalendarEvent(
            title: "Fixture",
            start: #require(formatter.date(from: start)),
            end: #require(formatter.date(from: end)),
            isAllDay: allDay)
    }

    private static func calendar(in zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }
}
