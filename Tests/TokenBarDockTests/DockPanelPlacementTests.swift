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
    func `a free panel the Dock grows over moves to the nearest clear spot`() {
        // Fraction 0.45 puts the panel at x ≈ 713, on top of a Dock spanning 178...1532.
        let geometry = Self.geometry()
        let frame = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0.45), geometry: geometry)
        #expect(frame == CGRect(x: 178 - 8 - 128, y: 5, width: 128, height: 72))

        // Nearer the Dock's right end, it steps out past that end instead.
        let right = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0.8), geometry: geometry)
        #expect(right == CGRect(x: 1532 + 8, y: 5, width: 128, height: 72))
    }

    @Test
    func `a free panel clear of the Dock stays where the user put it`() {
        let geometry = Self.geometry(bar: CGRect(x: 555, y: 5, width: 600, height: 72))
        let frame = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0.1), geometry: geometry)
        #expect(abs(frame.minX - (8 + 0.1 * 1566)) < 0.001)
        #expect(frame.minY == 5)
    }

    @Test
    func `a free panel with no clear spot rises above the Dock like the end placements`() {
        let bar = CGRect(x: 20, y: 5, width: 1670, height: 72)
        let frame = DockPanelPlacementResolver.frame(
            tiles: 2,
            placement: .free(fraction: 0.5),
            geometry: Self.geometry(bar: bar))
        #expect(frame.minY == CGFloat(5 + 72 + 8))
        #expect(abs(frame.minX - (8 + 0.5 * 1566)) < 0.001)
    }

    @Test
    func `a free panel steps aside for the other panel`() {
        // Short Dock 555...1155; the other panel hugs its trailing end at 1163...1291.
        let geometry = Self.geometry(bar: CGRect(x: 555, y: 5, width: 600, height: 72))
        let other = DockPanelPlacementResolver.frame(tiles: 2, placement: .dockTrailing, geometry: geometry)
        #expect(other.minX == 1163)
        let fraction = Double((1200 - 8) / 1566.0)
        let frame = DockPanelPlacementResolver.frame(
            tiles: 2,
            placement: .free(fraction: fraction),
            avoiding: [other],
            geometry: geometry)
        #expect(abs(frame.minX - (1291 + 8)) < 0.001)
        #expect(!frame.intersects(other))
        #expect(!frame.intersects(geometry.dockBarFrame!))
    }

    @Test
    func `a free panel avoids the other panel even when the Dock frame is unknown`() {
        let geometry = Self.geometry(bar: nil)
        let other = DockPanelPlacementResolver.frame(tiles: 2, placement: .dockTrailing, geometry: geometry)
        let frame = DockPanelPlacementResolver.frame(
            tiles: 2,
            placement: .free(fraction: 1),
            avoiding: [other],
            geometry: geometry)
        #expect(frame.maxX == other.minX - 8)
    }

    @Test
    func `a raised panel is not an obstacle on the Dock's row`() {
        let geometry = Self.geometry()
        let raised = CGRect(x: 700, y: 85, width: 128, height: 72)
        let frame = DockPanelPlacementResolver.frame(
            tiles: 2,
            placement: .free(fraction: 0),
            avoiding: [CGRect(x: 0, y: 85, width: 200, height: 72), raised],
            geometry: geometry)
        #expect(frame.minX == 8)
    }

    @Test
    func `a free panel on a side Dock moves off the Dock along the edge`() {
        let bar = CGRect(x: 5, y: 300, width: 72, height: 500)
        let geometry = Self.geometry(edge: .left, bar: bar)
        // Halfway down the usable span (y ≈ 512) is on the Dock; its top end at 808 is nearer.
        let frame = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0.5), geometry: geometry)
        #expect(frame == CGRect(x: 5, y: 800 + 8, width: 72, height: 128))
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

    /// A left Dock on a short screen: 400pt usable between the bottom and the menu bar.
    private static func shortSideGeometry(bar: CGRect? = nil) -> DockGeometry {
        DockGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 1000, height: 434),
            visibleFrame: CGRect(x: 78, y: 0, width: 922, height: 400),
            preferences: DockPreferences(tileSize: 52, edge: .left),
            dockBarFrame: bar)
    }

    @Test
    func `a side Dock panel is never longer than the span below the menu bar`() {
        let geometry = Self.shortSideGeometry()
        #expect(DockPanelPlacementResolver.maximumLength(geometry: geometry) == CGFloat(400 - 16))
        for placement in [DockPanelPlacement.dockLeading, .dockTrailing, .free(fraction: 0), .free(fraction: 1)] {
            let frame = DockPanelPlacementResolver.frame(length: 900, placement: placement, geometry: geometry)
            #expect(frame.height == 384)
            #expect(frame.maxY <= CGFloat(400 - 8))
            #expect(frame.minY >= 8)
        }
    }

    @Test
    func `a side Dock caps the usage panel's width in icons, even when shrinking is off`() {
        // Six icons are 352pt at this size; seven would be 408pt, past the 384pt span.
        let geometry = Self.shortSideGeometry()
        #expect(DockPanelPlacementResolver.fittingTiles(
            requested: 8,
            placement: .free(fraction: 0.5),
            geometry: geometry) == 6)
        #expect(DockPanelPlacementResolver.fittingTiles(
            requested: 8,
            minimum: 8,
            placement: .dockLeading,
            geometry: geometry) == 6)
    }

    @Test
    func `a free widget strip on a side Dock drops its lowest ranked widgets to fit`() {
        let geometry = Self.shortSideGeometry()
        let metrics = geometry.metrics
        let kinds = DockWidgetKind.defaultOrder
        #expect(DockWidgetLayout.length(for: kinds, metrics: metrics) > 384)

        let available = DockPanelPlacementResolver.availableWidgetLength(
            placement: .free(fraction: 0.5),
            geometry: geometry)
        #expect(available == 384)
        let visible = DockWidgetLayout.visible(kinds, availableLength: available, metrics: metrics)
        #expect(!visible.isEmpty)
        #expect(visible == Array(kinds.prefix(visible.count)))
        #expect(DockWidgetLayout.length(for: visible, metrics: metrics) <= 384)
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
        let geometry = Self.geometry(bar: CGRect(x: 600, y: 5, width: 500, height: 72))
        let dropped = CGRect(x: 200, y: 5, width: 128, height: 72)
        let placement = DockPanelPlacementResolver.placement(forDraggedFrame: dropped, tiles: 2, geometry: geometry)
        guard case .free = placement else {
            Issue.record("expected a free placement, got \(placement)")
            return
        }
        let restored = DockPanelPlacementResolver.frame(tiles: 2, placement: placement, geometry: geometry)
        #expect(abs(restored.minX - dropped.minX) < 0.001)
    }

    @Test
    func `a free panel parks in the nearer corner while the Dock frame is unknown`() {
        let geometry = Self.geometry(bar: nil)
        let nearStart = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0.4), geometry: geometry)
        let nearEnd = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0.6), geometry: geometry)
        #expect(nearStart == CGRect(x: 8, y: 5, width: 128, height: 72))
        #expect(nearEnd == CGRect(x: 1710 - 8 - 128, y: 5, width: 128, height: 72))

        // Once the Dock can be read, the stored spot is used again.
        let known = Self.geometry(bar: CGRect(x: 900, y: 5, width: 400, height: 72))
        let restored = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0.4), geometry: known)
        #expect(abs(restored.minX - (8 + 0.4 * (1710 - 16 - 128))) < 0.001)
    }

    @Test
    func `free panels that cannot share the Dock's row stack outwards instead of overlapping`() {
        let bar = CGRect(x: 20, y: 5, width: 1670, height: 72)
        let geometry = Self.geometry(bar: bar)
        var placed: [CGRect] = []
        for _ in 0..<3 {
            placed.append(DockPanelPlacementResolver.frame(
                length: 1000, placement: .free(fraction: 0.5), avoiding: placed, geometry: geometry))
        }
        #expect(placed.map(\.minY) == [85, 165, 245])
        for (index, frame) in placed.enumerated() {
            #expect(!frame.intersects(bar))
            for other in placed[(index + 1)...] {
                #expect(!frame.intersects(other))
            }
        }
    }

    @Test(arguments: [DockEdge.left, .right])
    func `a raised free panel on a side Dock clears the bar and the panel on the Dock's row`(edge: DockEdge) {
        let bar = edge == .left
            ? CGRect(x: 5, y: 80, width: 60, height: 990)
            : CGRect(x: 1710 - 5 - 60, y: 80, width: 60, height: 990)
        // Sized for 52pt icons, so the panel stands 12pt further out than the 60pt bar.
        let geometry = Self.geometry(edge: edge, bar: bar)
        let raised = DockPanelPlacementResolver.frame(tiles: 2, placement: .free(fraction: 0.5), geometry: geometry)
        #expect(raised.width == 72)
        #expect(!raised.intersects(bar))
        if edge == .left {
            #expect(abs(raised.minX - (5 + 72 + 8)) < 0.001)
        } else {
            #expect(abs(raised.maxX - (1710 - 5 - 72 - 8)) < 0.001)
        }
    }

    @Test
    func `two corner panels share an edge without overlapping when neither fits beside the Dock`() {
        let geometry = Self.geometry(bar: CGRect(x: 10, y: 5, width: 1690, height: 72))
        let tiles = DockPanelPlacementResolver.fittingTiles(
            requested: 6, minimum: 6, placement: .dockTrailing, allowsAlternateEnd: false, geometry: geometry)
        let usage = DockPanelPlacementResolver.frame(
            tiles: tiles, placement: .dockTrailing, allowsAlternateEnd: false, geometry: geometry)
        let other = DockPanelPlacementResolver.frame(
            tiles: tiles, placement: .dockLeading, allowsAlternateEnd: false, geometry: geometry)
        #expect(tiles == 6)
        #expect(!usage.intersects(other))

        let narrow = DockGeometry(
            screenFrame: CGRect(x: 0, y: 0, width: 600, height: 400),
            visibleFrame: CGRect(x: 0, y: 0, width: 600, height: 400),
            preferences: DockPreferences(tileSize: 52),
            dockBarFrame: CGRect(x: 10, y: 5, width: 580, height: 72))
        let narrowTiles = DockPanelPlacementResolver.fittingTiles(
            requested: 6, minimum: 6, placement: .dockTrailing, allowsAlternateEnd: false, geometry: narrow)
        let right = DockPanelPlacementResolver.frame(
            tiles: narrowTiles, placement: .dockTrailing, allowsAlternateEnd: false, geometry: narrow)
        let left = DockPanelPlacementResolver.frame(
            tiles: narrowTiles, placement: .dockLeading, allowsAlternateEnd: false, geometry: narrow)
        #expect(narrowTiles < 6)
        #expect(!right.intersects(left))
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
