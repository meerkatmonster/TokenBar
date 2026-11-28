import CoreGraphics
import Testing
@testable import TokenBarDock

struct DockPanelPlacementTests {
    private static let screen = CGRect(x: 0, y: 0, width: 1710, height: 1107)
    private static let visible = CGRect(x: 0, y: 78, width: 1710, height: 995)

    private static func geometry(
        edge: DockEdge = .bottom,
        bar: CGRect? = CGRect(x: 178, y: 5, width: 1354, height: 72),
        tileSize: CGFloat = 52)
        -> DockGeometry
    {
        DockGeometry(
            screenFrame: self.screen,
            visibleFrame: self.visible,
            preferences: DockPreferences(tileSize: tileSize, edge: edge),
            dockBarFrame: bar)
    }

    @Test
    func `a two icon panel matches the Dock bar thickness and two tile slots`() {
        let metrics = DockPanelMetrics(tileSize: 52)
        #expect(metrics.thickness == 72)
        #expect(metrics.length(tiles: 2) == 128)
        #expect(metrics.size(tiles: 2, edge: .bottom) == CGSize(width: 128, height: 72))
        #expect(metrics.size(tiles: 2, edge: .left) == CGSize(width: 72, height: 128))
    }

    @Test
    func `the panel is as thick as the Dock bar at every Dock size`() {
        // Bar thickness measured from the real Dock at each icon size.
        #expect(DockPanelMetrics(tileSize: 52).thickness == 72)
        #expect(DockPanelMetrics(tileSize: 53).thickness == 73)
        #expect(DockPanelMetrics(tileSize: 51).thickness == 71)
        #expect(DockPanelMetrics(tileSize: 38).thickness == 53)
        #expect(abs(DockPanelMetrics(tileSize: 38).thickness - 52) <= 1)
    }

    @Test
    func `trailing placement hugs the right end of a bottom Dock`() {
        let frame = DockPanelPlacementResolver.frame(tiles: 2, placement: .dockTrailing, geometry: Self.geometry())
        #expect(frame == CGRect(x: 1532 + 8, y: 5, width: 128, height: 72))
    }

    @Test
    func `leading placement hugs the left end of a bottom Dock`() {
        let frame = DockPanelPlacementResolver.frame(tiles: 2, placement: .dockLeading, geometry: Self.geometry())
        #expect(frame == CGRect(x: 178 - 8 - 128, y: 5, width: 128, height: 72))
    }

    @Test
    func `a panel that does not fit on its preferred side moves to the other end`() {
        // Dock shifted right: only 40pt free after it, plenty before it.
        let bar = CGRect(x: 400, y: 5, width: 1270, height: 72)
        let frame = DockPanelPlacementResolver.frame(
            tiles: 2,
            placement: .dockTrailing,
            geometry: Self.geometry(bar: bar))
        #expect(frame.maxX == CGFloat(400 - 8))
    }

    @Test
    func `a Dock that fills the screen lifts the panel above its corner instead of covering icons`() {
        let bar = CGRect(x: 20, y: 5, width: 1670, height: 72)
        let frame = DockPanelPlacementResolver.frame(
            tiles: 1,
            placement: .dockTrailing,
            geometry: Self.geometry(bar: bar))
        #expect(frame.maxX == CGFloat(1710 - 8))
        #expect(frame.minY == CGFloat(5 + 72 + 8))
    }

    @Test
    func `a panel sharing the Dock with another does not jump to the other end`() {
        // Room before the Dock only; the other end's panel lives there, so this one lifts instead.
        let bar = CGRect(x: 400, y: 5, width: 1270, height: 72)
        let frame = DockPanelPlacementResolver.frame(
            tiles: 2,
            placement: .dockTrailing,
            allowsAlternateEnd: false,
            geometry: Self.geometry(bar: bar))
        #expect(frame.maxX == CGFloat(1710 - 8))
        #expect(frame.minY == CGFloat(5 + 72 + 8))
    }

    @Test
    func `a crowded Dock shrinks the panel to a compact one icon readout`() {
        // 100pt free at each end: one icon (72pt) fits, two (128pt) do not.
        let bar = CGRect(x: 100, y: 5, width: 1510, height: 72)
        let geometry = Self.geometry(bar: bar)
        let tiles = DockPanelPlacementResolver.fittingTiles(
            requested: 2,
            placement: .dockTrailing,
            allowsAlternateEnd: false,
            geometry: geometry)
        #expect(tiles == 1)
        let frame = DockPanelPlacementResolver.frame(
            tiles: tiles,
            placement: .dockTrailing,
            allowsAlternateEnd: false,
            geometry: geometry)
        #expect(frame == CGRect(x: 1610 + 8, y: 5, width: 72, height: 72))
    }

