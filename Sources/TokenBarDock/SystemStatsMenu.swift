import AppKit

/// Builds the detail menu shown when the system stats panel is clicked: the readings behind each
/// number, plus the processes using the most CPU and memory.
@MainActor
public enum SystemStatsMenu {

    public static func make(
        snapshot: SystemStatsSnapshot,
        processes: [SystemProcessUsage] = SystemProcessSampler.sample(),
        unit: SystemTemperatureUnit = .current(),
        calendar: DockCalendarSnapshot? = nil,
        now: Date = Date(),
        requestCalendarAccess: (@MainActor () -> Void)? = nil,
        advice: CapacityAdvice? = nil,
        showCapacityDetails: (@MainActor () -> Void)? = nil)
        -> NSMenu
    {
        let menu = NSMenu()
        // Read-only rows are disabled so they never highlight or get chosen; commands stay enabled.
        menu.autoenablesItems = false

        // The menu must fit on screen above the Dock, so each reading gets one row here and the
        // long lists (top processes, breakdowns) live in submenus.
        if let calendar {
            self.addCalendarSection(to: menu, calendar: calendar, now: now, requestAccess: requestCalendarAccess)
            menu.addItem(.separator())
        }

        if let advice {
            menu.addItem(.sectionHeader(title: "Is This Mac Enough?"))
            menu.addItem(self.note(advice.summary))
            // With recording off and nothing to judge from, the summary already says all there is.
            if !advice.hasNoAdviceWhileOff {
                if advice.memory.verdict != .collecting {
                    menu.addItem(self.note("Memory: \(advice.memory.headline)", isDetail: true))
                    menu.addItem(self.note("Disk: \(advice.disk.headline)", isDetail: true))
                } else {
                    for line in advice.memory.details {
                        menu.addItem(self.note(line, isDetail: true))
                    }
                }
            }
            if let showCapacityDetails {
                let title = advice.hasNoAdviceWhileOff
                    ? "Turn On Recording in Settings…"
                    : "See the Evidence in Settings…"
                menu.addItem(DockMenuItem(title: title) {
                    showCapacityDetails()
                })
            }
            menu.addItem(.separator())
        }

        menu.addItem(.sectionHeader(title: "System"))
        menu.addItem(self.row("CPU", snapshot.cpuUsage.map { "\(Int($0.rounded()))%" } ?? "measuring…"))
        if let gpu = snapshot.gpuUsage {
            menu.addItem(self.row("GPU", "\(Int(gpu.rounded()))%"))
        }
        if let used = snapshot.memoryUsedBytes, let usage = snapshot.memoryUsage {
            menu.addItem(self.row(
                "Memory",
                "\(SystemStatsFormatting.gigabytes(used)) of "
                    + "\(SystemStatsFormatting.gigabytes(snapshot.memoryTotalBytes)) (\(Int(usage.rounded()))%)"))
        } else {
            menu.addItem(self.row("Memory", "unavailable"))
        }
        menu.addItem(self.row("Memory pressure", self.pressureText(snapshot.memoryPressure)))
        if let hottest = snapshot.temperature {
            menu.addItem(self.row("Temperature", SystemStatsFormatting.temperature(hottest, unit: unit)))
        } else {
            menu.addItem(self.row("Temperature", "unavailable"))
        }
        if let down = snapshot.networkDownRate, let up = snapshot.networkUpRate {
            menu.addItem(self.row(
                "Network",
                "↓ \(SystemStatsFormatting.rate(down))  ↑ \(SystemStatsFormatting.rate(up))"))
        }
        if let battery = snapshot.battery {
            menu.addItem(self.row(
                "Battery",
                "\(Int(battery.percent.rounded()))% · \(SystemStatsFormatting.batteryStatus(battery))"))
        }
        if let total = snapshot.diskTotalBytes, let available = snapshot.diskAvailableBytes {
            menu.addItem(self.row(
                "Disk free",
                "\(SystemStatsFormatting.gigabytes(available)) of \(SystemStatsFormatting.gigabytes(total))"))
        }

        menu.addItem(.separator())
        // Full names are looked up only for the rows shown.
        let top = SystemProcessSampler.topLists(processes, limit: 8, minimumCPU: 0.1)
        menu.addItem(self.submenu("Top Processes by CPU") { submenu in
            for process in top.cpu {
                submenu.addItem(self.row(process.name, String(format: "%.1f%%", process.cpuPercent)))
            }
        })
        menu.addItem(self.submenu("Top Processes by Memory") { submenu in
            for process in top.memory {
                submenu.addItem(self.row(process.name, self.memoryText(process.memoryBytes)))
            }
        })
        menu.addItem(self.submenu("More Readings") { submenu in
            if let user = snapshot.cpuUser, let system = snapshot.cpuSystem {
                submenu.addItem(self.row("CPU user", "\(Int(user.rounded()))%"))
                submenu.addItem(self.row("CPU system", "\(Int(system.rounded()))%"))
            }
            if let app = snapshot.memoryAppBytes {
                submenu.addItem(self.row("Memory: apps", SystemStatsFormatting.gigabytes(app)))
            }
            if let wired = snapshot.memoryWiredBytes {
                submenu.addItem(self.row("Memory: wired", SystemStatsFormatting.gigabytes(wired)))
            }
            if let compressed = snapshot.memoryCompressedBytes {
                submenu.addItem(self.row("Memory: compressed", SystemStatsFormatting.gigabytes(compressed)))
            }
            if let swap = snapshot.swapUsedBytes {
                submenu.addItem(self.row("Swap used", SystemStatsFormatting.gigabytes(swap)))
            }
            if let average = snapshot.averageTemperature {
                submenu.addItem(self.row("Chip average", SystemStatsFormatting.temperature(average, unit: unit)))
            }
            if let battery = snapshot.batteryTemperature {
                submenu.addItem(self.row("Battery temperature", SystemStatsFormatting.temperature(battery, unit: unit)))
            }
            submenu.addItem(self.row("Thermal state", self.thermalText(snapshot.thermalState)))
            if let volume = snapshot.outputVolume {
                submenu.addItem(self.row(
                    "Volume",
                    snapshot.isOutputMuted ? "Muted" : "\(Int((volume * 100).rounded()))%"))
            }
            if snapshot.uptime > 0 {
                submenu.addItem(self.row("Uptime", SystemStatsFormatting.uptime(snapshot.uptime)))
            }
        })

        menu.addItem(.separator())
        menu.addItem(DockMenuItem(title: "Open Activity Monitor") {
            let url = URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app")
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        })
        self.layOutReadOnlyItems(in: menu)
        return menu
    }

