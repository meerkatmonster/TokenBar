import AppKit

/// Builds the detail menu shown when the system stats panel is clicked: the readings behind each
/// number, plus the processes using the most CPU and memory.
///
/// The menu opens at once with what is already known. Readings the strip does not sample and the process lists
/// arrive a moment later and are filled in while the menu is open, through the `update` functions.
@MainActor
public enum SystemStatsMenu {
    /// Tags that mark the parts of the menu the `update` functions replace.
    enum Section: Int {
        case calendar = 0x7B01
        case readings = 0x7B02
        case topCPU = 0x7B03
        case topMemory = 0x7B04
        case moreReadings = 0x7B05
        case temperatureHistory = 0x7B06
    }

    /// How long the process lists may take before the menu says they are unavailable.
    static let processTimeout: TimeInterval = 3

    /// - Parameter processes: The processes to list, or nil to read them in the background and fill the lists in
    ///   once `ps` answers.
    /// - Parameter temperature: Recorded temperatures, for today's peak under the temperature reading and the
    ///   history submenu. Nil when nothing records them.
    /// - Parameter showsTemperature: False while the temperature is switched off: there is no reading to wait for,
    ///   so its rows are left out. Stored history stays in its submenu.
    public static func make(
        snapshot: SystemStatsSnapshot,
        processes: [SystemProcessUsage]? = nil,
        unit: SystemTemperatureUnit = .current(),
        calendar: DockCalendarSnapshot? = nil,
        now: Date = Date(),
        requestCalendarAccess: (@MainActor () -> Void)? = nil,
        advice: CapacityAdvice? = nil,
        showCapacityDetails: (@MainActor () -> Void)? = nil,
        temperature: TemperatureOverview? = nil,
        temperatureCalendar: Calendar = .autoupdatingCurrent,
        showsTemperature: Bool = true)
        -> NSMenu
    {
        let menu = NSMenu()
        // Read-only rows are disabled so they never highlight or get chosen; commands stay enabled.
        menu.autoenablesItems = false

        // The menu must fit on screen above the Dock, so each reading gets one row here and the
        // long lists (top processes, breakdowns) live in submenus.
        if let calendar {
            for item in self.calendarItems(calendar: calendar, now: now, requestAccess: requestCalendarAccess) {
                menu.addItem(item)
            }
        }

        if let advice {
            // Sentence case, as Settings → Dock titles the same section.
            menu.addItem(.sectionHeader(title: self.text("dock_widget_menu_capacity")))
            menu.addItem(self.note(advice.summary))
            // With recording off and nothing to judge from, the summary already says all there is.
            if !advice.hasNoAdviceWhileOff {
                if advice.memory.verdict != .collecting {
                    menu.addItem(self.note(
                        DockWidgetText.format("dock_widget_menu_capacity_memory", advice.memory.headline),
                        isDetail: true))
                    menu.addItem(self.note(
                        DockWidgetText.format("dock_widget_menu_capacity_disk", advice.disk.headline),
                        isDetail: true))
                } else {
                    for line in advice.memory.details {
                        menu.addItem(self.note(line, isDetail: true))
                    }
                }
            }
            if let showCapacityDetails {
                let title = self.text(
                    advice.hasNoAdviceWhileOff
                        ? "dock_widget_menu_turn_on_recording"
                        : "dock_widget_menu_see_evidence")
                menu.addItem(DockMenuItem(title: title) {
                    showCapacityDetails()
                })
            }
            menu.addItem(.separator())
        }

        menu.addItem(.sectionHeader(title: self.text("dock_widget_menu_system")))
        let temperatureContext = temperature.map {
            TemperatureContext(overview: $0, unit: unit, calendar: temperatureCalendar, now: now)
        }
        let readings = self.readingItems(
            snapshot: snapshot,
            unit: unit,
            temperature: temperatureContext,
            showsTemperature: showsTemperature)
        for item in readings {
            menu.addItem(item)
        }

        menu.addItem(.separator())
        menu.addItem(self.sectionSubmenu(self.text("dock_widget_menu_top_cpu"), section: .topCPU))
        menu.addItem(self.sectionSubmenu(self.text("dock_widget_menu_top_memory"), section: .topMemory))
        if let temperatureContext, temperatureContext.overview.isRecording
            || !temperatureContext.overview.history.days.isEmpty
        {
            menu.addItem(self.sectionSubmenu(
                DockTemperatureText.string("dock_temp_history_title"),
                section: .temperatureHistory))
        }
        menu.addItem(self.sectionSubmenu(self.text("dock_widget_menu_more_readings"), section: .moreReadings))
        self.fillProcessLists(of: menu, with: processes.map(ProcessList.init(processes:)) ?? .loading)
        self.fillMoreReadings(of: menu, snapshot: snapshot, unit: unit)
        if let temperatureContext {
            self.fillTemperatureHistory(of: menu, with: temperatureContext)
        }

        menu.addItem(.separator())
        menu.addItem(DockMenuItem(title: self.text("dock_widget_menu_open_activity_monitor")) {
            let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        })
        self.layOutReadOnlyItems(in: menu)
        if processes == nil {
            self.loadProcesses(into: menu)
        }
        return menu
    }

