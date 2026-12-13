import AppKit
import Foundation
import Testing
@testable import TokenBarDock

struct DockWidgetLayoutTests {
    private static let metrics = DockPanelMetrics(tileSize: 52)

    @Test
    func `a strip is as long as its widgets plus spacing and end padding`() {
        // Two gauges (46 each), one 10pt gap, and 12pt of padding at each end.
        #expect(DockWidgetLayout.length(for: [.cpu, .memory], metrics: Self.metrics) == CGFloat(46 + 10 + 46 + 24))
        #expect(DockWidgetLayout.length(for: [], metrics: Self.metrics) == 0)
    }

    @Test
    func `everything shows when there is room`() {
        let kinds = DockWidgetKind.defaultOrder
        let needed = DockWidgetLayout.length(for: kinds, metrics: Self.metrics)
        #expect(DockWidgetLayout.visible(kinds, availableLength: needed, metrics: Self.metrics) == kinds)
    }

    @Test
    func `a crowded Dock drops the lowest priority widgets first`() {
        let kinds: [DockWidgetKind] = [.cpu, .memory, .network, .clock, .battery]
        // Room for the first three: 46 + 46 + 84, two gaps, and padding.
        let room = DockWidgetLayout.length(for: [.cpu, .memory, .network], metrics: Self.metrics)
        #expect(DockWidgetLayout.visible(kinds, availableLength: room, metrics: Self.metrics)
            == [.cpu, .memory, .network])
        #expect(DockWidgetLayout.visible(kinds, availableLength: room - 1, metrics: Self.metrics)
            == [.cpu, .memory])
    }

    @Test
    func `a lower priority widget never jumps the queue because it is smaller`() {
        // The gauge would fit in the leftover room, but the clock ranks above it: order is strict.
        let kinds: [DockWidgetKind] = [.network, .clock, .cpu]
        let room = DockWidgetLayout.length(for: [.network], metrics: Self.metrics) + 50
        #expect(DockWidgetLayout.visible(kinds, availableLength: room, metrics: Self.metrics) == [.network])
    }

    @Test
    func `no room at all shows nothing`() {
        #expect(DockWidgetLayout.visible([.cpu, .memory], availableLength: 40, metrics: Self.metrics).isEmpty)
    }

    @Test
    func `widgets scale with the Dock`() {
        let small = DockPanelMetrics(tileSize: 26)
        #expect(DockWidgetLayout.length(of: .cpu, metrics: small) == 23)
        #expect(DockWidgetLayout.length(of: .cpu, metrics: Self.metrics) == 46)
    }

    @Test
    func `a side Dock's calendar is only its date block long`() {
        #expect(DockWidgetLayout.length(of: .calendar, metrics: Self.metrics) == 132)
        for edge in [DockEdge.left, .right] {
            #expect(DockWidgetLayout.length(of: .calendar, metrics: Self.metrics, edge: edge) == 64)
            // Only the calendar changes.
            #expect(DockWidgetLayout.length(of: .clock, metrics: Self.metrics, edge: edge) == 68)
            let kinds: [DockWidgetKind] = [.cpu, .calendar]
            let room = DockWidgetLayout.length(for: kinds, metrics: Self.metrics, edge: edge)
            #expect(room == CGFloat(46 + 10 + 64 + 24))
            #expect(DockWidgetLayout.visible(kinds, availableLength: room, metrics: Self.metrics, edge: edge) == kinds)
            #expect(DockWidgetLayout.visible(kinds, availableLength: room, metrics: Self.metrics) == [.cpu])
        }
    }

    @Test
    func `the battery widget needs a battery`() {
        let desktop = SystemStatsSnapshot()
        let laptop = SystemStatsSnapshot(battery: SystemBatteryStatus(percent: 80, isCharging: false, isPluggedIn: false))
        #expect(!DockWidgetKind.battery.isAvailable(in: desktop))
        #expect(DockWidgetKind.battery.isAvailable(in: laptop))
        #expect(DockWidgetKind.cpu.isAvailable(in: desktop))
    }

    @Test
    func `the room beside the Dock is measured from its end to the screen margin`() {
        let geometry = DockGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1710, height: 1107),
            visibleFrame: CGRect(x: 0, y: 78, width: 1710, height: 995),
            preferences: DockPreferences(tileSize: 52, edge: .bottom),
            dockBarFrame: CGRect(x: 321, y: 5, width: 1068, height: 72))
        // 321pt to the Dock, minus an 8pt gap and an 8pt screen margin.
        #expect(DockPanelPlacementResolver.availableLength(placement: .dockLeading, geometry: geometry) == 305)
        #expect(DockPanelPlacementResolver.availableLength(placement: .dockTrailing, geometry: geometry) == 305)
        #expect(DockPanelPlacementResolver.availableLength(placement: .free(fraction: 0.5), geometry: geometry) == nil)

        var unknown = geometry
        unknown.dockBarFrame = nil
        #expect(DockPanelPlacementResolver.availableLength(placement: .dockLeading, geometry: unknown) == nil)
    }

    @Test
    func `a strip of any length hugs the Dock's end`() {
        let geometry = DockGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1710, height: 1107),
            visibleFrame: CGRect(x: 0, y: 78, width: 1710, height: 995),
            preferences: DockPreferences(tileSize: 52, edge: .bottom),
            dockBarFrame: CGRect(x: 321, y: 5, width: 1068, height: 72))
        let frame = DockPanelPlacementResolver.frame(
            length: 250,
            placement: .dockLeading,
            allowsAlternateEnd: false,
            geometry: geometry)
        #expect(frame == CGRect(x: 321 - 8 - 250, y: 5, width: 250, height: 72))
    }
}

