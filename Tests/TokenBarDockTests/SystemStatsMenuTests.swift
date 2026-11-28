import AppKit
import Foundation
import Testing
@testable import TokenBarDock

@MainActor
struct SystemStatsMenuTests {
    private static let gigabyte: UInt64 = 1_073_741_824
    /// Label text fields keep 2 pt of padding on each side, so the text gap is 4 pt wider than the frame gap.
    private static let framePadding: CGFloat = 4

    private static func width(_ text: String, value: Bool = false, isDetail: Bool = false) -> CGFloat {
        SystemStatsRowLayout.width(
            of: text,
            value
                ? SystemStatsRowLayout.valueAttributes(isDetail: isDetail)
                : SystemStatsRowLayout.labelAttributes(isDetail: isDetail))
    }

    /// A menu with every kind of item: calendar rows, capacity notes, readings, submenus, and commands.
    private static func fullMenu(eventTitle: String = "Quarterly Planning Review") -> NSMenu {
        let now = Date()
        let tomorrow = now.addingTimeInterval(26 * 3600)
        let calendar = DockCalendarSnapshot(access: .granted, events: [
            DockCalendarEvent(title: eventTitle, start: tomorrow, end: tomorrow.addingTimeInterval(15 * 60)),
        ])
        let advice = CapacityAdvisor.advise(history: CapacityHistory(), now: now)
        return SystemStatsMenu.make(
            snapshot: SystemStatsSnapshot(
                cpuUsage: 26,
                memoryUsedBytes: 18 * Self.gigabyte,
                memoryTotalBytes: 24 * Self.gigabyte,
                temperature: 43),
            processes: [SystemProcessUsage(name: "Xcode", cpuPercent: 55.5, memoryBytes: 3 * Self.gigabyte)],
            unit: .celsius,
            calendar: calendar,
            now: now,
            advice: advice,
            showCapacityDetails: {})
    }

    @Test
    func `a long label is cut short with an ellipsis and leaves a gap before its value`() {
        let row = SystemStatsMenuRow(
            label: "Quarterly Planning Review with the Platform, Infrastructure and Release Engineering Teams",
            value: "Tomorrow, 5:00 – 5:15 PM")
        let layout = SystemStatsRowLayout(rows: [row])
        let shown = layout.label(for: row)

        #expect(shown.hasSuffix("…"))
        #expect(shown.hasPrefix("Quarterly Planning Review"))
        #expect(layout.labelColumn == SystemStatsRowLayout.maximumLabelWidth)
        // The label ends inside its column, and the value starts a full gap after that column.
        #expect(Self.width(shown) <= layout.labelColumn)
        let valueStart = layout.rowWidth - Self.width(layout.value(for: row), value: true)
        #expect(valueStart - layout.labelColumn >= SystemStatsRowLayout.gap)
    }

    @Test
    func `a label that fits is never shortened, even beside a wide value`() {
        let row = SystemStatsMenuRow(label: "Quarterly Planning Review", value: "Tomorrow, 5:00 – 5:15 PM")
        let layout = SystemStatsRowLayout(rows: [row])
        #expect(layout.label(for: row) == "Quarterly Planning Review")
        #expect(layout.value(for: row) == "Tomorrow, 5:00 – 5:15 PM")
        let valueStart = layout.rowWidth - Self.width("Tomorrow, 5:00 – 5:15 PM", value: true)
        #expect(valueStart - Self.width("Quarterly Planning Review") >= SystemStatsRowLayout.gap)
    }

    @Test
    func `the value column is as wide as the widest value shown, up to a maximum`() {
        let rows = [
            SystemStatsMenuRow(label: "CPU", value: "26%"),
            SystemStatsMenuRow(label: "Memory", value: "18 GB of 24 GB (75%)"),
        ]
        let layout = SystemStatsRowLayout(rows: rows)
        #expect(layout.valueWidth == Self.width("18 GB of 24 GB (75%)", value: true))
        #expect(layout.labelColumn == Self.width("Memory"))

        let huge = SystemStatsMenuRow(label: "Note", value: String(repeating: "9 GB of 99 GB ", count: 6))
        let capped = SystemStatsRowLayout(rows: rows + [huge])
        #expect(capped.valueWidth == SystemStatsRowLayout.maximumValueWidth)
        #expect(capped.value(for: huge).hasSuffix("…"))
        #expect(Self.width(capped.value(for: huge), value: true) <= capped.valueWidth)
    }