    // MARK: - Updating an open menu

    /// Replaces the readings with a newer snapshot. Safe while the menu is open.
    public static func update(
        _ menu: NSMenu,
        snapshot: SystemStatsSnapshot,
        unit: SystemTemperatureUnit = .current(),
        temperature: TemperatureOverview? = nil,
        temperatureCalendar: Calendar = .autoupdatingCurrent,
        now: Date = Date(),
        showsTemperature: Bool = true)
    {
        let temperatureContext = temperature.map {
            TemperatureContext(overview: $0, unit: unit, calendar: temperatureCalendar, now: now)
        }
        if let temperatureContext {
            self.fillTemperatureHistory(of: menu, with: temperatureContext)
        }
        let readings = self.readingItems(
            snapshot: snapshot,
            unit: unit,
            temperature: temperatureContext,
            showsTemperature: showsTemperature)
        self.replace(.readings, in: menu, with: readings) { menu in
            // Right after the "System" header.
            (menu.items.firstIndex { $0.isSectionHeader && $0.title == self.text("dock_widget_menu_system") } ?? -1) + 1
        }
        self.fillMoreReadings(of: menu, snapshot: snapshot, unit: unit)
        self.layOutReadOnlyItems(in: menu)
    }

    /// Replaces the calendar section, or removes it when `calendar` is nil: the widget was turned off or the
    /// monitor stopped. Titles shown before access was withdrawn do not stay on screen.
    public static func update(
        _ menu: NSMenu,
        calendar: DockCalendarSnapshot?,
        now: Date = Date(),
        requestAccess: (@MainActor () -> Void)? = nil)
    {
        let items = calendar.map { self.calendarItems(calendar: $0, now: now, requestAccess: requestAccess) } ?? []
        self.replace(.calendar, in: menu, with: items) { _ in 0 }
        self.layOutReadOnlyItems(in: menu)
    }

    /// What the process submenus show.
    enum ProcessList: Equatable, Sendable {
        case loading
        /// The busiest processes by CPU and by memory, already named.
        case top(cpu: [SystemProcessUsage], memory: [SystemProcessUsage])
        /// `ps` failed or took too long.
        case unavailable

        /// Picks the rows to show. Full names are looked up only for those, which reads the process table, so
        /// the background loader calls this off the main thread.
        nonisolated init(processes: [SystemProcessUsage]) {
            let top = SystemProcessSampler.topLists(processes, limit: 8, minimumCPU: 0.1)
            self = .top(cpu: top.cpu, memory: top.memory)
        }
    }

    static func update(_ menu: NSMenu, processes: ProcessList) {
        self.fillProcessLists(of: menu, with: processes)
    }

    /// Runs `ps` off the main thread, with a deadline, and fills the lists of `menu` in when it answers.
    private static func loadProcesses(into menu: NSMenu) {
        let box = WeakMenu(menu)
        SystemProcessSampler.sample(timeout: self.processTimeout) { processes in
            let list = processes.map(ProcessList.init(processes:)) ?? .unavailable
            Task { @MainActor in
                guard let menu = box.menu else { return }
                self.fillProcessLists(of: menu, with: list)
            }
        }
    }

