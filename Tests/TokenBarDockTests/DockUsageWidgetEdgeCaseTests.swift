import AppKit
import Testing
@testable import TokenBarDock

struct DockUsageEdgeCaseTests {
    @MainActor
    @Test(arguments: 1...6, [DockEdge.bottom, .left, .right])
    func `reported omissions reach the tooltip and accessibility value`(tiles: Int, edge: DockEdge) {
        let now = Date(timeIntervalSinceReferenceDate: 800_000_000)
        let metrics = DockPanelMetrics(tileSize: 48)
        let length = metrics.length(tiles: tiles)
        let size = edge.isHorizontal ? CGSize(width: length, height: 66) : CGSize(width: 66, height: length)
        let view = DockUsageContentView(frame: CGRect(origin: .zero, size: size))
        view.now = { now }
        view.metrics = metrics
        view.edge = edge
        func provider(
            _ id: String,
            _ name: String,
            session: DockUsageWindow? = nil,
            weekly: DockUsageWindow? = nil) -> DockProviderUsage
        {
            DockProviderUsage(id: id, name: name, tint: .systemTeal, session: session, weekly: weekly, updatedAt: now)
        }
        let claude = provider("claude", "Claude", weekly: DockUsageWindow(percentLeft: 72))
        let other = provider("example", "Example", session: DockUsageWindow(percentLeft: 21))
        let otherWeeklyOnly = provider("other", "Other", weekly: DockUsageWindow(percentLeft: 72))
        view.snapshot = DockPanelSnapshot(providers: [claude, other, otherWeeklyOnly])
        #expect(view.isCompact == (tiles == 1))
        let description = view.toolTipText(for: .usage)
        #expect(description.contains(
            "Claude isn't reporting a session (5-hour) limit right now; weekly limits still apply."))
        #expect(description.contains("Example isn't reporting a weekly limit right now; session limits still apply."))
        #expect(description.contains("Other isn't reporting a session limit right now; weekly limits still apply."))
        #expect(view.accessibilityValue() as? String == description)

        var failed = claude
        failed.isStale = true
        view.snapshot = DockPanelSnapshot(providers: [failed])
        #expect(view.toolTipText(for: .usage)
            == "Claude: weekly 72% left. Couldn't refresh. Showing figures from just now.")
        #expect(view.accessibilityValue() as? String == view.toolTipText(for: .usage))
    }

    @MainActor
    @Test(arguments: [true, false])
    func `the usage tooltip distinguishes zero from missing and clamps quota extremes`(showsUsed: Bool) {
        let view = DockUsageContentView(frame: CGRect(x: 0, y: 0, width: 72, height: 72))
        view.snapshot = DockPanelSnapshot(providers: [
            DockProviderUsage(id: "zero", name: "Zero", tint: .systemBlue, session: DockUsageWindow(percentLeft: 0)),
            DockProviderUsage(
                id: "range",
                name: "Range",
                tint: .systemBlue,
                session: DockUsageWindow(percentLeft: -0.01),
                weekly: DockUsageWindow(percentLeft: 100.01)),
            DockProviderUsage(id: "missing", name: "Missing", tint: .systemBlue),
        ], showsUsed: showsUsed)
        let zero = showsUsed ? "100% used" : "0% left"
        let full = showsUsed ? "0% used" : "100% left"
        // One icon shows two of the three providers, and says where the third is.
        let expected = "Zero: session \(zero)\nRange: session \(zero), weekly \(full)\nMissing: no data\n"
            + "1 more provider in the usage menu"
        #expect(view.toolTip == expected)
        #expect(view.accessibilityValue() as? String == expected)
    }

    // QA: demonstrates defect
    @MainActor
    @Test
    func `the accessible usage value distinguishes stale numbers from fresh ones`() {
        let view = DockUsageContentView(frame: .zero)
        var provider = DockProviderUsage(
            id: "test", name: "Example", tint: .systemBlue, session: DockUsageWindow(percentLeft: 40))
        view.snapshot = DockPanelSnapshot(providers: [provider])
        let fresh = view.accessibilityValue() as? String
        provider.isStale = true
        view.snapshot = DockPanelSnapshot(providers: [provider])
        let stale = view.accessibilityValue() as? String
        #expect(stale?.contains("40% left") == true)
        #expect(stale != fresh)
    }

    // QA: demonstrates defect
    @Test
    func `a reset in the past is not described as an upcoming countdown`() {
        let now = Date(timeIntervalSince1970: 1_780_000_000)
        let snapshot = DockPanelSnapshot(providers: [DockProviderUsage(
            id: "test",
            name: "Example",
            tint: .systemBlue,
            session: DockUsageWindow(percentLeft: 1, resetsAt: now.addingTimeInterval(-3600)),
            weekly: DockUsageWindow(percentLeft: 90, resetsAt: now.addingTimeInterval(3600)))])
        let summary = DockUsageFormatting.summary(for: snapshot, now: now)
        #expect(summary.contains("weekly 90% left (resets in 1 hr)"))
        #expect(!summary.contains("resets in now"))
    }

    @MainActor
    @Test
    func `compact panels retain every long provider name in the tooltip`() {
        let label = String(repeating: "測定🧪", count: 128)
        let view = DockUsageContentView(frame: CGRect(x: 0, y: 0, width: 22, height: 22))
        view.metrics = DockPanelMetrics(tileSize: 16)
        let providers = (0..<80).map { index in
            DockProviderUsage(id: String(index), name: "\(index) \(label)", tint: .systemBlue)
        }
        view.snapshot = DockPanelSnapshot(providers: providers)
        let rows = view.toolTip?.split(separator: "\n").map(String.init)
        #expect(view.isCompact)
        #expect(rows == providers.map { "\($0.name): no data" } + ["78 more providers in the usage menu"])
    }
}

