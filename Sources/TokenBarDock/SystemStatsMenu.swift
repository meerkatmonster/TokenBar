import AppKit

/// Builds the detail menu shown when the system stats panel is clicked: the readings behind each
/// number, plus the processes using the most CPU and memory.
@MainActor
public enum SystemStatsMenu {
    private static let valueColumn: CGFloat = 250
    /// How far AppKit insets a menu item at indentation level 1.
    private static let detailIndent: CGFloat = 12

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
        // Rows are read-only; leaving them enabled keeps the text at full contrast.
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
        return menu
    }

    /// An item that opens a submenu of read-only rows.
    private static func submenu(_ title: String, build: (NSMenu) -> Void) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: title)
        submenu.autoenablesItems = false
        build(submenu)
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
        let paragraph = NSMutableParagraphStyle()
        // Indented rows start further right, so their tab stop moves left to keep one value column.
        let column = self.valueColumn - (isDetail ? self.detailIndent : 0)
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: column)]
        paragraph.lineBreakMode = .byTruncatingMiddle
        let size = NSFont.menuFont(ofSize: 0).pointSize
        let labelColor: NSColor = isDetail ? .secondaryLabelColor : .labelColor
        let text = NSMutableAttributedString(
            string: self.truncated(label),
            attributes: [.font: NSFont.menuFont(ofSize: size), .foregroundColor: labelColor])
        text.append(NSAttributedString(string: "\t\(value)", attributes: [
            .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: isDetail ? .regular : .medium),
            .foregroundColor: labelColor,
        ]))
        text.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))

        let item = NSMenuItem(title: "\(label) \(value)", action: nil, keyEquivalent: "")
        item.attributedTitle = text
        item.indentationLevel = isDetail ? 1 : 0
        return item
    }

    /// A full-width line of text, wrapped so a sentence does not stretch the menu.
    private static func note(_ text: String, isDetail: Bool = false) -> NSMenuItem {
        let item = NSMenuItem(title: self.wrapped(text), action: nil, keyEquivalent: "")
        let size = NSFont.menuFont(ofSize: 0).pointSize
        item.attributedTitle = NSAttributedString(string: self.wrapped(text), attributes: [
            .font: NSFont.menuFont(ofSize: isDetail ? size - 1 : size),
            .foregroundColor: isDetail ? NSColor.secondaryLabelColor : NSColor.labelColor,
        ])
        return item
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

    /// Keeps a long process name from running into the value column.
    private static func truncated(_ name: String, limit: Int = 26) -> String {
        name.count > limit ? name.prefix(limit - 1) + "…" : name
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
