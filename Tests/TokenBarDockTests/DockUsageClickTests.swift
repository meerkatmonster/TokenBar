import AppKit
import Testing
@testable import TokenBarDock

/// Which provider's row a click on the usage panel hits.
@MainActor
struct DockUsageClickTests {
    private static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private static func provider(_ id: String) -> DockProviderUsage {
        DockProviderUsage(
            id: id,
            name: id,
            tint: .systemBlue,
            session: DockUsageWindow(percentLeft: 80),
            weekly: DockUsageWindow(percentLeft: 40))
    }

    private static func view(
        providers ids: [String],
        tiles: Int,
        edge: DockEdge = .bottom,
        agents: DockAgentsSummary? = nil) -> DockUsageContentView
    {
        let metrics = DockPanelMetrics(tileSize: 68)
        let view = DockUsageContentView(frame: CGRect(origin: .zero, size: metrics.size(tiles: tiles, edge: edge)))
        view.now = { Self.now }
        view.metrics = metrics
        view.edge = edge
        view.snapshot = DockPanelSnapshot(providers: ids.map(Self.provider), agents: agents)
        return view
    }

    /// Points in the upper and lower row of a half, below its header.
    private static func rows(in half: CGRect, of view: DockUsageContentView) -> (upper: CGFloat, lower: CGFloat) {
        let header = DockUsageSectionLayout.headerHeight(metrics: view.metrics) + 3 * view.metrics.scale
        return (half.maxY - header - 3, half.minY + 3)
    }

    @Test(arguments: [DockEdge.bottom, .left, .right])
    func `each half's rows belong to their providers`(edge: DockEdge) throws {
        let view = Self.view(providers: ["codex", "claude"], tiles: 4, edge: edge)
        let layout = try #require(view.sectionLayout)
        for half in try [#require(layout.session), #require(layout.weekly)] {
            let rows = Self.rows(in: half, of: view)
            #expect(view.providerID(at: CGPoint(x: half.midX, y: rows.upper)) == "codex")
            #expect(view.providerID(at: CGPoint(x: half.midX, y: rows.lower)) == "claude")
            // The header is no provider's row.
            #expect(view.providerID(at: CGPoint(x: half.midX, y: half.maxY - 2)) == nil)
        }
    }

    @Test
    func `a second column holds the later providers`() throws {
        let view = Self.view(providers: ["a", "b", "c", "d"], tiles: 6)
        let half = try #require(view.sectionLayout?.session)
        let rows = Self.rows(in: half, of: view)
        #expect(view.providerID(at: CGPoint(x: half.minX + 3, y: rows.upper)) == "a")
        #expect(view.providerID(at: CGPoint(x: half.minX + 3, y: rows.lower)) == "b")
        #expect(view.providerID(at: CGPoint(x: half.maxX - 3, y: rows.upper)) == "c")
        #expect(view.providerID(at: CGPoint(x: half.maxX - 3, y: rows.lower)) == "d")
    }

    @Test
    func `a lone provider's row fills the half`() throws {
        let view = Self.view(providers: ["claude"], tiles: 3)
        let half = try #require(view.sectionLayout?.weekly)
        let rows = Self.rows(in: half, of: view)
        #expect(view.providerID(at: CGPoint(x: half.midX, y: rows.upper)) == "claude")
        #expect(view.providerID(at: CGPoint(x: half.midX, y: rows.lower)) == "claude")
    }

    @Test
    func `the one-icon grid has a row per provider`() throws {
        let view = Self.view(providers: ["codex", "claude"], tiles: 1)
        #expect(view.isCompact)
        let content = try #require(view.sectionLayout?.usage)
        let header = DockUsageSectionLayout.headerHeight(metrics: view.metrics) + 2 * view.metrics.scale
        #expect(view.providerID(at: CGPoint(x: content.midX, y: content.maxY - header - 3)) == "codex")
        #expect(view.providerID(at: CGPoint(x: content.midX, y: content.minY + 3)) == "claude")
        #expect(view.providerID(at: CGPoint(x: content.midX, y: content.maxY - 2)) == nil)
    }

    @Test
    func `nothing outside the rows names a provider`() throws {
        let agents = DockAgentsSummary(
            status: .ready,
            activeCount: 2,
            peakToday: 3,
            peakAt: Self.now,
            attention: [],
            pause: .running,
            takenAt: Self.now)
        let view = Self.view(providers: ["codex", "claude"], tiles: 6, agents: agents)
        let region = try #require(view.sectionLayout?.agentsRegion)
        #expect(view.providerID(at: CGPoint(x: region.midX, y: region.midY)) == nil)
        #expect(view.providerID(at: CGPoint(x: -4, y: -4)) == nil)
        let empty = Self.view(providers: [], tiles: 4)
        #expect(empty.providerID(at: CGPoint(x: empty.bounds.midX, y: empty.bounds.midY)) == nil)
    }

    @Test
    func `only a fresh left click on the panel names a row`() throws {
        let view = Self.view(providers: ["codex", "claude"], tiles: 4)
        // Never ordered front, so nothing appears on screen.
        let window = NSWindow(contentRect: view.frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let container = NSView(frame: view.frame)
        container.addSubview(view)
        window.contentView = container
        let half = try #require(view.sectionLayout?.session)
        let point = CGPoint(x: half.midX, y: Self.rows(in: half, of: view).lower)
        func event(_ type: NSEvent.EventType, age: TimeInterval = 0) -> NSEvent? {
            NSEvent.mouseEvent(
                with: type,
                location: point,
                modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime - age,
                windowNumber: window.windowNumber,
                context: nil,
                eventNumber: 0,
                clickCount: 1,
                pressure: 0)
        }
        _ = NSApplication.shared
        #expect(DockUsageClick.providerID(for: event(.leftMouseUp)) == "claude")
        #expect(DockUsageClick.providerID(for: event(.rightMouseUp)) == nil)
        // A press from an assistive app leaves some older click as the current event.
        #expect(DockUsageClick.providerID(for: event(.leftMouseUp, age: 5)) == nil)
        #expect(DockUsageClick.providerID(for: nil) == nil)
    }
}