struct DockWidgetPreferencesTests {
    @Test
    func `a stored order keeps its ranking and gains widgets added later`() {
        let completed = DockPanelPreferences.completeOrder([.clock, .cpu, .clock])
        #expect(completed.prefix(2) == [.clock, .cpu])
        #expect(Set(completed) == Set(DockWidgetKind.allCases))
        #expect(completed.count == DockWidgetKind.allCases.count)
    }

    @Test
    func `a widget added in a later version joins at the lowest priority`() {
        // An order saved before the calendar widget existed.
        let saved: [DockWidgetKind] = [.clock, .cpu, .memory, .temperature, .network, .battery, .gpu, .disk, .volume]
        let completed = DockPanelPreferences.completeOrder(saved)
        #expect(Array(completed.prefix(saved.count)) == saved)
        // Missing widgets follow in their default order: the calendar, then the newer world clock.
        #expect(Array(completed.dropFirst(saved.count)) == [.calendar, .worldClock])
    }

    @Test
    func `enabled widgets keep priority order and skip hidden ones`() {
        let preferences = DockPanelPreferences(
            widgetOrder: [.clock, .cpu, .memory],
            hiddenWidgets: [.cpu, .gpu])
        #expect(preferences.enabledWidgets.prefix(2) == [.clock, .memory])
        #expect(!preferences.enabledWidgets.contains(.gpu))
        #expect(preferences.widgetConfiguration.widgetKinds == preferences.enabledWidgets)
        #expect(!preferences.widgetConfiguration.allowsAlternateEnd)
    }

    @Test
    func `widget choices survive a save and load`() throws {
        let suiteName = "DockWidgetPreferencesTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        var saved = DockPanelPreferences()
        saved.widgetOrder = DockPanelPreferences.completeOrder([.battery, .clock])
        saved.hiddenWidgets = [.volume, .disk]
        saved.save(to: defaults)
        let loaded = DockPanelPreferences.load(from: defaults)
        #expect(loaded == saved)
        #expect(loaded.widgetOrder.first == .battery)
    }

    @Test
    func `unknown stored widget names are ignored`() throws {
        let suiteName = "DockWidgetPreferencesTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(["hologram", "clock"], forKey: "tokenBarDockWidgetOrder")
        defaults.set(["hologram", "gpu"], forKey: "tokenBarDockHiddenWidgets")
        let loaded = DockPanelPreferences.load(from: defaults)
        #expect(loaded.widgetOrder.first == .clock)
        // The stored order never mentions the world clock, so it stays off as well.
        #expect(loaded.hiddenWidgets == [.gpu, .worldClock])
    }
}

struct SystemStatsSourceTests {
    private typealias Interface = NetworkCounterSource.InterfaceCounters