    @Test
    func `indented rows share the value column and lose the indent from their label space`() throws {
        let plain = SystemStatsMenuRow(label: "Memory", value: "18 GB")
        let detail = SystemStatsMenuRow(
            label: "com.apple.WebKit.WebContent.Helper (Renderer)",
            value: "9.5%",
            isDetail: true)
        let layout = SystemStatsRowLayout(rows: [plain, detail])

        let detailLabel = layout.label(for: detail)
        #expect(detailLabel.hasSuffix("…"))
        #expect(Self.width(detailLabel, isDetail: true) + SystemStatsRowLayout.detailIndent <= layout.labelColumn)

        let plainView = SystemStatsReadOnlyView(row: plain, layout: layout)
        let detailView = SystemStatsReadOnlyView(row: detail, layout: layout)
        #expect(plainView.frame.width == detailView.frame.width)
        let plainValue = try #require(plainView.valueField)
        let detailValue = try #require(detailView.valueField)
        #expect(plainValue.frame.maxX == detailValue.frame.maxX)
        #expect(detailView.textField.frame.minX - plainView.textField.frame.minX == SystemStatsRowLayout.detailIndent)
        // Both labels end at least a full gap before the widest value would start.
        for view in [plainView, detailView] {
            let widestValueStart = view.frame.width - SystemStatsReadOnlyView.horizontalInset - layout.valueWidth
            #expect(widestValueStart - view.textField.frame.maxX >= SystemStatsRowLayout.gap - Self.framePadding)
        }
    }

    @Test
    func `a widened menu keeps values at its trailing edge`() throws {
        let row = SystemStatsMenuRow(label: "CPU", value: "26%")
        let view = SystemStatsReadOnlyView(row: row, layout: SystemStatsRowLayout(rows: [row]))
        let value = try #require(view.valueField)
        let trailing = view.frame.width - value.frame.maxX
        view.setFrameSize(NSSize(width: view.frame.width + 60, height: view.frame.height))
        #expect(view.frame.width - value.frame.maxX == trailing)
        #expect(view.textField.frame.minX == SystemStatsReadOnlyView.horizontalInset)
    }

    @Test
    func `a row without a value may use the whole row`() {
        let row = SystemStatsMenuRow(label: "Calendar is unavailable in this build", value: "")
        let layout = SystemStatsRowLayout(rows: [SystemStatsMenuRow(label: "CPU", value: "26%"), row])
        #expect(layout.label(for: row) == "Calendar is unavailable in this build")
        #expect(SystemStatsReadOnlyView(row: row, layout: layout).valueField == nil)
    }

    @Test
    func `read-only rows can never be highlighted or chosen while commands stay clickable`() throws {
        let menu = Self.fullMenu()
        #expect(!menu.autoenablesItems)

        let readOnly = menu.items.compactMap { $0 as? SystemStatsReadOnlyItem }
        // Calendar event, capacity note, and the system readings.
        #expect(readOnly.count >= 6)
        for item in readOnly {
            #expect(!item.isEnabled, "\(item.title) should be inert")
            #expect(item.action == nil)
            #expect(item.view is SystemStatsReadOnlyView, "\(item.title) needs its own view to keep full contrast")
        }

        let commands = [
            "Open Calendar",
            "See the Evidence in Settings…",
            "Top Processes by CPU",
            "Top Processes by Memory",
            "More Readings",
            "Open Activity Monitor",
        ]
        for title in commands {
            let item = try #require(menu.items.first { $0.title == title }, "missing \(title)")
            #expect(!(item is SystemStatsReadOnlyItem))
            #expect(item.isEnabled, "\(title) must stay clickable")
            #expect(item.view == nil)
            #expect(item.submenu != nil || (item.action != nil && item.target != nil))
        }

        let byCPU = try #require(menu.items.first { $0.title == "Top Processes by CPU" }?.submenu)
        #expect(!byCPU.autoenablesItems)
        #expect(byCPU.items.allSatisfy { $0 is SystemStatsReadOnlyItem && !$0.isEnabled && $0.view != nil })
    }

    @Test
    func `read-only rows draw at full contrast with the label clear of the value`() throws {
        let menu = Self.fullMenu(eventTitle: "Quarterly Planning Review with the Platform and Release Engineering Teams")
        let event = try #require(menu.items.first { $0.title.hasPrefix("Quarterly Planning Review") })
        let view = try #require(event.view as? SystemStatsReadOnlyView)
        let label = view.textField.stringValue
        let value = try #require(view.valueField)
        #expect(label.hasSuffix("…"))
        #expect(value.stringValue.hasPrefix("Tomorrow, "))
        #expect(value.frame.minX - view.textField.frame.maxX >= SystemStatsRowLayout.gap - Self.framePadding)
        // The whole title stays available on hover and to VoiceOver.
        #expect(view.toolTip == "Quarterly Planning Review with the Platform and Release Engineering Teams")
        #expect(view.textField.accessibilityValue() == "Quarterly Planning Review with the Platform and Release Engineering Teams")

        for field in [view.textField, value] {
            let color = field.attributedStringValue.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor
            #expect(color == .labelColor)
        }
        #expect(view.frame.height == SystemStatsReadOnlyView.rowHeight)
    }
}
