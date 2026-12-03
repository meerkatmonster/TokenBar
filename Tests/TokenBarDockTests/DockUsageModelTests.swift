import AppKit
import Testing
@testable import TokenBarDock

struct DockUsageModelTests {
    private static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @Test
    func `percent left is clamped to a drawable range`() {
        #expect(DockUsageWindow(percentLeft: 140).percentLeft == 100)
        #expect(DockUsageWindow(percentLeft: -3).percentLeft == 0)
        #expect(DockUsageWindow(percentLeft: .nan).percentLeft == 0)
        #expect(DockUsageWindow(percentLeft: 82).percentUsed == 18)
    }

    @Test
    func `warning levels follow the remaining quota`() {
        #expect(DockUsageWindow(percentLeft: 82).level == .normal)
        #expect(DockUsageWindow(percentLeft: 25).level == .low)
        #expect(DockUsageWindow(percentLeft: 10).level == .critical)
        #expect(DockUsageWindow(percentLeft: 0).level == .critical)
    }

    @Test(arguments: [false, true])
    func `quota figures and bars are coloured only when critical or exhausted`(showsUsed: Bool) {
        // Percent left, the figure drawn when showing left and when showing used, and the state.
        let cases: [(left: Double, shownLeft: Int, shownUsed: Int, state: DockQuotaState)] = [
            (100, 100, 0, .normal),
            (72, 72, 28, .normal),
            (25, 25, 75, .normal),
            (21, 21, 79, .normal),
            (11, 11, 89, .normal),
            (10.6, 11, 89, .normal),
            (10.4, 10, 90, .critical),
            (10, 10, 90, .critical),
            (1, 1, 99, .critical),
            (0.3, 0, 100, .exhausted),
            (0, 0, 100, .exhausted),
        ]
        for (left, shownLeft, shownUsed, state) in cases {
            let window = DockUsageWindow(percentLeft: left)
            #expect(window.shownPercent(showsUsed: showsUsed) == (showsUsed ? shownUsed : shownLeft), "\(left)")
            #expect(window.quotaState(showsUsed: showsUsed) == state, "\(left)")
        }
    }

    @Test
    func `normal and low states keep the label colour and the provider tint`() {
        for normal in [NSColor.labelColor, .systemTeal] {
            #expect(DockQuotaState.normal.color(normal: normal) == normal)
            #expect(DockQuotaState.critical.color(normal: normal) == DockQuotaState.amber)
            #expect(DockQuotaState.exhausted.color(normal: normal) == .systemRed)
        }
    }

    @Test
    func `only a fresh partial reading confirms an omitted limit`() {
        let window = DockUsageWindow(percentLeft: 100)
        var provider = DockProviderUsage(id: "claude", name: "Claude", tint: .systemOrange, weekly: window)
        #expect(provider.cell(.session, now: Self.now) == .unavailable)
        provider.updatedAt = Self.now
        let absent = provider.cell(.session, now: Self.now)
        #expect(absent == .noLimit)
        #expect(!absent.showsTrack)
        #expect(provider.cell(.weekly, now: Self.now) == .measured(window))
        #expect(provider.cell(.weekly, now: Self.now).showsTrack)

        provider.isStale = true
        #expect(provider.cell(.session, now: Self.now) == .unavailable)
        #expect(provider.cell(.weekly, now: Self.now) == .measured(window))
        provider.isStale = false
        let later = Self.now.addingTimeInterval(DockUsageFormatting.outdatedAge)
        #expect(provider.cell(.session, now: later) == .unavailable)

        provider.session = window
        provider.weekly = nil
        #expect(provider.cell(.weekly, now: Self.now) == .noLimit)
        provider.session = nil
        #expect(provider.cell(.weekly, now: Self.now) == .unavailable)
        #expect(provider.cell(.weekly, now: Self.now).showsTrack)
    }

    @MainActor
    @Test
    func `a missing balance or spend window shows a dash, and the hover text names it`() {
        let window = DockUsageWindow(percentLeft: 30)
        var provider = DockProviderUsage(
            id: "example", name: "Example", tint: .systemTeal, session: window, updatedAt: Self.now,
            sessionName: "Spend", weeklyName: "Balance")
        #expect(provider.cell(.weekly, now: Self.now) == .unavailable)
        #expect(provider.cell(.weekly, now: Self.now).showsTrack)
        let summary = DockUsageFormatting.summary(for: DockPanelSnapshot(providers: [provider]), now: Self.now)
        #expect(summary.contains("Example isn't reporting a “Balance” limit right now"))
        // The session and week under their other names still read "No limit".
        provider.sessionName = "5-hour"
        provider.weeklyName = "Weekly"
        #expect(provider.cell(.weekly, now: Self.now) == .noLimit)
    }