    @Test
    func `VPN traffic is not counted twice`() {
        // Upload appears on both the tunnel and, encrypted, on Wi-Fi; download only on the tunnel here.
        let previous = [
            Interface(name: "en0", received: 0, sent: 10_000),
            Interface(name: "utun1", received: 20_000, sent: 1_000),
            Interface(name: "lo0", received: 0, sent: 0),
            Interface(name: "awdl0", received: 0, sent: 0),
        ]
        let current = [
            Interface(name: "en0", received: 0, sent: 13_900),
            Interface(name: "utun1", received: 23_100, sent: 1_280),
            Interface(name: "lo0", received: 9_999_999, sent: 9_999_999),
            Interface(name: "awdl0", received: 500_000, sent: 500_000),
        ]
        #expect(NetworkCounterSource.transferred(from: previous, to: current)
            == NetworkCounterSource.Counters(received: 3_100, sent: 3_900))
    }

    @Test
    func `without a tunnel the physical interfaces are the total`() {
        let previous = [Interface(name: "en0", received: 100, sent: 100), Interface(name: "en5", received: 0, sent: 0)]
        let current = [Interface(name: "en0", received: 800, sent: 400), Interface(name: "en5", received: 50, sent: 20)]
        #expect(NetworkCounterSource.transferred(from: previous, to: current)
            == NetworkCounterSource.Counters(received: 750, sent: 320))
    }

    @Test
    func `this interval's traffic wins over a larger lifetime total`() {
        // Wi-Fi has years of history but moved nothing; the tunnel carried this interval's download.
        let previous = [
            Interface(name: "en0", received: 900_000_000, sent: 900_000_000),
            Interface(name: "utun3", received: 10_000, sent: 10_000),
        ]
        let current = [
            Interface(name: "en0", received: 900_000_000, sent: 900_000_000),
            Interface(name: "utun3", received: 60_000, sent: 12_000),
        ]
        #expect(NetworkCounterSource.transferred(from: previous, to: current)
            == NetworkCounterSource.Counters(received: 50_000, sent: 2_000))
    }

    @Test
    func `a switch between interface groups makes no spike`() {
        // The tunnel led on lifetime bytes; traffic then moves to Wi-Fi alone as the VPN disconnects.
        let previous = [
            Interface(name: "en0", received: 4_000_000, sent: 1_000_000),
            Interface(name: "utun2", received: 5_000_000, sent: 2_000_000),
        ]
        let current = [
            Interface(name: "en0", received: 4_030_000, sent: 1_010_000),
        ]
        #expect(NetworkCounterSource.transferred(from: previous, to: current)
            == NetworkCounterSource.Counters(received: 30_000, sent: 10_000))
    }

    @Test
    func `a counter that goes backwards or a new interface reads as zero`() {
        let previous = [Interface(name: "en0", received: 5_000, sent: 5_000)]
        let current = [
            Interface(name: "en0", received: 1_000, sent: 6_000),
            Interface(name: "utun7", received: 70_000_000, sent: 70_000_000),
        ]
        #expect(NetworkCounterSource.transferred(from: previous, to: current)
            == NetworkCounterSource.Counters(received: 0, sent: 1_000))
    }

    @Test
    func `rates are bytes per second`() {
        #expect(NetworkCounterSource.rate(bytes: 4000, interval: 2) == 2000)
        #expect(NetworkCounterSource.rate(bytes: 0, interval: 2) == 0)
        #expect(NetworkCounterSource.rate(bytes: 10, interval: 0) == nil)
    }

    @Test
    func `transfer rates read as short numbers`() {
        #expect(SystemStatsFormatting.rate(0) == "0 KB/s")
        #expect(SystemStatsFormatting.rate(19 * 1024) == "19 KB/s")
        #expect(SystemStatsFormatting.rate(1.25 * 1024 * 1024) == "1.2 MB/s")
        #expect(SystemStatsFormatting.rate(48 * 1024 * 1024) == "48 MB/s")
        #expect(SystemStatsFormatting.rate(999.9 * 1024) == "1.0 MB/s")
        #expect(SystemStatsFormatting.rate(-5) == "0 KB/s")
        #expect(SystemStatsFormatting.rate(.nan) == "0 KB/s")
    }

    @Test
    func `battery status says what is happening`() {
        func status(_ percent: Double, charging: Bool, plugged: Bool, minutes: Int? = nil,
                    style: SystemStatsFormatting.DurationStyle = .words) -> String
        {
            SystemStatsFormatting.batteryStatus(SystemBatteryStatus(
                percent: percent, isCharging: charging, isPluggedIn: plugged, minutesRemaining: minutes), style: style)
        }
        #expect(status(14, charging: false, plugged: false, minutes: 38) == "38 min left")
        #expect(status(14, charging: false, plugged: false, minutes: 312) == "5 hr 12 min left")
        #expect(status(14, charging: false, plugged: false, minutes: 312, style: .compact) == "5h 12m left")
        #expect(status(14, charging: false, plugged: false) == "On battery")
        #expect(status(60, charging: true, plugged: true, minutes: 95) == "1 hr 35 min to full")
        #expect(status(60, charging: true, plugged: true, minutes: 95, style: .compact) == "1h 35m to full")
        #expect(status(60, charging: true, plugged: true) == "Charging")
        #expect(status(100, charging: false, plugged: true) == "Charged")
        #expect(status(80, charging: false, plugged: true) == "Plugged in")
    }

    @Test
    func `durations are compact on the strip and in words elsewhere, never like a clock`() {
        let cases: [(Int, String, String)] = [
            (0, "0m", "0 min"), (52, "52m", "52 min"), (60, "1h", "1 hr"), (134, "2h 14m", "2 hr 14 min"),
            (3 * 1440 + 240, "3d 4h", "3 days 4 hr"), (1440, "1d", "1 day"),
        ]
        for (minutes, compact, words) in cases {
            #expect(SystemStatsFormatting.duration(minutes: minutes, style: .compact) == compact)
            #expect(SystemStatsFormatting.duration(minutes: minutes, style: .words) == words)
        }
    }

    @Test
    func `a low battery only warns while it is draining`() {
        #expect(SystemBatteryStatus(percent: 14, isCharging: false, isPluggedIn: false).level == .low)
        #expect(SystemBatteryStatus(percent: 8, isCharging: false, isPluggedIn: false).level == .critical)
        #expect(SystemBatteryStatus(percent: 8, isCharging: true, isPluggedIn: true).level == .normal)
        #expect(SystemBatteryStatus(percent: 180, isCharging: false, isPluggedIn: true).percent == 100)
    }

    @Test
    func `disk usage is the share of the startup disk in use`() {
        let snapshot = SystemStatsSnapshot(diskTotalBytes: 500, diskAvailableBytes: 200)
        #expect(snapshot.diskUsage == 60)
        #expect(snapshot.diskLevel == .normal)
        #expect(SystemStatsSnapshot(diskTotalBytes: 500, diskAvailableBytes: 30).diskLevel == .critical)
        #expect(SystemStatsSnapshot(diskTotalBytes: 500, diskAvailableBytes: 900).diskUsage == 0)
        #expect(SystemStatsSnapshot().diskUsage == nil)
    }

    @Test
    func `uptime reads in words`() {
        #expect(SystemStatsFormatting.uptime(67204) == "18 hr 40 min")
        #expect(SystemStatsFormatting.uptime(3 * 86400 + 4 * 3600) == "3 days 4 hr")
        #expect(SystemStatsFormatting.uptime(300) == "5 min")
    }

    @Test
    func `history keeps only the most recent readings`() {
        var history = SystemStatsHistory()
        for index in 0..<(SystemStatsHistory.capacity + 10) {
            history.append(SystemStatsSnapshot(cpuUsage: Double(index), networkDownRate: 1, networkUpRate: 2))
        }
        #expect(history.cpu.count == SystemStatsHistory.capacity)
        #expect(history.cpu.last == Double(SystemStatsHistory.capacity + 9))
        #expect(history.cpu.first == 10)
        // Readings that are not available yet leave no gap.
        history.append(SystemStatsSnapshot())
        #expect(history.networkDown.count == SystemStatsHistory.capacity)
    }

    @MainActor
    @Test
    func `localized times split into digits and a day period`() {
        #expect(DockWidgetsContentView.timeParts("7:14 PM") == ("7:14", "PM"))
        #expect(DockWidgetsContentView.timeParts("7:14\u{202F}PM") == ("7:14", "PM"))
        #expect(DockWidgetsContentView.timeParts("19:14") == ("19:14", ""))
        #expect(DockWidgetsContentView.timeParts("午後 7:14") == ("7:14", "午後"))
    }

    @Test
    func `the live sources return believable readings on this machine`() {
        if let gpu = GPUUsageSource.read() {
            #expect((0...100).contains(gpu))
        }
        #expect(NetworkCounterSource.interfaces()?.isEmpty == false)
        if let disk = DiskSource.read() {
            #expect(disk.total > 0)
            #expect(disk.available <= disk.total)
        }
        if let volume = OutputVolumeSource.read() {
            #expect((0...1).contains(volume.volume))
        }
    }
}

