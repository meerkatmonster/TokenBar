import CoreGraphics
import Testing
@testable import TokenBarDock

struct DockEdgeCaseTests {
    private static let edges: [DockEdge] = [.bottom, .left, .right]

    @Test(arguments: Self.edges)
    func `an auto hidden Dock projects onto its own offset display`(edge: DockEdge) throws {
        let primary = CGRect(x: 0, y: 0, width: 1440, height: 900)
        let external = CGRect(x: -1280, y: -190, width: 1280, height: 920)
        let observed = switch edge {
        case .bottom: CGRect(x: -910, y: -248, width: 430, height: 62)
        case .left: CGRect(x: -1338, y: 80, width: 62, height: 430)
        case .right: CGRect(x: -4, y: 80, width: 62, height: 430)
        }
        let resolved = try #require(DockBarResolver.resolve(
            observed: observed, screenFrames: [primary, external], edge: edge, knownMargin: 4.25))
        let expected = switch edge {
        case .bottom: CGRect(x: -910, y: -185.75, width: 430, height: 62)
        case .left: CGRect(x: -1275.75, y: 80, width: 62, height: 430)
        case .right: CGRect(x: -66.25, y: 80, width: 62, height: 430)
        }
        #expect(resolved.screenIndex == 1)
        #expect(!resolved.isAtRest)
        #expect(resolved.restingFrame == expected)
        let geometry = DockGeometry(
            screenFrame: external,
            visibleFrame: external,
            preferences: DockPreferences(edge: edge, autohide: true),
            dockBarFrame: resolved.restingFrame)
        #expect(geometry.reservedThickness == 0)
    }

    @Test(arguments: Self.edges, [16.25, 159.75] as [CGFloat])
    func `widely different tile sizes leave clearance after fractional pixel snapping`(
        edge: DockEdge,
        tileSize: CGFloat)
    {
        let screen = CGRect(x: -1980.25, y: -1380.625, width: 1800, height: 1200)
        let thickness = DockPanelMetrics(tileSize: tileSize).thickness
        let bar = switch edge {
        case .bottom: CGRect(x: screen.midX - 170.25, y: screen.minY + 5.125, width: 340.5, height: thickness)
        case .left: CGRect(x: screen.minX + 5.125, y: screen.midY - 170.25, width: thickness, height: 340.5)
        case .right:
            CGRect(x: screen.maxX - 5.125 - thickness, y: screen.midY - 170.25, width: thickness, height: 340.5)
        }
        let geometry = DockGeometry(
            screenFrame: screen,
            visibleFrame: CGRect(x: screen.minX, y: screen.minY, width: screen.width, height: screen.height - 28),
            preferences: DockPreferences(tileSize: tileSize, edge: edge),
            dockBarFrame: bar)
        let metrics = geometry.metrics
        let budget = DockPanelPlacementResolver.availableWidgetLength(placement: .dockLeading, geometry: geometry)
        let kinds = DockWidgetLayout.visible([.cpu, .memory], availableLength: budget, metrics: metrics)
        let widget = DockPanelPlacementResolver.frame(
            length: DockWidgetLayout.length(for: kinds, metrics: metrics),
            placement: .dockLeading,
            allowsAlternateEnd: false,
            geometry: geometry)
        let tiles = DockPanelPlacementResolver.fittingTiles(
            requested: 2, placement: .dockTrailing, allowsAlternateEnd: false, geometry: geometry)
        let usage = DockPanelPlacementResolver.frame(
            tiles: tiles, placement: .dockTrailing, allowsAlternateEnd: false, geometry: geometry)
        #expect(screen.contains(widget))
        #expect(screen.contains(usage))
        for scale: CGFloat in [1.25, 1.5, 2.75] {
            #expect(!Self.pixelFrame(widget, scale: scale).intersects(Self.pixelFrame(bar, scale: scale)))
            #expect(!Self.pixelFrame(usage, scale: scale).intersects(Self.pixelFrame(bar, scale: scale)))
            #expect(!Self.pixelFrame(widget, scale: scale).intersects(Self.pixelFrame(usage, scale: scale)))
        }
    }

    // QA: demonstrates defect
    @Test
    func `a free panel avoids a raised panel even when the cross axis overlap is sub point`() {
        let screen = CGRect(x: -880.25, y: -507.3, width: 400, height: 300)
        let bar = CGRect(x: screen.minX + 120, y: screen.minY + 5, width: 160, height: 63.75)
        let geometry = DockGeometry(
            screenFrame: screen,
            visibleFrame: screen,
            preferences: DockPreferences(tileSize: 52),
            dockBarFrame: bar)
        let first = DockPanelPlacementResolver.frame(
            length: 130, placement: .dockLeading, allowsAlternateEnd: false, geometry: geometry)
        let second = DockPanelPlacementResolver.frame(
            length: 60, placement: .free(fraction: 0), avoiding: [first], geometry: geometry)
        #expect(!first.intersects(second))
        #expect(!Self.pixelFrame(first, scale: 1.5).intersects(Self.pixelFrame(second, scale: 1.5)))
    }

    // QA: demonstrates defect
    @Test
    func `two free panels remain separate when both have to rise over the Dock`() {
        let screen = CGRect(x: 150, y: -325, width: 300, height: 320)
        let bar = CGRect(x: 165, y: -320, width: 270, height: 72)
        let geometry = DockGeometry(
            screenFrame: screen,
            visibleFrame: screen,
            preferences: DockPreferences(tileSize: 52),
            dockBarFrame: bar)
        let first = DockPanelPlacementResolver.frame(length: 112, placement: .free(fraction: 0), geometry: geometry)
        let second = DockPanelPlacementResolver.frame(
            length: 128, placement: .free(fraction: 0), avoiding: [first], geometry: geometry)
        #expect(!bar.intersects(first))
        #expect(!bar.intersects(second))
        #expect(!first.intersects(second))
    }

    // QA: demonstrates defect
    @Test
    func `opposite end panels do not overlap on a narrow display with an unknown Dock frame`() {
        let screen = CGRect(x: 100, y: -500, width: 300, height: 500)
        let geometry = DockGeometry(
            screenFrame: screen, visibleFrame: screen, preferences: DockPreferences(tileSize: 52, autohide: true))
        let tiles = DockPanelPlacementResolver.fittingTiles(
            requested: 6, minimum: 6, placement: .dockTrailing, allowsAlternateEnd: false, geometry: geometry)
        let usage = DockPanelPlacementResolver.frame(
            tiles: tiles, placement: .dockTrailing, allowsAlternateEnd: false, geometry: geometry)
        let budget = DockPanelPlacementResolver.availableWidgetLength(placement: .dockLeading, geometry: geometry)
        let kinds = DockWidgetLayout.visible([.cpu, .memory], availableLength: budget, metrics: geometry.metrics)
        let widgets = DockPanelPlacementResolver.frame(
            length: DockWidgetLayout.length(for: kinds, metrics: geometry.metrics),
            placement: .dockLeading,
            allowsAlternateEnd: false,
            geometry: geometry)
        #expect(!usage.intersects(widgets))
    }

    private static func pixelFrame(_ frame: CGRect, scale: CGFloat) -> CGRect {
        let minX = (frame.minX * scale).rounded()
        let minY = (frame.minY * scale).rounded()
        return CGRect(
            x: minX,
            y: minY,
            width: (frame.maxX * scale).rounded() - minX,
            height: (frame.maxY * scale).rounded() - minY)
    }
}
