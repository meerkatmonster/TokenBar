import CoreGraphics
import Testing
@testable import TokenBarDock

struct DockGeometrySimulationTests {
    private static let screen = CGRect(x: -1440, y: 120, width: 1440, height: 900)

    private static func geometry(edge: DockEdge) -> DockGeometry {
        DockGeometry(
            screenFrame: self.screen,
            visibleFrame: self.screen,
            preferences: DockPreferences(tileSize: 48, edge: edge, autohide: false))
    }

    @Test
    func `a simulated bottom dock lies along the bottom edge`() throws {
        let simulated = Self.geometry(edge: .bottom).simulatingDock(tileSize: 64)
        let bar = try #require(simulated.dockBarFrame)
        #expect(simulated.preferences.tileSize == 64)
        #expect(simulated.preferences.edge == .bottom)
        #expect(bar.width > bar.height)
        #expect(bar.height == 84)
        #expect(bar.minY == Self.screen.minY + 5)
        #expect(bar.midX == Self.screen.midX)
        #expect(bar.width <= Self.screen.width - 80)
    }

    @Test(arguments: [DockEdge.left, .right])
    func `a simulated side dock runs down its own edge`(edge: DockEdge) throws {
        let simulated = Self.geometry(edge: edge).simulatingDock(tileSize: 32)
        let bar = try #require(simulated.dockBarFrame)
        #expect(simulated.preferences.edge == edge)
        #expect(bar.height > bar.width)
        #expect(bar.width == 52)
        #expect(bar.midY == Self.screen.midY)
        #expect(bar.height <= Self.screen.height - 80)
        if edge == .left {
            #expect(bar.minX == Self.screen.minX + 5)
        } else {
            #expect(bar.maxX == Self.screen.maxX - 5)
        }
    }

    @Test
    func `a long simulated dock is capped by the screen`() throws {
        let bar = try #require(Self.geometry(edge: .right).simulatingDock(tileSize: 128).dockBarFrame)
        #expect(bar.height == Self.screen.height - 80)
    }
}
