import CoreGraphics
import Testing
@testable import TokenBarDock

struct DockGeometryTests {
    private static let screen = CGRect(x: 0, y: 0, width: 1710, height: 1107)

    @Test
    func `a resting Dock is corrected for the Accessibility inset`() throws {
        // Accessibility reports the bar 10pt above the screen edge; it is drawn 5pt above it.
        let observed = CGRect(x: 178, y: 10, width: 1354, height: 72)
        let resolution = try #require(DockBarResolver.resolve(
            observed: observed,
            screenFrames: [Self.screen],
            edge: .bottom,
            knownMargin: nil))
        #expect(resolution.isAtRest)
        #expect(resolution.margin == 5)
        #expect(resolution.restingFrame == CGRect(x: 178, y: 5, width: 1354, height: 72))
    }

    @Test
    func `a hidden Dock is projected back to its resting position`() throws {
        // Full-screen Space: the bar is reported just below the screen.
        let observed = CGRect(x: 178, y: -72, width: 1354, height: 72)
        let remembered = try #require(DockBarResolver.resolve(
            observed: observed,
            screenFrames: [Self.screen],
            edge: .bottom,
            knownMargin: 6))
        #expect(!remembered.isAtRest)
        #expect(remembered.restingFrame == CGRect(x: 178, y: 6, width: 1354, height: 72))

        let assumed = try #require(DockBarResolver.resolve(
            observed: observed,
            screenFrames: [Self.screen],
            edge: .bottom,
            knownMargin: nil))
        #expect(assumed.restingFrame.minY == DockPanelPlacementResolver.fallbackEdgeMargin)
    }

    @Test
    func `the Dock is attributed to the screen whose edge it sits on`() throws {
        let external = CGRect(x: 1710, y: 0, width: 2560, height: 1440)
        let observed = CGRect(x: 1710 + 600, y: 10, width: 1360, height: 72)
        let resolution = try #require(DockBarResolver.resolve(
            observed: observed,
            screenFrames: [Self.screen, external],
            edge: .bottom,
            knownMargin: nil))
        #expect(resolution.screenIndex == 1)
    }

    @Test
    func `a hidden Dock above a lower display still belongs to the upper display`() throws {
        // Displays stacked vertically: the hidden bar falls inside the lower display's frame.
        let lower = CGRect(x: 0, y: -1440, width: 2560, height: 1440)
        let observed = CGRect(x: 178, y: -72, width: 1354, height: 72)
        let resolution = try #require(DockBarResolver.resolve(
            observed: observed,
            screenFrames: [Self.screen, lower],
            edge: .bottom,
            knownMargin: nil))
        #expect(resolution.screenIndex == 0)
        #expect(!resolution.isAtRest)
    }

    @Test
    func `a right Dock measures its margin from the right screen edge`() throws {
        let observed = CGRect(x: 1710 - 82, y: 300, width: 72, height: 500)
        let resolution = try #require(DockBarResolver.resolve(
            observed: observed,
            screenFrames: [Self.screen],
            edge: .right,
            knownMargin: nil))
        #expect(resolution.margin == 5)
        #expect(resolution.restingFrame.maxX == 1705)
    }

    @Test
    func `a Dock frame that matches no screen is ignored`() {
        let observed = CGRect(x: 9000, y: 10, width: 400, height: 72)
        #expect(DockBarResolver.resolve(
            observed: observed,
            screenFrames: [Self.screen],
            edge: .bottom,
            knownMargin: nil) == nil)
    }

    @Test
    func `reserved thickness follows the Dock edge`() {
        let bottom = DockGeometry(
            screenFrame: Self.screen,
            visibleFrame: CGRect(x: 0, y: 78, width: 1710, height: 995),
            preferences: DockPreferences(edge: .bottom))
        let right = DockGeometry(
            screenFrame: Self.screen,
            visibleFrame: CGRect(x: 0, y: 0, width: 1632, height: 1073),
            preferences: DockPreferences(edge: .right))
        #expect(bottom.reservedThickness == 78)
        #expect(right.reservedThickness == 78)
    }

    @Test
    func `tile sizes outside the Dock's range fall back to something drawable`() {
        #expect(DockPreferences.sanitizedTileSize(nil) == DockPreferences.defaultTileSize)
        #expect(DockPreferences.sanitizedTileSize(.nan) == DockPreferences.defaultTileSize)
        #expect(DockPreferences.sanitizedTileSize(4) == 16)
        #expect(DockPreferences.sanitizedTileSize(900) == 160)
        #expect(DockPreferences.sanitizedTileSize(52) == 52)
    }

    @MainActor
    @Test
    func `accessibility frames flip from a top left origin to AppKit's bottom left`() {
        let converted = DockAccessibility.convertToAppKit(
            CGRect(x: 178, y: 1025, width: 1354, height: 72),
            primaryScreenHeight: 1107)
        #expect(converted == CGRect(x: 178, y: 10, width: 1354, height: 72))
    }
}