    @Test
    func `an omitted limit is worded for its provider and window`() {
        func sentence(
            _ kind: DockUsageWindowKind,
            id: String,
            name: String,
            sessionName: String? = nil,
            weeklyName: String? = nil) -> String
        {
            let provider = DockProviderUsage(
                id: id, name: name, tint: .systemTeal, sessionName: sessionName, weeklyName: weeklyName)
            return DockUsageFormatting.noLimitDescription(kind, provider: provider)
        }
        #expect(sentence(.session, id: "claude", name: "Claude", sessionName: "Session", weeklyName: "Weekly") ==
            "Claude isn't reporting a session (5-hour) limit right now; weekly limits still apply. "
            + "Verified Ultra plans have no 5-hour limit.")
        #expect(sentence(.weekly, id: "claude", name: "Claude") ==
            "Claude isn't reporting a weekly limit right now; session limits still apply.")
        #expect(sentence(.session, id: "codex", name: "Codex", sessionName: "5-hour") ==
            "Codex isn't reporting a session limit right now; weekly limits still apply.")
        // Windows that are not a session and a week are named, rather than called what they are not.
        #expect(sentence(.weekly, id: "example", name: "Example", sessionName: "Balance", weeklyName: "Spend") ==
            "Example isn't reporting a “Spend” limit right now; its other limit still applies.")
        #expect(sentence(.session, id: "example", name: "Example", sessionName: "Daily") ==
            "Example isn't reporting a “Daily” limit right now; its other limit still applies.")
    }

    @MainActor
    @Test
    func `an omitted limit shows words where they fit and a symbol where they do not`() {
        let view = DockUsageContentView(frame: CGRect(x: 0, y: 0, width: 170, height: 66))
        view.metrics = DockPanelMetrics(tileSize: 48)
        #expect(view.noLimitText(fitting: 120, numberSize: 15).string == "No limit")
        #expect(view.noLimitText(fitting: 14, numberSize: 12).string == "∞")
    }

    @Test
    func `countdowns stay compact`() {
        func countdown(_ seconds: TimeInterval) -> String {
            DockUsageFormatting.countdown(to: Self.now.addingTimeInterval(seconds), now: Self.now)
        }
        #expect(countdown(-50) == "now")
        #expect(countdown(30) == "now")
        #expect(countdown(14 * 60) == "14m")
        #expect(countdown(2 * 3600 + 14 * 60) == "2h 14m")
        #expect(countdown(3 * 3600) == "3h")
        #expect(countdown(3 * 86400 + 4 * 3600 + 59) == "3d 4h")
        #expect(countdown(7 * 86400) == "7d")
    }

    @MainActor
    @Test
    func `the summary lists each provider's windows`() {
        let snapshot = DockPanelSnapshot(providers: [
            DockProviderUsage(
                id: "codex",
                name: "Codex",
                tint: .systemTeal,
                session: DockUsageWindow(percentLeft: 82, resetsAt: Self.now.addingTimeInterval(2 * 3600)),
                weekly: DockUsageWindow(percentLeft: 41)),
            DockProviderUsage(id: "claude", name: "Claude", tint: .systemOrange),
        ])
        let summary = DockUsageFormatting.summary(for: snapshot, now: Self.now)
        #expect(summary == """
        Codex: session 82% left (resets in 2 hr), weekly 41% left
        Claude: no data
        """)
    }

    @MainActor
    @Test
    func `the summary reports used quota when bars show used`() {
        let snapshot = DockPanelSnapshot(
            providers: [
                DockProviderUsage(
                    id: "codex",
                    name: "Codex",
                    tint: .systemTeal,
                    session: DockUsageWindow(percentLeft: 82)),
            ],
            showsUsed: true)
        #expect(DockUsageFormatting.summary(for: snapshot, now: Self.now) == "Codex: session 18% used")
    }

    @Test
    func `resets are described by whether they are ahead or past`() {
        func describe(_ seconds: TimeInterval) -> String {
            DockUsageFormatting.resetDescription(at: Self.now.addingTimeInterval(seconds), now: Self.now)
        }
        func compact(_ seconds: TimeInterval) -> String {
            DockUsageFormatting.compactReset(at: Self.now.addingTimeInterval(seconds), now: Self.now)
        }
        #expect(describe(2 * 3600) == "resets in 2 hr")
        #expect(describe(2 * 3600 + 14 * 60) == "resets in 2 hr 14 min")
        #expect(describe(3 * 86400 + 4 * 3600 + 59) == "resets in 3 days 4 hr")
        #expect(describe(86400) == "resets in 1 day")
        #expect(describe(30) == "resets now")
        #expect(describe(-30) == "resets now")
        #expect(describe(-3600) == "reset 1 hr ago")
        #expect(describe(-(2 * 86400 + 3 * 3600)) == "reset 2 days 3 hr ago")
        #expect(compact(14 * 60) == "14m")
        #expect(compact(-50) == "now")
        #expect(compact(-3600) == "reset")
    }

    @Test
    func `ages read in minutes hours and days`() {
        func age(_ seconds: TimeInterval) -> String {
            DockUsageFormatting.age(since: Self.now.addingTimeInterval(-seconds), now: Self.now)
        }
        #expect(age(-5) == "just now")
        #expect(age(59) == "just now")
        #expect(age(60) == "1 min ago")
        #expect(age(19 * 60 + 40) == "19 min ago")
        #expect(age(2 * 3600 + 59 * 60) == "2 hr ago")
        #expect(age(86400 + 5) == "1 day ago")
        #expect(age(3 * 86400) == "3 days ago")
    }

    @MainActor
    @Test
    func `figures become outdated after ten minutes or a failed refresh`() {
        let fresh = DockProviderUsage(
            id: "codex", name: "Codex", tint: .systemTeal, updatedAt: Self.now.addingTimeInterval(-9 * 60))
        var old = fresh
        old.updatedAt = Self.now.addingTimeInterval(-DockUsageFormatting.outdatedAge)
        var failed = fresh
        failed.isStale = true
        let unknown = DockProviderUsage(id: "claude", name: "Claude", tint: .systemOrange)
        #expect(!fresh.isOutdated(now: Self.now))
        #expect(old.isOutdated(now: Self.now))
        #expect(failed.isOutdated(now: Self.now))
        #expect(!unknown.isOutdated(now: Self.now))
    }

    @MainActor
    @Test
    func `the summary says how old each provider's figures are`() {
        let session = DockUsageWindow(percentLeft: 82)
        let snapshot = DockPanelSnapshot(providers: [
            DockProviderUsage(
                id: "a", name: "Fresh", tint: .systemTeal, session: session,
                updatedAt: Self.now.addingTimeInterval(-3 * 60)),
            DockProviderUsage(
                id: "b", name: "Old", tint: .systemTeal, session: session,
                updatedAt: Self.now.addingTimeInterval(-19 * 60)),
            DockProviderUsage(
                id: "c", name: "Failed", tint: .systemTeal, session: session, isStale: true,
                updatedAt: Self.now.addingTimeInterval(-25 * 60)),
            DockProviderUsage(id: "d", name: "Failed early", tint: .systemTeal, isStale: true),
        ])
        #expect(DockUsageFormatting.summary(for: snapshot, now: Self.now) == """
        Fresh: session 82% left. Fresh isn't reporting a weekly limit right now; session limits still apply. \
        Updated 3 min ago.
        Old: session 82% left. Out of date: updated 19 min ago.
        Failed: session 82% left. Couldn't refresh. Showing figures from 25 min ago.
        Failed early: no data. Couldn't refresh. Figures may be out of date.
        """)
    }

    @MainActor
    @Test
    func `an empty snapshot summarises as its empty text`() {
        #expect(DockUsageFormatting.summary(for: .empty) == "No usage yet")
    }

    @Test
    func `a two icon panel shows two providers per half`() {
        // 46pt is one half of a two icon panel at the reference Dock size.
        let layout = DockPanelRowLayout(providerCount: 5, availableWidth: 46, scale: 1)
        #expect(layout.visibleCount == 2)
        #expect(layout.rowsPerColumn == 2)
        #expect(layout.columnWidth == 46)
        #expect(!layout.isLarge)
    }

    @Test
    func `a lone provider gets one large row`() {
        let layout = DockPanelRowLayout(providerCount: 1, availableWidth: 46, scale: 1)
        #expect(layout.visibleCount == 1)
        #expect(layout.rowsPerColumn == 1)
        #expect(layout.isLarge)
    }

    @Test
    func `wider panels add columns for more providers`() {
        // One half of a four icon panel at the reference Dock size.
        let layout = DockPanelRowLayout(providerCount: 4, availableWidth: 102, scale: 1)
        #expect(layout.visibleCount == 4)
        #expect(layout.rowsPerColumn == 2)
        #expect(layout.columnWidth == 47)
    }

    @Test
    func `a wide panel with few providers gives them the full width`() {
        let layout = DockPanelRowLayout(providerCount: 2, availableWidth: 102, scale: 1)
        #expect(layout.visibleCount == 2)
        #expect(layout.columnWidth == 102)
    }

    @Test
    func `no providers means nothing to lay out`() {
        #expect(DockPanelRowLayout(providerCount: 0, availableWidth: 46, scale: 1).visibleCount == 0)
    }
}