struct DockCalendarTests {
    private static let calendar: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/New_York")!
        return calendar
    }()

    /// 10:00 on a fixed day in the test time zone.
    private static let now: Date = calendar.date(from: DateComponents(year: 2026, month: 11, day: 27, hour: 10))!

    private static func event(_ title: String, startingIn minutes: Double, lasting: Double = 30, allDay: Bool = false)
        -> DockCalendarEvent
    {
        DockCalendarEvent(
            title: title,
            start: self.now.addingTimeInterval(minutes * 60),
            end: self.now.addingTimeInterval((minutes + lasting) * 60),
            isAllDay: allDay)
    }

    @Test
    func `the featured event is the one in progress, else the next to start`() {
        let standup = Self.event("Standup", startingIn: -10)
        let review = Self.event("Review", startingIn: 45)
        #expect(DockCalendarSnapshot(access: .granted, events: [standup, review]).nextEvent(now: Self.now) == standup)
        #expect(DockCalendarSnapshot(access: .granted, events: [review]).nextEvent(now: Self.now) == review)
        #expect(DockCalendarSnapshot(access: .granted).nextEvent(now: Self.now) == nil)
    }

    @Test
    func `finished events are skipped and timed events beat all day ones`() {
        let finished = Self.event("Breakfast", startingIn: -120)
        let holiday = Self.event("Holiday", startingIn: -600, lasting: 1440, allDay: true)
        let review = Self.event("Review", startingIn: 45)
        let snapshot = DockCalendarSnapshot(access: .granted, events: [holiday, finished, review])
        #expect(snapshot.nextEvent(now: Self.now) == review)
        #expect(DockCalendarSnapshot(access: .granted, events: [holiday, finished]).nextEvent(now: Self.now) == holiday)
    }

    @Test
    func `captions say when the event happens`() {
        func caption(_ event: DockCalendarEvent) -> String {
            DockCalendarFormatting.caption(for: event, now: Self.now, calendar: Self.calendar)
        }
        #expect(caption(Self.event("Standup", startingIn: -10)) == "NOW")
        #expect(caption(Self.event("Review", startingIn: 45)) == "UP NEXT")
        #expect(caption(Self.event("Planning", startingIn: 24 * 60)) == "TOMORROW")
        #expect(caption(Self.event("Holiday", startingIn: -600, lasting: 1440, allDay: true)) == "TODAY")
    }

    @Test
    func `time ranges are short and all day events say so`() {
        let locale = Locale(identifier: "en_US")
        let zone = Self.calendar.timeZone
        let review = Self.event("Review", startingIn: 60, lasting: 45)
        let range = DockCalendarFormatting.timeRange(for: review, locale: locale, timeZone: zone)
        // Current systems use thin and narrow no-break spaces around the dash and before AM/PM.
        let plain = range.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{2009}", with: " ")
        #expect(plain == "11:00 – 11:45 AM")
        let holiday = Self.event("Holiday", startingIn: 0, allDay: true)
        #expect(DockCalendarFormatting.timeRange(for: holiday, locale: locale, timeZone: zone) == "All day")
    }

    private static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{2009}", with: " ")
    }

    @Test
    func `an event in progress says only when it ends`() {
        let locale = Locale(identifier: "en_US")
        let zone = Self.calendar.timeZone
        func range(_ event: DockCalendarEvent) -> String {
            Self.plain(DockCalendarFormatting.timeRange(for: event, now: Self.now, locale: locale, timeZone: zone))
        }
        // Began at 9:50, ends at 10:20 today.
        #expect(range(Self.event("Standup", startingIn: -10)) == "Until 10:20 AM")
        // Began yesterday at 6 PM and ends tonight: the start's time without its day read as this evening.
        #expect(range(Self.event("Offsite", startingIn: -16 * 60, lasting: 26 * 60)) == "Until 8:00 PM")
        // Ends tomorrow: the day is named.
        #expect(range(Self.event("Offsite", startingIn: -60, lasting: 26 * 60)) == "Until Sat 11:00 AM")
    }

    @Test
    func `a range that spans days names both days when it does not start today`() {
        let locale = Locale(identifier: "en_US")
        let zone = Self.calendar.timeZone
        func range(_ event: DockCalendarEvent) -> String {
            Self.plain(DockCalendarFormatting.timeRange(for: event, now: Self.now, locale: locale, timeZone: zone))
        }
        // Tonight into tomorrow: the start is today, so only the end day is named.
        #expect(range(Self.event("Launch", startingIn: 13 * 60 + 30, lasting: 120)) == "11:30 PM – Sat 1:30 AM")
        // Tomorrow night into the day after: both days.
        #expect(range(Self.event("Launch", startingIn: 37 * 60 + 30, lasting: 120)) == "Sat 11:30 PM – Sun 1:30 AM")
        // Within tomorrow: the caption says TOMORROW, so the range stays short.
        #expect(range(Self.event("Planning", startingIn: 24 * 60, lasting: 60)) == "10:00 – 11:00 AM")
    }

    @MainActor
    @Test
    func `the menu's calendar rows use the widget's words`() {
        let offsite = Self.event("Offsite", startingIn: -16 * 60, lasting: 26 * 60)
        let menu = SystemStatsMenu.make(
            snapshot: SystemStatsSnapshot(),
            processes: [],
            unit: .celsius,
            calendar: DockCalendarSnapshot(access: .granted, events: [offsite]),
            now: Self.now)
        #expect(menu.items.contains { Self.plain($0.title).hasPrefix("Offsite\tUntil ") })

        let empty = SystemStatsMenu.make(
            snapshot: SystemStatsSnapshot(),
            processes: [],
            unit: .celsius,
            calendar: DockCalendarSnapshot(access: .granted),
            now: Self.now)
        #expect(empty.items.map(\.title).contains("No events\ttoday or tomorrow"))
    }

    @Test
    func `the remaining count covers timed events still ahead today`() {
        let snapshot = DockCalendarSnapshot(access: .granted, events: [
            Self.event("Done", startingIn: -120),
            Self.event("Standup", startingIn: -10),
            Self.event("Review", startingIn: 45),
            Self.event("Holiday", startingIn: -600, lasting: 1440, allDay: true),
            Self.event("Planning", startingIn: 24 * 60),
        ])
        #expect(snapshot.remainingTodayCount(now: Self.now, calendar: Self.calendar) == 2)
    }

    @MainActor
    @Test
    func `the detail menu lists upcoming events or offers to ask for access`() {
        let granted = DockCalendarSnapshot(access: .granted, events: [Self.event("Review", startingIn: 45)])
        let menu = SystemStatsMenu.make(
            snapshot: SystemStatsSnapshot(), processes: [], unit: .celsius, calendar: granted, now: Self.now)
        let titles = menu.items.map(\.title)
        #expect(titles.first == "Calendar")
        #expect(titles.contains { $0.hasPrefix("Review\t") })
        #expect(titles.contains("Open Calendar"))

        let undecided = SystemStatsMenu.make(
            snapshot: SystemStatsSnapshot(),
            processes: [],
            unit: .celsius,
            calendar: DockCalendarSnapshot(access: .notDetermined),
            now: Self.now)
        #expect(undecided.items.map(\.title).contains("Allow Calendar Access…"))

        let none = SystemStatsMenu.make(snapshot: SystemStatsSnapshot(), processes: [], unit: .celsius)
        #expect(!none.items.map(\.title).contains("Calendar"))
    }

    @MainActor
    @Test
    func `a build without a calendar usage description never asks for access`() {
        // The test runner's bundle declares no calendar usage, so asking would get the process killed.
        #expect(DockCalendarMonitor.currentAccess(bundle: .main) == .unavailable)
    }
}

