import Foundation
import Testing
@testable import TokenBarDock

struct DockWorldClockTests {
    private static func zone(_ identifier: String) -> TimeZone {
        TimeZone(identifier: identifier)!
    }

    /// A fixed instant given in UTC.
    private static func utc(_ year: Int, _ month: Int, _ day: Int, _ hour: Int, _ minute: Int = 0) -> Date {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        return calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute))!
    }

    @Test
    func `the label is the city part of the zone identifier`() {
        #expect(DockWorldClock.placeLabel(for: "Asia/Tokyo") == "Tokyo")
        #expect(DockWorldClock.placeLabel(for: "America/Los_Angeles") == "Los Angeles")
        #expect(DockWorldClock.placeLabel(for: "America/Argentina/Buenos_Aires") == "Buenos Aires")
        #expect(DockWorldClock.placeLabel(for: "UTC") == "UTC")
    }

    @Test
    func `Etc zones show their real offset, not the inverted POSIX sign`() {
        // Etc/GMT+5 is five hours behind UTC.
        let label = DockWorldClock.placeLabel(for: "Etc/GMT+5")
        #expect(label.contains("5"))
        #expect(!label.contains("+"))
    }

    @Test
    func `unknown zones fall back to UTC`() {
        #expect(!DockWorldClock.isValid("Mars/Olympus_Mons"))
        #expect(DockWorldClock.isValid("Asia/Tokyo"))
        #expect(DockWorldClock.timeZone(for: "Mars/Olympus_Mons").secondsFromGMT() == 0)
        #expect(DockWorldClock.timeZone(for: "Asia/Tokyo").identifier == "Asia/Tokyo")
    }

    @Test
    func `a zone across the date line is a day ahead or behind`() {
        // 20:00 UTC on 27 Nov: 12:00 on the 27th in Los Angeles, 05:00 on the 28th in Tokyo.
        let evening = Self.utc(2026, 11, 27, 20)
        let losAngeles = Self.zone("America/Los_Angeles")
        let tokyo = Self.zone("Asia/Tokyo")
        #expect(DockWorldClock.dayOffset(of: tokyo, relativeTo: losAngeles, at: evening) == 1)
        #expect(DockWorldClock.dayOffset(of: losAngeles, relativeTo: tokyo, at: evening) == -1)
        #expect(DockWorldClock.dayOffset(of: losAngeles, relativeTo: losAngeles, at: evening) == 0)

        // 02:00 UTC on 28 Nov: still the 27th in Los Angeles, 11:00 on the 28th in Tokyo.
        let night = Self.utc(2026, 11, 28, 2)
        #expect(DockWorldClock.dayOffset(of: tokyo, relativeTo: losAngeles, at: night) == 1)
        // Already the 28th in UTC while Los Angeles is at 18:00 on the 27th.
        #expect(DockWorldClock.dayOffset(of: Self.zone("UTC"), relativeTo: losAngeles, at: night) == 1)
    }

    @Test
    func `the date line can put two zones two days apart`() {
        // 23:30 on 31 Dec at UTC−12 is 01:30 on 2 Jan at UTC+14, across a month and year boundary.
        let instant = Self.utc(2027, 1, 1, 11, 30)
        let baker = Self.zone("Etc/GMT+12")
        let kiritimati = Self.zone("Pacific/Kiritimati")
        #expect(DockWorldClock.dayOffset(of: kiritimati, relativeTo: baker, at: instant) == 2)
        #expect(DockWorldClock.dayOffset(of: baker, relativeTo: kiritimati, at: instant) == -2)
    }

    @Test
    func `zones on the same date get no marker`() {
        // 15:00 UTC: 10:00 in New York, 16:00 in London, both on the 27th.
        let afternoon = Self.utc(2026, 11, 27, 15)
        #expect(DockWorldClock.dayOffset(
            of: Self.zone("Europe/London"),
            relativeTo: Self.zone("America/New_York"),
            at: afternoon) == 0)
        #expect(DockWorldClock.dayMarker(forOffset: 0) == nil)
        #expect(DockWorldClock.dayDescription(forOffset: 0) == nil)
    }

    @Test
    func `markers read as plus or minus days`() {
        #expect(DockWorldClock.dayMarker(forOffset: 1) == "+1")
        #expect(DockWorldClock.dayMarker(forOffset: 2) == "+2")
        #expect(DockWorldClock.dayMarker(forOffset: -1) == "\u{2212}1")
        #expect(DockWorldClock.dayDescription(forOffset: 1) == "tomorrow")
        #expect(DockWorldClock.dayDescription(forOffset: -1) == "yesterday")
    }

    @Test
    func `the widget has its own entry and sits last in the default order`() {
        let kind = DockWidgetKind.worldClock
        #expect(kind.title == "World Clock")
        #expect(!kind.summary.isEmpty)
        #expect(kind.symbolName == "globe")
        #expect(DockWidgetKind.defaultOrder.last == kind)
        #expect(Set(DockWidgetKind.defaultOrder) == Set(DockWidgetKind.allCases))
        #expect(DockWidgetLayout.length(of: kind, metrics: DockPanelMetrics(tileSize: 52)) == 76)
    }
}