    // MARK: - Sections

    private static func readingItems(
        snapshot: SystemStatsSnapshot,
        unit: SystemTemperatureUnit,
        temperature: TemperatureContext?,
        showsTemperature: Bool)
        -> [NSMenuItem]
    {
        let pending = self.text("dock_widget_menu_measuring")
        let unavailable = self.text("dock_widget_menu_unavailable")
        func sampled(_ source: SystemStatsSources) -> Bool {
            snapshot.sampledSources.contains(source)
        }
        var items: [NSMenuItem] = []
        items.append(self.row("CPU", snapshot.cpuUsage.map { "\(Int($0.rounded()))%" } ?? pending))
        if let gpu = snapshot.gpuUsage {
            items.append(self.row("GPU", "\(Int(gpu.rounded()))%"))
        } else if !sampled(.gpu) {
            items.append(self.row("GPU", pending))
        }
        let memory = self.text("dock_widget_menu_memory")
        if let used = snapshot.memoryUsedBytes, let usage = snapshot.memoryUsage {
            items.append(self.row(
                memory,
                DockWidgetText.format(
                    "dock_widget_menu_amount_of_percent",
                    SystemStatsFormatting.gigabytes(used),
                    SystemStatsFormatting.gigabytes(snapshot.memoryTotalBytes),
                    "\(Int(usage.rounded()))%")))
        } else {
            items.append(self.row(memory, sampled(.memory) ? unavailable : pending))
        }
        items.append(self.row(
            self.text("dock_widget_menu_memory_pressure"),
            sampled(.memory) ? self.pressureText(snapshot.memoryPressure) : pending))
        if showsTemperature {
            let temperatureLabel = self.text("dock_widget_menu_temperature")
            if let hottest = snapshot.temperature {
                items.append(self.row(temperatureLabel, SystemStatsFormatting.temperature(hottest, unit: unit)))
            } else {
                items.append(self.row(temperatureLabel, sampled(.temperature) ? unavailable : pending))
            }
            if let temperature {
                items += self.todayTemperatureRows(temperature)
            }
        }
        func rates(_ down: Double?, _ up: Double?) -> String {
            let download = SystemStatsFormatting.networkRate(
                down,
                unavailable: snapshot.isNetworkDownUnavailable) ?? pending
            let upload = SystemStatsFormatting.networkRate(
                up,
                unavailable: snapshot.isNetworkUpUnavailable) ?? pending
            return "↓ \(download)  ↑ \(upload)"
        }
        items.append(self.row(
            self.text("dock_widget_menu_network"),
            rates(snapshot.networkDownRate, snapshot.networkUpRate)))
        items.append(self.row(
            self.text("dock_widget_menu_network_peak"),
            rates(
                snapshot.networkDownPeak ?? snapshot.networkDownRate,
                snapshot.networkUpPeak ?? snapshot.networkUpRate)))
        let batteryLabel = self.text("dock_widget_menu_battery")
        if let battery = snapshot.battery {
            items.append(self.row(
                batteryLabel,
                "\(Int(battery.percent.rounded()))% · \(SystemStatsFormatting.batteryStatus(battery))"))
        } else if !sampled(.battery) {
            items.append(self.row(batteryLabel, pending))
        }
        let diskLabel = self.text("dock_widget_menu_disk_free")
        if let total = snapshot.diskTotalBytes, let available = snapshot.diskAvailableBytes {
            items.append(self.row(
                diskLabel,
                DockWidgetText.format(
                    "dock_widget_menu_amount_of",
                    SystemStatsFormatting.diskSize(available),
                    SystemStatsFormatting.diskSize(total))))
        } else if !sampled(.disk) {
            items.append(self.row(diskLabel, pending))
        }
        return self.tagged(items, .readings)
    }