    @Test
    func `a wide panel narrows to fit beside the Dock instead of covering it`() {
        // 178pt is free at each end of this Dock: room for two icons (128pt), not four (240pt).
        let geometry = Self.geometry()
        #expect(DockPanelPlacementResolver.fittingTiles(requested: 4, placement: .dockTrailing, geometry: geometry)
            == 2)
        #expect(DockPanelPlacementResolver.fittingTiles(requested: 2, placement: .dockTrailing, geometry: geometry)
            == 2)

        let shortDock = Self.geometry(bar: CGRect(x: 555, y: 5, width: 600, height: 72))
        #expect(DockPanelPlacementResolver.fittingTiles(requested: 4, placement: .dockTrailing, geometry: shortDock)
            == 4)
    }

    @Test
    func `free placement keeps the requested width`() {
        #expect(DockPanelPlacementResolver.fittingTiles(
            requested: 5,
            placement: .free(fraction: 0.5),
            geometry: Self.geometry()) == 5)
    }

    @Test
    func `an unknown Dock frame takes the smallest width, or the full width when shrinking is off`() {
        let geometry = Self.geometry(bar: nil)
        #expect(DockPanelPlacementResolver.fittingTiles(
            requested: 3,
            placement: .dockTrailing,
            geometry: geometry) == 1)
        #expect(DockPanelPlacementResolver.fittingTiles(
            requested: 3,
            minimum: 3,
            placement: .dockTrailing,
            geometry: geometry) == 3)
    }

    @Test
    func `without the Dock frame the panel parks in the screen corner`() {
        let geometry = Self.geometry(bar: nil)
        let trailing = DockPanelPlacementResolver.frame(tiles: 2, placement: .dockTrailing, geometry: geometry)
        let leading = DockPanelPlacementResolver.frame(tiles: 2, placement: .dockLeading, geometry: geometry)
        #expect(trailing == CGRect(x: 1710 - 8 - 128, y: 5, width: 128, height: 72))
        #expect(leading == CGRect(x: 8, y: 5, width: 128, height: 72))
    }

    @Test
    func `free placement spans corner to corner`() {
        let geometry = Self.geometry()
        let start = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0), geometry: geometry)
        let end = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 1), geometry: geometry)
        let beyond = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 7), geometry: geometry)
        #expect(start.minX == 8)
        #expect(end.maxX == CGFloat(1710 - 8))
        #expect(beyond == end)
    }

    @Test
    func `a left Dock stacks the panel vertically with leading at the top`() {
        let bar = CGRect(x: 5, y: 300, width: 72, height: 500)
        let geometry = Self.geometry(edge: .left, bar: bar)
        let leading = DockPanelPlacementResolver.frame(tiles: 2, placement: .dockLeading, geometry: geometry)
        let trailing = DockPanelPlacementResolver.frame(tiles: 2, placement: .dockTrailing, geometry: geometry)
        #expect(leading == CGRect(x: 5, y: 800 + 8, width: 72, height: 128))
        #expect(trailing == CGRect(x: 5, y: 300 - 8 - 128, width: 72, height: 128))
    }

    @Test
    func `a right Dock aligns the panel to the bar's outer edge`() {
        let bar = CGRect(x: 1633, y: 300, width: 72, height: 500)
        let frame = DockPanelPlacementResolver.frame(
            tiles: 2,
            placement: .dockTrailing,
            geometry: Self.geometry(edge: .right, bar: bar))
        #expect(frame.maxX == 1705)
        #expect(frame.maxY == CGFloat(300 - 8))
    }

    @Test
    func `side Dock free placement keeps clear of the menu bar`() {
        let geometry = DockGeometry(
            screenFrame: Self.screen,
            visibleFrame: CGRect(x: 78, y: 0, width: 1632, height: 1073),
            preferences: DockPreferences(tileSize: 52, edge: .left))
        let top = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0), geometry: geometry)
        #expect(top.maxY == CGFloat(1073 - 8))
    }

    @Test
    func `dropping the panel near a Dock end snaps onto it`() {
        let geometry = Self.geometry()
        let nearTrailing = CGRect(x: 1540 + 20, y: 5, width: 128, height: 72)
        let nearLeading = CGRect(x: 42 - 15, y: 5, width: 128, height: 72)
        #expect(DockPanelPlacementResolver.placement(forDraggedFrame: nearTrailing, tiles: 2, geometry: geometry)
            == .dockTrailing)
        #expect(DockPanelPlacementResolver.placement(forDraggedFrame: nearLeading, tiles: 2, geometry: geometry)
            == .dockLeading)
    }

    @Test
    func `dropping the panel elsewhere stores its position and restores the same frame`() {
        let geometry = Self.geometry(bar: nil)
        let dropped = CGRect(x: 600, y: 5, width: 128, height: 72)
        let placement = DockPanelPlacementResolver.placement(forDraggedFrame: dropped, tiles: 2, geometry: geometry)
        guard case .free = placement else {
            Issue.record("expected a free placement, got \(placement)")
            return
        }
        let restored = DockPanelPlacementResolver.frame(tiles: 2, placement: placement, geometry: geometry)
        #expect(abs(restored.minX - dropped.minX) < 0.001)
    }

    @Test
    func `dragging is clamped to the Dock edge and the screen`() {
        let geometry = Self.geometry()
        let dragged = CGRect(x: 5000, y: 400, width: 128, height: 72)
        let constrained = DockPanelPlacementResolver.constrainedDragFrame(dragged, tiles: 2, geometry: geometry)
        #expect(constrained == CGRect(x: 1710 - 8 - 128, y: 5, width: 128, height: 72))
    }

    @Test
    func `placements survive a round trip through their stored form`() {
        for placement in [DockPanelPlacement.dockLeading, .dockTrailing, .free(fraction: 0.375)] {
            #expect(DockPanelPlacement(storageValue: placement.storageValue) == placement)
        }
        #expect(DockPanelPlacement(storageValue: "free:2") == .free(fraction: 1))
        #expect(DockPanelPlacement(storageValue: "free:nan") == nil)
        #expect(DockPanelPlacement(storageValue: "sideways") == nil)
    }
}