@MainActor
struct DockPanelChromeTests {
    private static func strip(needsAccessibility: Bool) -> DockWidgetsContentView {
        let metrics = DockPanelMetrics(tileSize: 52)
        let kinds: [DockWidgetKind] = [.cpu, .memory]
        let view = DockWidgetsContentView(frame: CGRect(
            x: 0, y: 0,
            width: DockWidgetLayout.length(for: kinds, metrics: metrics),
            height: metrics.thickness))
        view.metrics = metrics
        view.kinds = kinds
        view.needsAccessibility = needsAccessibility
        return view
    }

    @Test
    func `the accessibility notice sits in the content's top right corner only while it is missing`() throws {
        #expect(Self.strip(needsAccessibility: false).accessibilityNoticeRect == nil)
        let view = Self.strip(needsAccessibility: true)
        let content = try #require(view.contentRect)
        let notice = try #require(view.accessibilityNoticeRect)
        #expect(notice.maxX == content.maxX && notice.maxY == content.maxY)
        #expect(notice.width == DockPanelContentView.accessibilityNoticeSize(scale: view.metrics.scale))
    }

    @Test
    func `a click on the notice opens the Accessibility settings and nothing else`() throws {
        let view = Self.strip(needsAccessibility: true)
        var allowed = 0
        var clicked = 0
        view.onAllowAccessibility = { allowed += 1 }
        view.onClick = { clicked += 1 }
        let notice = try #require(view.accessibilityNoticeRect)
        view.handleClick(at: CGPoint(x: notice.midX, y: notice.midY))
        #expect(allowed == 1 && clicked == 0)
        view.handleClick(at: CGPoint(x: view.bounds.minX + 20, y: view.bounds.midY))
        view.handleClick(at: nil)
        #expect(allowed == 1 && clicked == 2)
        #expect(view.accessibilityCustomActions()?.count == 1)

        view.needsAccessibility = false
        view.handleClick(at: CGPoint(x: notice.midX, y: notice.midY))
        #expect(allowed == 1 && clicked == 3)
        #expect(view.accessibilityCustomActions()?.isEmpty ?? true)
    }