struct DockWidgetPriorityEdgeCaseTests {
    @Test
    func `widget dropping preserves the order for every enabled subset and battery availability`() {
        let order = Array(DockWidgetKind.defaultOrder.reversed())
        let metrics = DockPanelMetrics(tileSize: 37.625)
        let battery = SystemBatteryStatus(percent: 50, isCharging: false, isPluggedIn: false)
        for mask in 0..<(1 << order.count) {
            let expected = order.enumerated().compactMap { index, kind in mask & (1 << index) != 0 ? kind : nil }
            let hidden = Set(order).subtracting(expected)
            let preferences = DockPanelPreferences(widgetOrder: order, hiddenWidgets: hidden)
            #expect(preferences.enabledWidgets == expected, "Mask \(mask)")

            for snapshot in [SystemStatsSnapshot(), SystemStatsSnapshot(battery: battery)] {
                let available = preferences.enabledWidgets.filter { $0.isAvailable(in: snapshot) }
                let expectedAvailable = expected.filter { $0 != .battery || snapshot.battery != nil }
                let prefix = Array(expectedAvailable.prefix((expectedAvailable.count + 1) / 2))
                let exact = DockWidgetLayout.length(for: prefix, metrics: metrics)
                #expect(DockWidgetLayout.visible(available, availableLength: exact, metrics: metrics) == prefix)
                if !prefix.isEmpty {
                    #expect(DockWidgetLayout.visible(available, availableLength: exact - 0.125, metrics: metrics)
                        == Array(prefix.dropLast()))
                }
            }
        }
    }

    @Test
    func `stored duplicate and unknown widget IDs retain only the first known priority`() {
        let store = WidgetDefaultsFixture(order: ["network", "unknown", "cpu", "network"], hidden: ["cpu", "other"])
        let preferences = DockPanelPreferences.load(from: store)
        let expectedOrder = [.network, .cpu] + DockWidgetKind.defaultOrder.filter { $0 != .network && $0 != .cpu }
        #expect(preferences.widgetOrder == expectedOrder)
        #expect(preferences.hiddenWidgets == [.cpu, .worldClock])
        #expect(preferences.enabledWidgets == expectedOrder.filter { $0 != .cpu && $0 != .worldClock })
    }

    @Test
    func `empty stored orders restore priorities without overriding explicit disables`() {
        let hidden = DockWidgetKind.defaultOrder.map(\.rawValue)
        let preferences = DockPanelPreferences.load(from: WidgetDefaultsFixture(order: [], hidden: hidden))
        #expect(preferences.widgetOrder == DockWidgetKind.defaultOrder)
        #expect(preferences.enabledWidgets.isEmpty)
        let metrics = DockPanelMetrics(tileSize: 160)
        #expect(DockWidgetLayout.visible(preferences.enabledWidgets, availableLength: 1000, metrics: metrics).isEmpty)
    }
}

private final class WidgetDefaultsFixture: UserDefaults, @unchecked Sendable {
    private let order: [String]
    private let hidden: [String]

    init(order: [String], hidden: [String]) {
        self.order = order
        self.hidden = hidden
        super.init(suiteName: "TokenBarQA-\(UUID().uuidString)")!
    }

    override func object(forKey defaultName: String) -> Any? {
        self.stringArray(forKey: defaultName)
    }

    override func string(forKey defaultName: String) -> String? { nil }

    override func stringArray(forKey defaultName: String) -> [String]? {
        switch defaultName {
        case "tokenBarDockWidgetOrder": self.order
        case "tokenBarDockHiddenWidgets": self.hidden
        default: nil
        }
    }
}
