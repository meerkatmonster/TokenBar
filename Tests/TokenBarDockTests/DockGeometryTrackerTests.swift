import CoreGraphics
import Foundation
import Testing
@testable import TokenBarDock

@MainActor
struct DockGeometryTrackerTests {
    private static let primary = DockScreen(
        id: 1,
        frame: CGRect(x: 0, y: 0, width: 1440, height: 900),
        visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))
    private static let secondary = DockScreen(
        id: 2,
        frame: CGRect(x: 1440, y: 0, width: 1920, height: 1080),
        visibleFrame: CGRect(x: 1440, y: 0, width: 1920, height: 1055))

    /// A bottom Dock bar as Accessibility reports it (top-left origin on the primary screen), given
    /// its AppKit frame.
    private static func reported(_ appKit: CGRect) -> CGRect {
        CGRect(x: appKit.minX, y: self.primary.frame.height - appKit.maxY, width: appKit.width, height: appKit.height)
    }

    private static func read(
        _ tracker: DockGeometryTracker,
        bar: CGRect?,
        tileSize: CGFloat = 48,
        screens: [DockScreen] = [primary, secondary],
        at now: TimeInterval = 0)
        -> DockGeometry?
    {
        tracker.geometry(
            observedTopLeftBar: bar.map(Self.reported),
            preferences: DockPreferences(tileSize: tileSize, autohide: true),
            screens: screens,
            now: now)
    }

    @Test
    func `a long Dock that shrank its icons sizes the panels from its resting thickness`() throws {
        let tracker = DockGeometryTracker()
        // Set to 128pt icons, but the Dock is too long for that and rests 52pt thick.
        let bar = CGRect(x: 100, y: 10, width: 1240, height: 52)
        let first = Self.read(tracker, bar: bar, tileSize: 128)
        #expect(first?.preferences.tileSize == 128)
        let second = Self.read(tracker, bar: bar, tileSize: 128, at: 2)
        let tileSize = try #require(second?.preferences.tileSize)
        #expect(abs(tileSize - 52 * 13 / 18) < 0.001)
        #expect(abs((second?.metrics.thickness ?? 0) - 52) <= 1)

        // A new icon size starts over from the setting.
        #expect(Self.read(tracker, bar: bar, tileSize: 40, at: 4)?.preferences.tileSize == 40)
    }

    @Test
    func `magnified and one off frames never change the panel size`() {
        let tracker = DockGeometryTracker()
        let magnified = CGRect(x: 100, y: 10, width: 1000, height: 120)
        _ = Self.read(tracker, bar: magnified)
        #expect(Self.read(tracker, bar: magnified, at: 1)?.preferences.tileSize == 48)

        let resting = CGRect(x: 100, y: 10, width: 1000, height: 52)
        _ = Self.read(tracker, bar: resting, at: 2)
        let settled = Self.read(tracker, bar: resting, at: 3)?.preferences.tileSize
        // One frame caught mid-animation is not enough to replace a settled reading.
        let animating = CGRect(x: 100, y: 10, width: 1000, height: 30)
        #expect(Self.read(tracker, bar: animating, at: 4)?.preferences.tileSize == settled)
        #expect(Self.read(tracker, bar: resting, at: 5)?.preferences.tileSize == settled)
    }

    @Test
    func `a short Accessibility gap keeps the Dock on its display`() throws {
        let tracker = DockGeometryTracker()
        let bar = CGRect(x: 2000, y: 10, width: 600, height: 66)
        let good = try #require(Self.read(tracker, bar: bar, at: 100))
        #expect(good.screenFrame == Self.secondary.frame)

        let gap = try #require(Self.read(tracker, bar: nil, at: 105))
        #expect(gap.screenFrame == Self.secondary.frame)
        #expect(gap.dockBarFrame == good.dockBarFrame)

        // A long failure drops the stale frame but not the display.
        let late = 100 + DockGeometryTracker.accessibilityGracePeriod + 1
        let long = try #require(Self.read(tracker, bar: nil, at: late))
        #expect(long.screenFrame == Self.secondary.frame)
        #expect(long.dockBarFrame == nil)
    }

    @Test
    func `a gap after the Dock's display goes away falls back to the primary display`() throws {
        let tracker = DockGeometryTracker()
        _ = Self.read(tracker, bar: CGRect(x: 2000, y: 10, width: 600, height: 66), at: 0)
        let after = try #require(Self.read(tracker, bar: nil, screens: [Self.primary], at: 1))
        #expect(after.screenFrame == Self.primary.frame)
        #expect(after.dockBarFrame == nil)

        // A display that changed shape is re-evaluated as well.
        let reshaped = DockScreen(
            id: 2,
            frame: CGRect(x: 1440, y: 0, width: 1080, height: 1920),
            visibleFrame: CGRect(x: 1440, y: 0, width: 1080, height: 1895))
        _ = Self.read(tracker, bar: CGRect(x: 2000, y: 10, width: 600, height: 66), at: 2)
        let rotated = try #require(Self.read(tracker, bar: nil, screens: [Self.primary, reshaped], at: 3))
        #expect(rotated.dockBarFrame == nil)
    }

    @Test
    func `a resting margin learned on one display is not applied to another`() throws {
        let tracker = DockGeometryTracker()
        // At rest on the primary display, 20pt up: a 15pt margin once the inset is taken off.
        _ = Self.read(tracker, bar: CGRect(x: 100, y: 20, width: 800, height: 66))
        // Hidden below the secondary display: it uses the fallback margin, not the primary's.
        let hidden = try #require(Self.read(tracker, bar: CGRect(x: 2000, y: -70, width: 600, height: 66), at: 1))
        #expect(hidden.screenFrame == Self.secondary.frame)
        #expect(hidden.dockBarFrame?.minY == DockPanelPlacementResolver.fallbackEdgeMargin)
        // Hidden below the primary display: its own margin comes back.
        let primaryHidden = try #require(Self.read(tracker, bar: CGRect(x: 100, y: -70, width: 800, height: 66), at: 2))
        #expect(primaryHidden.dockBarFrame?.minY == 15)
    }
}
