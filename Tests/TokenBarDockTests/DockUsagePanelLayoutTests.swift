import AppKit
import Testing
@testable import TokenBarDock

/// Layout decisions the usage panel makes once for the whole panel.
@MainActor
struct DockUsagePanelLayoutTests {
    static let now = Date(timeIntervalSince1970: 1_780_000_000)

    /// Two providers whose session countdown ("2h 14m") is wider than their weekly one ("3d 4h").
    static func provider(_ id: String, sessionReset: TimeInterval? = 8040, weekly: Bool = true) -> DockProviderUsage {
        DockProviderUsage(
            id: id,
            name: "Example \(id)",
            tint: .systemTeal,
            session: DockUsageWindow(percentLeft: 82, resetsAt: sessionReset.map { Self.now.addingTimeInterval($0) }),
            weekly: weekly ? DockUsageWindow(percentLeft: 41, resetsAt: Self.now.addingTimeInterval(273_600)) : nil,
            updatedAt: Self.now)
    }

    static func view(
        tiles: Int,
        edge: DockEdge = .bottom,
        tileSize: CGFloat = 68,
        providers: [DockProviderUsage] = [Self.provider("a"), Self.provider("b")]) -> DockUsageContentView
    {
        let metrics = DockPanelMetrics(tileSize: tileSize)
        let view = DockUsageContentView(frame: CGRect(origin: .zero, size: metrics.size(tiles: tiles, edge: edge)))
        view.now = { Self.now }
        view.metrics = metrics
        view.edge = edge
        view.snapshot = DockPanelSnapshot(providers: providers)
        return view
    }

    // MARK: - Reset countdowns

    @Test
    func `countdowns are shown on every row or on none`() {
        // At three icons the weekly countdowns would fit and the session ones would not.
        #expect(Self.view(tiles: 3).countdownPlacement(now: Self.now) == .none)
        #expect(Self.view(tiles: 6).countdownPlacement(now: Self.now) == .beside)
        // With the long countdown gone, the short ones fit again.
        let short = [Self.provider("a", sessionReset: nil), Self.provider("b", sessionReset: nil)]
        #expect(Self.view(tiles: 3, providers: short).countdownPlacement(now: Self.now) == .beside)
        // One long countdown anywhere hides them all, and a passed reset ("reset") counts as one.
        let one = [Self.provider("a", sessionReset: nil), Self.provider("b")]
        #expect(Self.view(tiles: 3, providers: one).countdownPlacement(now: Self.now) == .none)
        let passed = [Self.provider("a", sessionReset: -600), Self.provider("b", sessionReset: nil)]
        #expect(Self.view(tiles: 3, providers: passed).countdownPlacement(now: Self.now) == .beside)
    }

    @Test
    func `a side Dock with height to spare puts countdowns under the figures`() {
        #expect(Self.view(tiles: 6, edge: .left).countdownPlacement(now: Self.now) == .below)
        // Two icons leave no height for a second line.
        #expect(Self.view(tiles: 2, edge: .left).countdownPlacement(now: Self.now) == .none)
        #expect(Self.view(tiles: 1).countdownPlacement(now: Self.now) == .none)
    }

    // MARK: - Headers and hidden providers

    @Test
    func `providers with no room are counted on the panel and in its hover text`() {
        let providers = ["a", "b", "c", "d"].map { Self.provider($0) }
        let narrow = Self.view(tiles: 2, providers: providers)
        #expect(narrow.hiddenProviderCount == 2)
        #expect(narrow.toolTip?.hasSuffix("\n2 more providers in the usage menu") == true)
        #expect(narrow.accessibilityValue() as? String == narrow.toolTip)
        let three = Self.view(tiles: 2, providers: Array(providers.prefix(3)))
        #expect(three.toolTip?.hasSuffix("\n1 more provider in the usage menu") == true)
        let wide = Self.view(tiles: 6, providers: providers)
        #expect(wide.hiddenProviderCount == 0)
        #expect(wide.toolTip?.contains("usage menu") == false)
    }