    private static func fillMoreReadings(of menu: NSMenu, snapshot: SystemStatsSnapshot, unit: SystemTemperatureUnit) {
        self.fill(.moreReadings, of: menu) { submenu in
            if let user = snapshot.cpuUser, let system = snapshot.cpuSystem {
                submenu.addItem(self.row(self.text("dock_widget_menu_cpu_user"), "\(Int(user.rounded()))%"))
                submenu.addItem(self.row(self.text("dock_widget_menu_cpu_system"), "\(Int(system.rounded()))%"))
            }
            let memory: [(String, UInt64?)] = [
                ("dock_widget_menu_memory_apps", snapshot.memoryAppBytes),
                ("dock_widget_menu_memory_wired", snapshot.memoryWiredBytes),
                ("dock_widget_menu_memory_compressed", snapshot.memoryCompressedBytes),
                ("dock_widget_menu_swap_used", snapshot.swapUsedBytes),
            ]
            for (key, bytes) in memory {
                if let bytes {
                    submenu.addItem(self.row(self.text(key), SystemStatsFormatting.gigabytes(bytes)))
                }
            }
            if let average = snapshot.averageTemperature {
                submenu.addItem(self.row(
                    self.text("dock_widget_menu_chip_average"),
                    SystemStatsFormatting.temperature(average, unit: unit)))
            }
            if let battery = snapshot.batteryTemperature {
                submenu.addItem(self.row(
                    self.text("dock_widget_menu_battery_temperature"),
                    SystemStatsFormatting.temperature(battery, unit: unit)))
            }
            submenu.addItem(self.row(
                self.text("dock_widget_menu_thermal_state"),
                self.thermalText(snapshot.thermalState)))
            if let volume = snapshot.outputVolume {
                submenu.addItem(self.row(
                    self.text("dock_widget_menu_volume"),
                    snapshot.isOutputMuted ? self.text("dock_widget_menu_muted") : "\(Int((volume * 100).rounded()))%"))
            }
            if snapshot.uptime > 0 {
                submenu.addItem(self.row(
                    self.text("dock_widget_menu_uptime"),
                    SystemStatsFormatting.uptime(snapshot.uptime)))
            }
        }
    }

    // MARK: - Temperature history

    /// What the temperature rows are drawn from.
    private struct TemperatureContext {
        var overview: TemperatureOverview
        var unit: SystemTemperatureUnit
        var calendar: Calendar
        var now: Date

        var formatting: TemperatureFormatting {
            TemperatureFormatting(unit: self.unit, calendar: self.calendar)
        }

        var today: TemperatureDay? {
            self.overview.today(now: self.now, calendar: self.calendar)
        }
    }

    /// Today's peak and time spent hot, after the temperature reading. Nothing while recording is off.
    private static func todayTemperatureRows(_ context: TemperatureContext) -> [NSMenuItem] {
        guard context.overview.isRecording else { return [] }
        let formatting = context.formatting
        let label = DockTemperatureText.string("dock_temp_peak_today")
        guard let day = context.today else {
            return [self.row(label, DockTemperatureText.string("dock_temp_no_readings_today"))]
        }
        return [
            self.row(label, formatting.peak(day, now: context.now)),
            self.row(
                DockTemperatureText.format(
                    "dock_temp_time_hot_today",
                    formatting.temperature(TemperatureHistory.hotCelsius)),
                TemperatureFormatting.duration(seconds: day.secondsAt95)),
        ]
    }

    /// The last seven days, each with its peak and, when it ran hot, how long.
    private static func fillTemperatureHistory(of menu: NSMenu, with context: TemperatureContext) {
        let formatting = context.formatting
        self.fill(.temperatureHistory, of: menu) { submenu in
            let days = context.overview.recentDays(now: context.now, calendar: context.calendar)
            for (date, record) in days {
                let name = formatting.dayName(date, now: context.now)
                guard let record else {
                    submenu.addItem(self.row(name, DockTemperatureText.string("dock_temp_no_readings_day")))
                    continue
                }
                submenu.addItem(self.row(name, formatting.peak(record, now: context.now)))
                var thresholds = [(TemperatureHistory.hotCelsius, record.secondsAt95)]
                // The lower mark is shown for today only, to keep the list short.
                if context.calendar.isDate(date, inSameDayAs: context.now) {
                    thresholds.append((TemperatureHistory.warmCelsius, record.secondsAt90))
                }
                for (celsius, seconds) in thresholds where seconds > 0 {
                    submenu.addItem(self.row(
                        DockTemperatureText.format("dock_temp_time_hot", formatting.temperature(celsius)),
                        TemperatureFormatting.duration(seconds: seconds),
                        isDetail: true))
                }
            }
            submenu.addItem(.separator())
            submenu.addItem(self.note(DockTemperatureText.string("dock_temp_throttle_note"), isDetail: true))
            submenu.addItem(self.note(
                DockTemperatureText.string(
                    context.overview.isRecording ? "dock_temp_visible_note" : "dock_temp_off_note"),
                isDetail: true))
        }
    }