    @Test
    func `a missing reading is a light, smaller dash that keeps the figure size for sharing`() {
        let view = Self.strip(needsAccessibility: false)
        let missing = view.valueText(nil, unit: "%", color: .labelColor, preferredSize: 13.5, fitting: 100)
        let present = view.valueText("82", unit: "%", color: .labelColor, preferredSize: 13.5, fitting: 100)
        #expect(missing.text.string == "–")
        #expect(missing.font.pointSize == present.font.pointSize)
        let font = missing.text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
        #expect(abs((font?.pointSize ?? 0) - 13.5 * 0.7) < 0.01)
        #expect(font.map { NSFontManager.shared.weight(of: $0) } ?? 99 <= 5)
        #expect(missing.text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            == .tertiaryLabelColor)
    }
}

@MainActor
struct DockWidgetStripDrawingTests {
    private static func strip(_ kinds: [DockWidgetKind], snapshot: SystemStatsSnapshot = SystemStatsSnapshot())
        -> DockWidgetsContentView
    {
        let metrics = DockPanelMetrics(tileSize: 68)
        let view = DockWidgetsContentView(frame: CGRect(
            x: 0, y: 0,
            width: DockWidgetLayout.length(for: kinds, metrics: metrics),
            height: metrics.thickness))
        view.metrics = metrics
        view.kinds = kinds
        view.snapshot = snapshot
        return view
    }