    @Test(arguments: [CGFloat(48), 68])
    func `two icons beside the agents badge keep both titles in a smaller size`(tileSize: CGFloat) throws {
        let view = Self.view(tiles: 2, tileSize: tileSize)
        // A count with its attention dot, the widest the running badge gets for one digit.
        view.snapshot.agents = DockAgentsSectionTests.summary(attention: DockAgentsSectionTests.busy)
        let layout = try #require(view.sectionLayout)
        #expect(view.headerStyle(in: layout) == .small)
        let roomy = Self.view(tiles: 4)
        #expect(roomy.headerStyle(in: try #require(roomy.sectionLayout)) == .regular)
    }

    // MARK: - The Accessibility notice

    @Test(arguments: [DockEdge.bottom, .left], 1...6)
    func `nothing is drawn where the Accessibility notice sits`(edge: DockEdge, tiles: Int) throws {
        let states: [DockAgentsSummary?] = [
            nil,
            DockAgentsSectionTests.summary(active: 14, attention: DockAgentsSectionTests.busy),
            DockAgentsSectionTests.summary(pause: .failed(message: "")),
        ]
        for agents in states {
            let view = Self.view(tiles: tiles, edge: edge, tileSize: 52)
            view.snapshot.agents = agents
            view.needsAccessibility = true
            let notice = try #require(view.accessibilityNoticeRect)
            let layout = try #require(view.sectionLayout)
            if let badge = layout.badge { #expect(!badge.intersects(notice)) }
            if let inner = view.agentsSectionLayout(in: layout) {
                if let header = inner.header { #expect(!header.intersects(notice)) }
                if let glyph = inner.glyph { #expect(!glyph.intersects(notice)) }
            }
        }
    }

    @Test(arguments: 1...4)
    func `a click on the notice opens the settings, over any part of the panel`(tiles: Int) throws {
        let view = Self.view(tiles: tiles, tileSize: 52)
        view.snapshot.agents = DockAgentsSectionTests.summary()
        view.needsAccessibility = true
        var allowed = 0
        var agents = 0
        var usage = 0
        view.onAllowAccessibility = { allowed += 1 }
        view.onAgentsClick = { _ in agents += 1 }
        view.onClick = { usage += 1 }
        let notice = try #require(view.accessibilityNoticeRect)
        view.handleClick(at: CGPoint(x: notice.midX, y: notice.midY))
        #expect(allowed == 1 && agents == 0 && usage == 0)
        #expect(view.agentsHitTarget(at: CGPoint(x: notice.midX, y: notice.midY)) == nil)
        view.handleClick(at: CGPoint(x: view.bounds.minX + 12, y: view.bounds.minY + 12))
        #expect(allowed == 1 && usage == 1)
        // VoiceOver is offered the same, beside the agents actions.
        let names = (view.accessibilityCustomActions() ?? []).map(\.name)
        #expect(names.first == DockAccessibilityNotice.string("dock_accessibility_allow"))
        #expect(names.contains("Show Orca agents"))
    }

    // MARK: - Side Dock rows

    @Test(arguments: [DockEdge.left, .right], 4...6)
    func `side Dock rows stop growing, centred with their header`(edge: DockEdge, tiles: Int) throws {
        let view = Self.view(tiles: tiles, edge: edge)
        let session = try #require(view.sectionLayout?.session)
        let half = view.halfLayout(in: session, reservesHeader: false)
        let header = try #require(half.header)
        let scale = view.metrics.scale
        #expect(half.rows.count == 2)
        #expect(half.rows.allSatisfy { abs($0.height - DockUsageContentView.sideRowHeight * scale) < 0.01 })
        let lowest = try #require(half.rows.map(\.minY).min())
        #expect(abs((header.maxY - session.midY) - (session.midY - lowest)) < 1)
        #expect(header.maxY <= session.maxY + 0.01 && lowest >= session.minY - 0.01)
    }

    @Test
    func `rows beside a bottom Dock still fill their half`() throws {
        let view = Self.view(tiles: 6, providers: [Self.provider("a")])
        let session = try #require(view.sectionLayout?.session)
        let half = view.halfLayout(in: session, reservesHeader: false)
        #expect(abs((half.rows.first?.minY ?? 0) - session.minY) < 0.01)
        #expect(half.header?.maxY == session.maxY)
    }
}