    private static func fillProcessLists(of menu: NSMenu, with processes: ProcessList) {
        guard case let .top(cpu, memory) = processes else {
            let text = self.text(
                processes == .loading ? "dock_widget_menu_loading" : "dock_widget_menu_list_unavailable")
            for section in [Section.topCPU, .topMemory] {
                self.fill(section, of: menu) { $0.addItem(self.row(text, "", isDetail: true)) }
            }
            return
        }
        self.fill(.topCPU, of: menu) { submenu in
            for process in cpu {
                submenu.addItem(self.row(process.name, String(format: "%.1f%%", process.cpuPercent)))
            }
        }
        self.fill(.topMemory, of: menu) { submenu in
            for process in memory {
                submenu.addItem(self.row(process.name, self.memoryText(process.memoryBytes)))
            }
        }
    }

    private static func calendarItems(
        calendar: DockCalendarSnapshot,
        now: Date,
        requestAccess: (@MainActor () -> Void)?)
        -> [NSMenuItem]
    {
        var items: [NSMenuItem] = [.sectionHeader(title: self.text("dock_widget_menu_calendar"))]
        switch calendar.access {
        case .granted:
            let upcoming = calendar.events.filter { $0.end > now }
            if upcoming.isEmpty {
                items.append(self.row(
                    text("dock_widget_strip_no_events"),
                    text("dock_widget_strip_today_or_tomorrow")))
            }
            for event in upcoming.prefix(4) {
                let isToday = Calendar.current.isDate(event.start, inSameDayAs: now) || event.start < now
                // The same words as the widget: "Until 8:00 PM" for one in progress.
                let time = DockCalendarFormatting.timeRange(for: event, now: now)
                items.append(self.row(
                    event.title,
                    isToday ? time : DockWidgetText.format("dock_widget_menu_tomorrow_time", time)))
            }
            if upcoming.count > 4 {
                items.append(self.row(
                    DockWidgetText.format("dock_widget_menu_more_events", upcoming.count - 4),
                    "",
                    isDetail: true))
            }
        case .notDetermined:
            items.append(DockMenuItem(title: text("dock_widget_menu_allow_calendar")) {
                requestAccess?()
            })
        case .denied:
            items.append(self.row(text("dock_widget_menu_calendar_off"), ""))
            items.append(DockMenuItem(title: text("dock_widget_menu_open_privacy")) {
                let settings = "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
                if let url = URL(string: settings) {
                    NSWorkspace.shared.open(url)
                }
            })
        case .unavailable:
            items.append(self.row(text("dock_widget_menu_calendar_unavailable"), ""))
        }
        items.append(DockMenuItem(title: text("dock_widget_menu_open_calendar")) {
            let url = URL(fileURLWithPath: "/System/Applications/Calendar.app")
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        })
        items.append(.separator())
        return self.tagged(items, .calendar)
    }

    // MARK: - Building blocks

    private static func tagged(_ items: [NSMenuItem], _ section: Section) -> [NSMenuItem] {
        for item in items {
            item.tag = section.rawValue
        }
        return items
    }

    /// Swaps the items tagged `section` for `items`, where the old ones were, or at `fallbackIndex` when the
    /// section was empty.
    private static func replace(
        _ section: Section,
        in menu: NSMenu,
        with items: [NSMenuItem],
        fallbackIndex: (NSMenu) -> Int)
    {
        var index: Int?
        for (position, item) in menu.items.enumerated().reversed() where item.tag == section.rawValue {
            menu.removeItem(at: position)
            index = position
        }
        let start = min(menu.numberOfItems, max(0, index ?? fallbackIndex(menu)))
        for (offset, item) in items.enumerated() {
            menu.insertItem(item, at: start + offset)
        }
    }