    @Test
    func `every ring on the strip draws its figure at one size`() throws {
        let view = Self.strip(
            [.cpu, .memory],
            snapshot: SystemStatsSnapshot(cpuUsage: 100, memoryUsedBytes: 72, memoryTotalBytes: 100))
        let rect = CGRect(x: 0, y: 0, width: 60, height: view.metrics.thickness - 20)
        let width = view.gaugeMetrics(in: rect).innerWidth
        let preferred = 13.5 * view.metrics.scale
        let hundred = view.valueText("100", unit: "%", color: .labelColor, preferredSize: preferred, fitting: width)
        // "100%" sets the size, and "72%" follows it instead of drawing larger.
        #expect(hundred.font.pointSize < preferred)
        for kinds: [DockWidgetKind] in [[.cpu, .memory], [.memory, .cpu]] {
            view.kinds = kinds
            let widgets = view.layoutWidgets(in: rect)
            #expect(widgets.map(\.kind) == kinds)
            for widget in widgets {
                let figure = try #require(widget.figure)
                #expect(figure.font.pointSize == hundred.font.pointSize)
                #expect(figure.text.string == (widget.kind == .cpu ? "100%" : "72%"))
            }
        }
        view.kinds = [.memory]
        #expect(view.layoutWidgets(in: rect).first?.figure?.font.pointSize == preferred)
    }

