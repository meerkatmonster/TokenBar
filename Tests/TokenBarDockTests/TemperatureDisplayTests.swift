import AppKit
import Foundation
import Testing
@testable import TokenBarDock

@MainActor
struct TemperatureDisplayTests {
    private static let calendar = TemperatureRecorderTests.calendar
    private static let now = TemperatureRecorderTests.morning.addingTimeInterval(6 * 3600)
    /// 2:05 PM that day in Berlin.
    private static let peakTime = calendar.date(
        from: DateComponents(year: 2026, month: 11, day: 29, hour: 14, minute: 5))!
    private static let locale = Locale(identifier: "en_US")

    private static func overview(
        peak: Double = 98,
        at: Date = peakTime,
        hot: Double = 12 * 60,
        warm: Double = 20 * 60,
        recording: Bool = true) -> TemperatureOverview
    {
        TemperatureOverview(
            history: TemperatureHistory(days: [
                TemperatureDay(day: "2026-11-27", peak: 91, at: peakTime.addingTimeInterval(-2 * 86400)),
                TemperatureDay(day: "2026-11-29", peak: peak, at: at, secondsAt90: warm, secondsAt95: hot),
            ]),
            isRecording: recording)
    }

    /// Short times use a narrow no-break space before AM and PM.
    private static func plain(_ text: String) -> String {
        text.replacingOccurrences(of: "\u{202F}", with: " ").replacingOccurrences(of: "\u{00A0}", with: " ")
    }

    private static func formatting(_ unit: SystemTemperatureUnit) -> TemperatureFormatting {
        TemperatureFormatting(unit: unit, calendar: self.calendar, locale: self.locale)
    }

    private static func menu(
        _ overview: TemperatureOverview?,
        unit: SystemTemperatureUnit = .celsius,
        now: Date = now) -> NSMenu
    {
        SystemStatsMenu.make(
            snapshot: SystemStatsSnapshot(temperature: 64),
            processes: [],
            unit: unit,
            now: now,
            temperature: overview,
            temperatureCalendar: self.calendar)
    }

    private static func rows(_ menu: NSMenu) -> [String] {
        menu.items.compactMap { ($0 as? SystemStatsReadOnlyItem)?.title }.map(self.plain)
    }

    private static func historyRows(_ menu: NSMenu) -> [String] {
        let submenu = menu.items.first { $0.title == "Temperature History" }?.submenu
        return submenu.map(self.rows) ?? []
    }

    // MARK: Formatting

    @Test
    func `a peak reads in either unit with its time`() {
        let day = Self.overview().history.days[1]
        #expect(Self.plain(Self.formatting(.celsius).peak(day, now: Self.now)) == "98°C at 2:05 PM")
        #expect(Self.plain(Self.formatting(.fahrenheit).peak(day, now: Self.now)) == "208°F at 2:05 PM")
        // The clock was turned back to before the peak: its time cannot be right.
        #expect(Self.formatting(.celsius).peak(day, now: Self.peakTime.addingTimeInterval(-60)) == "98°C")
    }

    @Test
    func `durations read in minutes and hours`() {
        #expect(TemperatureFormatting.duration(seconds: 0) == "0 min")
        #expect(TemperatureFormatting.duration(seconds: 12) == "<1 min")
        #expect(TemperatureFormatting.duration(seconds: 12 * 60 + 40) == "12 min")
        #expect(TemperatureFormatting.duration(seconds: 3600) == "1 hr")
        #expect(TemperatureFormatting.duration(seconds: 3900) == "1 hr 5 min")
        #expect(TemperatureFormatting.duration(seconds: .nan) == "0 min")
    }

    @Test
    func `days are named relative to today`() {
        let formatting = Self.formatting(.celsius)
        #expect(formatting.dayName(Self.now, now: Self.now) == "Today")
        #expect(formatting.dayName(Self.now.addingTimeInterval(-86400), now: Self.now) == "Yesterday")
        #expect(formatting.dayName(Self.now.addingTimeInterval(-2 * 86400), now: Self.now) == "Fri, Nov 27")
    }

    // MARK: Menu

