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