struct DockWorldClockPreferencesTests {
    private static func makeDefaults() throws -> (UserDefaults, String) {
        let suiteName = "DockWorldClockPreferencesTests.\(UUID().uuidString)"
        return try (#require(UserDefaults(suiteName: suiteName)), suiteName)
    }

    @Test
    func `a new install has the world clock off and set to UTC`() throws {
        let fresh = DockPanelPreferences()
        #expect(fresh.hiddenWidgets.contains(.worldClock))
        #expect(!fresh.enabledWidgets.contains(.worldClock))
        #expect(fresh.worldClockTimeZoneIdentifier == "UTC")

        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        let loaded = DockPanelPreferences.load(from: defaults)
        #expect(!loaded.enabledWidgets.contains(.worldClock))
        #expect(loaded.worldClockTimeZoneIdentifier == "UTC")
    }

    @Test
    func `an upgrade keeps the user's widgets and leaves the world clock off`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        // Saved by a version without the world clock, with nothing hidden.
        let older = ["clock", "cpu", "memory", "temperature", "network", "battery", "calendar", "gpu", "disk", "volume"]
        defaults.set(older, forKey: "tokenBarDockWidgetOrder")
        defaults.set([String](), forKey: "tokenBarDockHiddenWidgets")
        let loaded = DockPanelPreferences.load(from: defaults)

        #expect(loaded.widgetOrder.map(\.rawValue).prefix(older.count) == ArraySlice(older))
        #expect(loaded.widgetOrder.last == .worldClock)
        #expect(loaded.hiddenWidgets == [.worldClock])
        #expect(loaded.enabledWidgets.map(\.rawValue) == older)
    }

    @Test
    func `once turned on the world clock stays on`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var preferences = DockPanelPreferences.load(from: defaults)
        preferences.hiddenWidgets.remove(.worldClock)
        preferences.worldClockTimeZoneIdentifier = "Asia/Tokyo"
        preferences.save(to: defaults)

        let loaded = DockPanelPreferences.load(from: defaults)
        #expect(loaded == preferences)
        #expect(loaded.enabledWidgets.contains(.worldClock))
        #expect(loaded.worldClockTimeZoneIdentifier == "Asia/Tokyo")
        #expect(loaded.widgetConfiguration.worldClockTimeZoneIdentifier == "Asia/Tokyo")
    }

    @Test
    func `an unknown stored zone falls back to UTC`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("Mars/Olympus_Mons", forKey: "tokenBarDockWorldClockTimeZone")
        #expect(DockPanelPreferences.load(from: defaults).worldClockTimeZoneIdentifier == "UTC")
    }
}
