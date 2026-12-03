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
    func `quota colours stay the same when showing used or left`(showsUsed: Bool) {
        let cases: [(left: Double, used: Double, warning: NSColor?)] = [
            (72, 28, nil),
            (25, 75, nil),
            (21, 79, nil),
            (10.1, 89.9, nil),
            (10, 90, .systemOrange),
            (1, 99, .systemOrange),
            (0, 100, .systemRed),
        ]
        for (left, used, warning) in cases {
            let window = DockUsageWindow(percentLeft: left)
            #expect(window.displayPercent(showsUsed: showsUsed) == (showsUsed ? used : left))
            #expect(window.quotaColor(normal: .labelColor) == (warning ?? .labelColor))
            #expect(window.quotaColor(normal: .systemTeal) == (warning ?? .systemTeal))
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
        Codex: session 82% left (resets in 2h), weekly 41% left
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
        #expect(describe(2 * 3600) == "resets in 2h")
        #expect(describe(30) == "resets now")
        #expect(describe(-30) == "resets now")
        #expect(describe(-3600) == "reset 1h ago")
        #expect(describe(-(2 * 86400 + 3 * 3600)) == "reset 2d 3h ago")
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
        Fresh: session 82% left. Fresh isn't reporting a weekly limit right now; session limits still apply. Updated 3 min ago.
        Old: session 82% left. Out of date: updated 19 min ago.
        Failed: session 82% left. Last refresh failed; updated 25 min ago.
        Failed early: no data. Last refresh failed; figures may be out of date.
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