    /// An item that opens a submenu of read-only rows, filled by ``fill(_:of:build:)``.
    private static func sectionSubmenu(_ title: String, section: Section) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        item.submenu = submenu
        item.tag = section.rawValue
        return item
    }

    /// Refills a section's submenu in place, so an open submenu stays open with its new rows.
    private static func fill(_ section: Section, of menu: NSMenu, build: (NSMenu) -> Void) {
        guard let submenu = menu.items.first(where: { $0.tag == section.rawValue })?.submenu else { return }
        submenu.removeAllItems()
        build(submenu)
        self.layOutReadOnlyItems(in: submenu)
    }

    /// A label with its value right-aligned in a second column. Detail rows (processes) are quieter.
    private static func row(_ label: String, _ value: String, isDetail: Bool = false) -> NSMenuItem {
        SystemStatsReadOnlyItem(.row(SystemStatsMenuRow(label: label, value: value, isDetail: isDetail)))
    }

    /// A full-width line of text, wrapped so a sentence does not stretch the menu.
    private static func note(_ text: String, isDetail: Bool = false) -> NSMenuItem {
        SystemStatsReadOnlyItem(.note(self.wrapped(text), isDetail: isDetail))
    }

    /// Gives every read-only item in one menu its view, with the rows sharing one value column.
    private static func layOutReadOnlyItems(in menu: NSMenu) {
        let items = menu.items.compactMap { $0 as? SystemStatsReadOnlyItem }
        let layout = SystemStatsRowLayout(rows: items.compactMap(\.row))
        for item in items {
            item.view = switch item.content {
            case let .row(row): SystemStatsReadOnlyView(row: row, layout: layout)
            case let .note(text, isDetail): SystemStatsReadOnlyView(note: text, isDetail: isDetail)
            }
        }
    }

    /// Breaks text into lines of about `width` characters at word boundaries.
    static func wrapped(_ text: String, width: Int = 46) -> String {
        var lines: [String] = []
        var current = ""
        for word in text.split(separator: " ") {
            if !current.isEmpty, current.count + 1 + word.count > width {
                lines.append(current)
                current = String(word)
            } else {
                current = current.isEmpty ? String(word) : current + " " + word
            }
        }
        if !current.isEmpty {
            lines.append(current)
        }
        return lines.joined(separator: "\n")
    }

    private static func memoryText(_ bytes: UInt64) -> String {
        let megabytes = Double(bytes) / 1_048_576
        return megabytes >= 1024 ? SystemStatsFormatting.gigabytes(bytes) : String(format: "%.0f MB", megabytes)
    }

    private static func pressureText(_ pressure: SystemMemoryPressure) -> String {
        let key = switch pressure {
        case .normal: "dock_widget_menu_pressure_normal"
        case .warning: "dock_widget_menu_pressure_elevated"
        case .critical: "dock_widget_menu_pressure_critical"
        }
        return self.text(key)
    }

    private static func thermalText(_ state: ProcessInfo.ThermalState) -> String {
        let key = switch state {
        case .nominal: "dock_widget_menu_thermal_nominal"
        case .fair: "dock_widget_menu_thermal_fair"
        case .serious: "dock_widget_menu_thermal_serious"
        case .critical: "dock_widget_menu_thermal_critical"
        @unknown default: "dock_widget_menu_thermal_unknown"
        }
        return self.text(key)
    }

    private static func text(_ key: String) -> String {
        DockWidgetText.string(key)
    }
}

/// Lets a background reply reach a menu without keeping a closed one alive.
private final class WeakMenu: @unchecked Sendable {
    weak var menu: NSMenu?

    init(_ menu: NSMenu) {
        self.menu = menu
    }
}

/// One read-only row: a label, and a value shown right-aligned in the menu's value column.
struct SystemStatsMenuRow: Equatable {
    var label: String
    var value: String
    var isDetail = false
}