    /// An item that opens a submenu of read-only rows.
    private static func submenu(_ title: String, build: (NSMenu) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        build(submenu)
        self.layOutReadOnlyItems(in: submenu)
        item.submenu = submenu
        return item
    }

    private static func addCalendarSection(
        to menu: NSMenu,
        calendar: DockCalendarSnapshot,
        now: Date,
        requestAccess: (@MainActor () -> Void)?)
    {
        menu.addItem(.sectionHeader(title: "Calendar"))
        switch calendar.access {
        case .granted:
            let upcoming = calendar.events.filter { $0.end > now }
            if upcoming.isEmpty {
                menu.addItem(self.row("No more events", "through tomorrow"))
            }
            for event in upcoming.prefix(4) {
                let isToday = Calendar.current.isDate(event.start, inSameDayAs: now) || event.start < now
                let time = DockCalendarFormatting.timeRange(for: event)
                menu.addItem(self.row(event.title, isToday ? time : "Tomorrow, \(time)"))
            }
            if upcoming.count > 4 {
                menu.addItem(self.row("\(upcoming.count - 4) more", "", isDetail: true))
            }
        case .notDetermined:
            menu.addItem(DockMenuItem(title: "Allow Calendar Access…") {
                requestAccess?()
            })
        case .denied:
            menu.addItem(self.row("Calendar access is off", ""))
            menu.addItem(DockMenuItem(title: "Open Privacy Settings…") {
                let settings = "x-apple.systempreferences:com.apple.preference.security?Privacy_Calendars"
                if let url = URL(string: settings) {
                    NSWorkspace.shared.open(url)
                }
            })
        case .unavailable:
            menu.addItem(self.row("Calendar is unavailable in this build", ""))
        }
        menu.addItem(DockMenuItem(title: "Open Calendar") {
            let url = URL(fileURLWithPath: "/System/Applications/Calendar.app")
            NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
        })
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
        switch pressure {
        case .normal: "Normal"
        case .warning: "Elevated"
        case .critical: "Critical"
        }
    }

    private static func thermalText(_ state: ProcessInfo.ThermalState) -> String {
        switch state {
        case .nominal: "Nominal"
        case .fair: "Fair"
        case .serious: "Serious"
        case .critical: "Critical"
        @unknown default: "Unknown"
        }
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