    @Test
    func `the menu shows today's peak and time spent hot under the temperature`() throws {
        let rows = Self.rows(Self.menu(Self.overview()))
        let temperature = try #require(rows.firstIndex(of: "Temperature\t64°C"))
        #expect(rows[temperature + 1].hasPrefix("Peak today\t98°C at "))
        #expect(rows[temperature + 2] == "Time at 95°C or hotter today\t12 min")

        let fahrenheit = Self.rows(Self.menu(Self.overview(), unit: .fahrenheit))
        #expect(fahrenheit.contains { $0.hasPrefix("Peak today\t208°F at ") })
        #expect(fahrenheit.contains("Time at 203°F or hotter today\t12 min"))
    }

    @Test
    func `before today's first reading the menu says there is none`() {
        let tomorrow = Self.now.addingTimeInterval(86400)
        let rows = Self.rows(Self.menu(Self.overview(), now: tomorrow))
        #expect(rows.contains("Peak today\tNo readings yet"))
        #expect(!rows.contains { $0.hasPrefix("Time at ") })
    }

    @Test
    func `the history submenu lists seven days with hot time and the throttling note`() throws {
        let rows = Self.historyRows(Self.menu(Self.overview()))
        #expect(rows[0].hasPrefix("Today\t98°C at "))
        #expect(rows[1] == "Time at 95°C or hotter\t12 min")
        #expect(rows[2] == "Time at 90°C or hotter\t20 min")
        #expect(rows[3] == "Yesterday\tNo readings")
        #expect(rows[4].hasPrefix("Fri, Nov 27\t91°C at ") || rows[4].contains("91°C"))
        // Seven days, today's two hot rows, and two notes.
        #expect(rows.count == 11)
        #expect(rows.contains("Fanless MacBook Airs slow down when hot."))
        #expect(rows.last?.replacingOccurrences(of: "\n", with: " ")
            == "Recorded only while the temperature widget is on screen.")
    }

    @Test
    func `a switched-off history stays listed but shows nothing for today`() {
        let menu = Self.menu(Self.overview(recording: false))
        #expect(!Self.rows(menu).contains { $0.hasPrefix("Peak today") })
        #expect(Self.historyRows(menu).last == "Temperature history is off.")

        let empty = Self.menu(TemperatureOverview(isRecording: false))
        #expect(!empty.items.contains { $0.title == "Temperature History" })
        #expect(!Self.menu(nil).items.contains { $0.title == "Temperature History" })
        #expect(!Self.rows(Self.menu(nil)).contains { $0.hasPrefix("Peak today") })
    }

    @Test
    func `an open menu takes newer readings without repeating rows`() {
        let menu = Self.menu(Self.overview())
        let count = menu.numberOfItems
        for peak in [99.0, 101.0] {
            SystemStatsMenu.update(
                menu,
                snapshot: SystemStatsSnapshot(temperature: peak),
                unit: .celsius,
                temperature: Self.overview(peak: peak),
                temperatureCalendar: Self.calendar,
                now: Self.now)
        }
        #expect(menu.numberOfItems == count)
        #expect(Self.rows(menu).filter { $0.hasPrefix("Peak today") }.count == 1)
        #expect(Self.rows(menu).contains { $0.hasPrefix("Peak today\t101°C") })
        #expect(Self.historyRows(menu)[0].hasPrefix("Today\t101°C"))
    }

    @Test
    func `the new rows fit the menu's label column in both units`() {
        for unit in [SystemTemperatureUnit.celsius, .fahrenheit] {
            let menu = Self.menu(Self.overview(), unit: unit)
            let items = menu.items.compactMap { $0 as? SystemStatsReadOnlyItem }
            let layout = SystemStatsRowLayout(rows: items.compactMap(\.row))
            for row in items.compactMap(\.row) {
                #expect(layout.label(for: row) == row.label, "\(row.label) is cut short")
                #expect(layout.value(for: row) == row.value, "\(row.value) is cut short")
            }
        }
    }

    // MARK: Hover text and VoiceOver

    private static func view(_ overview: TemperatureOverview?, temperature: Double? = 64) -> DockWidgetsContentView {
        let view = DockWidgetsContentView(frame: CGRect(x: 0, y: 0, width: 80, height: 72))
        view.now = { self.now }
        view.temperatureUnit = .celsius
        view.kinds = [.temperature]
        view.temperatureOverview = overview
        view.snapshot = SystemStatsSnapshot(temperature: temperature)
        return view
    }

    @Test
    func `the hover text and accessibility value include today's peak`() throws {
        // The view reads its own calendar, so date the record where that calendar puts `now`.
        let calendar = Calendar.current
        let formatting = TemperatureFormatting(unit: .celsius, calendar: calendar)
        let at = Self.now.addingTimeInterval(-60)
        let overview = TemperatureOverview(history: TemperatureHistory(days: [TemperatureDay(
            day: AgentActivityRecorder.dayKey(for: Self.now, calendar: calendar), peak: 98, at: at)]))
        let view = Self.view(overview)
        let time = formatting.time(at)
        #expect(view.shortDescription == "Temperature: 64°C, peak today 98°C at \(time)")
        #expect(view.toolTip == view.shortDescription)
        #expect(view.contentDescription == "Temperature: 64°C hottest, peak today 98°C at \(time)")
        #expect(view.accessibilityValue() as? String == view.contentDescription)

        #expect(Self.view(nil).shortDescription == "Temperature: 64°C")
        #expect(Self.view(overview, temperature: nil).shortDescription
            == "Temperature: unavailable, peak today 98°C at \(time)")
        var off = overview
        off.isRecording = false
        #expect(Self.view(off).shortDescription == "Temperature: 64°C")
    }

    // MARK: Gauge marker

    private static func marker(
        _ overview: TemperatureOverview?,
        now: Date = now,
        scale: CGFloat = 1) -> Double?
    {
        TemperatureGaugeMarker.fraction(overview: overview, now: now, calendar: self.calendar, scale: scale)
    }

    @Test
    func `the gauge marks today's peak on the ring's own scale`() {
        #expect(Self.marker(Self.overview()) == SystemStatsSnapshot.temperatureFraction(98))
        #expect(Self.marker(Self.overview(peak: 70)) == 0.5)
    }

    @Test
    func `the gauge shows no mark without a valid peak for today`() {
        #expect(Self.marker(nil) == nil)
        #expect(Self.marker(TemperatureOverview()) == nil)
        #expect(Self.marker(Self.overview(recording: false)) == nil)
        // Yesterday's peak is not today's.
        #expect(Self.marker(Self.overview(), now: Self.now.addingTimeInterval(86400)) == nil)
        for peak in [Double.nan, -5, 400] {
            #expect(Self.marker(Self.overview(peak: peak)) == nil)
        }
    }

    @Test
    func `a gauge too small for a second mark has none`() {
        let overview = Self.overview()
        #expect(Self.marker(overview, scale: TemperatureGaugeMarker.minimumScale) != nil)
        #expect(Self.marker(overview, scale: 0.5) == nil)
        // The default "Readable" size keeps the mark.
        let readable = DockPanelMetrics(tileSize: DockPanelConfiguration.readableTileSize).scale
        #expect(Self.marker(overview, scale: readable) != nil)
    }

    @Test
    func `the temperature history preference is on by default and saved`() {
        let defaults = MemoryDefaults()
        #expect(DockPanelPreferences.load(from: defaults).recordsTemperatureHistory)
        var preferences = DockPanelPreferences()
        preferences.recordsTemperatureHistory = false
        preferences.save(to: defaults)
        #expect(!DockPanelPreferences.load(from: defaults).recordsTemperatureHistory)
        #expect(DockPanelPreferences.load(from: defaults).recordsCapacityHistory)
    }
}

/// Preferences kept in memory, so the test leaves no defaults domain behind.
private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    init() {
        super.init(suiteName: "TokenBarTemperature-\(UUID().uuidString)")!
    }

    override func object(forKey defaultName: String) -> Any? {
        self.values[defaultName]
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        self.values[defaultName] = value
    }

    override func set(_ value: Bool, forKey defaultName: String) {
        self.values[defaultName] = value
    }

    override func set(_ value: Int, forKey defaultName: String) {
        self.values[defaultName] = value
    }

    override func bool(forKey defaultName: String) -> Bool {
        self.values[defaultName] as? Bool ?? false
    }

    override func integer(forKey defaultName: String) -> Int {
        self.values[defaultName] as? Int ?? 0
    }

    override func string(forKey defaultName: String) -> String? {
        self.values[defaultName] as? String
    }

    override func stringArray(forKey defaultName: String) -> [String]? {
        self.values[defaultName] as? [String]
    }
}