/// The columns shared by the rows of one menu. The value column is as wide as the widest value shown, the label
/// column as wide as the widest label, each within a maximum; text that does not fit is cut short with an
/// ellipsis, so a label never runs into its value.
struct SystemStatsRowLayout: Equatable {
    static let maximumLabelWidth: CGFloat = 180
    static let maximumValueWidth: CGFloat = 200
    /// The widest any row gets; a row without a value may use all of it.
    static var maximumRowWidth: CGFloat {
        self.maximumLabelWidth + self.gap + self.maximumValueWidth
    }
    /// The least space between the end of a label and the start of the widest value.
    static let gap: CGFloat = 16
    /// How far AppKit insets a menu item at indentation level 1; detail rows start this much further right.
    static let detailIndent: CGFloat = 12

    /// Where the label column ends, measured from where an unindented row's text starts.
    let labelColumn: CGFloat
    let valueWidth: CGFloat

    /// The narrowest a row can be: from where an unindented row's text starts to where the widest value ends.
    var rowWidth: CGFloat {
        self.labelColumn + Self.gap + self.valueWidth
    }

    init(rows: [SystemStatsMenuRow]) {
        let withValues = rows.filter { !$0.value.isEmpty }
        let labels = withValues.map { Self.width(of: $0.label, Self.labelAttributes(isDetail: $0.isDetail))
            + Self.indent($0) }
        let values = withValues.map { Self.width(of: $0.value, Self.valueAttributes(isDetail: $0.isDetail)) }
        self.labelColumn = min(labels.max() ?? 0, Self.maximumLabelWidth)
        self.valueWidth = min(values.max() ?? 0, Self.maximumValueWidth)
    }

    /// The label as shown: whole when it fits, otherwise shortened with an ellipsis. A row without a value may
    /// use the value column too.
    func label(for row: SystemStatsMenuRow) -> String {
        let available = row.value.isEmpty
            ? max(self.rowWidth, Self.maximumRowWidth) - Self.indent(row)
            : self.labelColumn - Self.indent(row)
        return Self.fitted(row.label, attributes: Self.labelAttributes(isDetail: row.isDetail), width: available)
    }

    func value(for row: SystemStatsMenuRow) -> String {
        Self.fitted(row.value, attributes: Self.valueAttributes(isDetail: row.isDetail), width: self.valueWidth)
    }

    static func labelAttributes(isDetail: Bool) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.menuFont(ofSize: 0),
            .foregroundColor: isDetail ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ]
    }

    static func valueAttributes(isDetail: Bool) -> [NSAttributedString.Key: Any] {
        [
            .font: NSFont.monospacedDigitSystemFont(
                ofSize: NSFont.menuFont(ofSize: 0).pointSize,
                weight: isDetail ? .regular : .medium),
            .foregroundColor: isDetail ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ]
    }

    static func width(of text: String, _ attributes: [NSAttributedString.Key: Any]) -> CGFloat {
        ceil(NSAttributedString(string: text, attributes: attributes).size().width)
    }

    /// The longest start of `text` that, with an ellipsis, fits in `width`.
    static func fitted(_ text: String, attributes: [NSAttributedString.Key: Any], width: CGFloat) -> String {
        guard self.width(of: text, attributes) > width else { return text }
        let characters = Array(text)
        func shortened(_ count: Int) -> String {
            String(characters.prefix(count)).trimmingCharacters(in: .whitespaces) + "…"
        }
        var low = 0
        var high = characters.count - 1
        while low < high {
            let middle = (low + high + 1) / 2
            if self.width(of: shortened(middle), attributes) <= width {
                low = middle
            } else {
                high = middle - 1
            }
        }
        return shortened(low)
    }

    private static func indent(_ row: SystemStatsMenuRow) -> CGFloat {
        row.isDetail ? self.detailIndent : 0
    }
}

/// A read-only line in the menu. It is disabled so it never highlights and can never be chosen (Escape after
/// hovering it does not count as a choice), and it draws through its own view because AppKit dims the title of a
/// disabled item, even an attributed one.
final class SystemStatsReadOnlyItem: NSMenuItem {
    enum Content: Equatable {
        case row(SystemStatsMenuRow)
        case note(String, isDetail: Bool)
    }

    let content: Content