    @Test
    func `layout reads temperature once per draw and preserves missing and non-gauge widgets`() throws {
        let view = Self.strip([.temperature, .clock, .gpu, .cpu], snapshot: SystemStatsSnapshot(cpuUsage: 100))
        var reads = 0
        view.now = {
            reads += 1
            return Date(timeIntervalSince1970: 0)
        }
        let widgets = view.layoutWidgets(in: view.bounds)
        #expect(reads == 1)
        #expect(widgets[0].figure?.text.string == "–")
        #expect(widgets[1].figure == nil)
        #expect(widgets[2].figure?.text.string == "–")
        let cpu = try #require(widgets[3].figure)
        #expect(widgets[2].figure?.font.pointSize == cpu.font.pointSize)
        #expect(cpu.text.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemRed)
        _ = view.layoutWidgets(in: view.bounds)
        #expect(reads == 2)
    }

    @Test
    func `the main values share one baseline and the captions another`() {
        let view = Self.strip([.battery, .clock])
        let rect = CGRect(x: 10, y: 4, width: 80, height: 60)
        #expect(view.primaryBaseline(in: rect) == rect.midY - 2 * view.metrics.scale)
        #expect(view.captionBaseline(in: rect) == rect.midY - 14 * view.metrics.scale)
    }

    @Test
    func `a muted volume shows the muted symbol and says so`() throws {
        let muted = Self.strip([.volume], snapshot: SystemStatsSnapshot(outputVolume: 0.6, isOutputMuted: true))
        let reading = try #require(muted.gaugeReading(.volume))
        #expect(reading.value == nil && reading.symbol == "speaker.slash.fill" && reading.caption == "MUTED")
        let playing = Self.strip([.volume], snapshot: SystemStatsSnapshot(outputVolume: 0.6))
        #expect(playing.gaugeReading(.volume)?.value == "60")
        #expect(playing.gaugeReading(.volume)?.caption == "VOL")
    }

    @Test
    func `memory names pressure when pressure colours its ring`() throws {
        func reading(_ pressure: SystemMemoryPressure, used: UInt64) throws -> DockWidgetsContentView.GaugeReading {
            try #require(Self.strip([.memory], snapshot: SystemStatsSnapshot(
                memoryUsedBytes: used, memoryTotalBytes: 100, memoryPressure: pressure)).gaugeReading(.memory))
        }
        #expect(try reading(.normal, used: 50).caption == "MEM")
        // Red for the share in use: the figure already says why.
        #expect(try reading(.normal, used: 90).caption == "MEM")
        for pressure in [SystemMemoryPressure.warning, .critical] {
            let shown = try reading(pressure, used: 50)
            #expect(shown.caption == "PRESSURE" && shown.captionShowsLevel)
        }
    }

    @Test
    func `the clock drops its date beside the calendar`() {
        #expect(Self.strip([.clock]).clockShowsDate)
        #expect(!Self.strip([.calendar, .clock]).clockShowsDate)
    }

    @Test
    func `the upload trend is not a warning colour`() throws {
        let upload = try #require(DockWidgetsContentView.uploadColor.usingColorSpace(.sRGB))
        // Violet: blue-dominant, unlike the reserved orange and red.
        #expect(upload.blueComponent > upload.redComponent && upload.blueComponent > upload.greenComponent)
        #expect(upload != DockWidgetsContentView.downloadColor)
    }
}