    init(_ content: Content) {
        self.content = content
        let title = switch content {
        case let .row(row): row.value.isEmpty ? row.label : "\(row.label)\t\(row.value)"
        case let .note(text, _): text
        }
        super.init(title: title, action: nil, keyEquivalent: "")
        self.isEnabled = false
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    var row: SystemStatsMenuRow? {
        if case let .row(row) = self.content { return row }
        return nil
    }
}

/// Draws a read-only item's text at full contrast, lined up with the menu's own items: the label where an item's
/// title starts, the value right-aligned at the menu's trailing edge, where submenu arrows sit.
final class SystemStatsReadOnlyView: NSView {
    /// Where a standard menu item's text starts, less the text field's own padding (macOS 26 and later).
    static let horizontalInset: CGFloat = 14
    /// A standard menu item's height.
    static let rowHeight: CGFloat = 24
    /// What a label text field adds around its text, both sides together.
    private static let textPadding: CGFloat = 4

    let textField: FullTextLabel
    let valueField: NSTextField?

    convenience init(row: SystemStatsMenuRow, layout: SystemStatsRowLayout) {
        let shown = layout.label(for: row)
        let indent = row.isDetail ? SystemStatsRowLayout.detailIndent : 0
        let label = NSAttributedString(string: shown, attributes: SystemStatsRowLayout.labelAttributes(isDetail: row.isDetail))
        let value = row.value.isEmpty
            ? nil
            : NSAttributedString(
                string: layout.value(for: row),
                attributes: SystemStatsRowLayout.valueAttributes(isDetail: row.isDetail))
        self.init(
            text: label,
            value: value,
            indent: indent,
            // Every row with a value is as wide as the widest, so the values share one column.
            contentWidth: value == nil ? nil : layout.rowWidth - indent + Self.textPadding,
            // A shortened label is shown whole in the tooltip and read whole by VoiceOver.
            toolTip: shown == row.label ? nil : row.label,
            accessibilityText: row.label)
    }

    convenience init(note: String, isDetail: Bool) {
        let size = NSFont.menuFont(ofSize: 0).pointSize
        let text = NSAttributedString(string: note, attributes: [
            .font: NSFont.menuFont(ofSize: isDetail ? size - 1 : size),
            .foregroundColor: isDetail ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ])
        self.init(text: text, value: nil, indent: 0, contentWidth: nil, toolTip: nil, accessibilityText: note)
    }

    private init(
        text: NSAttributedString,
        value: NSAttributedString?,
        indent: CGFloat,
        contentWidth: CGFloat?,
        toolTip: String?,
        accessibilityText: String)
    {
        self.textField = FullTextLabel(labelWithAttributedString: text)
        // Notes carry their own line breaks; a row's label is a single line, already shortened to fit.
        self.textField.maximumNumberOfLines = 0
        self.textField.fullText = accessibilityText
        self.valueField = value.map { NSTextField(labelWithAttributedString: $0) }

        let textSize = self.textField.fittingSize
        let valueSize = self.valueField?.fittingSize ?? .zero
        let height = max(Self.rowHeight, textSize.height + Self.rowHeight - Self.singleLineHeight)
        let leading = Self.horizontalInset + indent
        let width = leading + max(contentWidth ?? 0, ceil(textSize.width)) + Self.horizontalInset
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: height))
        // The menu widens its views to its own width; the value keeps to the trailing edge.
        self.autoresizingMask = [.width]

        self.textField.frame = NSRect(
            x: leading,
            y: ((height - textSize.height) / 2).rounded(),
            width: ceil(textSize.width),
            height: textSize.height)
        self.addSubview(self.textField)
        if let valueField {
            valueField.alignment = .right
            valueField.frame = NSRect(
                x: width - Self.horizontalInset - ceil(valueSize.width),
                y: ((height - valueSize.height) / 2).rounded(),
                width: ceil(valueSize.width),
                height: valueSize.height)
            valueField.autoresizingMask = [.minXMargin]
            self.addSubview(valueField)
        }
        self.toolTip = toolTip
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private static var singleLineHeight: CGFloat {
        NSTextField(labelWithString: "Xg").fittingSize.height
    }
}

/// A label that reads its whole text to VoiceOver even when the visible text is cut short.
final class FullTextLabel: NSTextField {
    var fullText = ""

    override func accessibilityValue() -> String? {
        self.fullText
    }
}
