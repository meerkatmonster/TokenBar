import CoreGraphics
import Foundation
import Testing
@testable import TokenBarDock

/// Replays what the panels see while the Mac logs in and the Dock builds itself, and what follows:
/// Dock restarts, icon size changes, items added and removed, displays sleeping, and Accessibility
/// granted late. Numbers are from the 2026-12-01 incident: a 1710×1107 built-in display, 30pt icons,
/// and a resting Dock that Accessibility reports at (499, 1053, 712×44).
@MainActor
struct DockLoginSequenceTests {
    static let screen = DockScreen(
        id: 1,
        frame: CGRect(x: 0, y: 0, width: 1710, height: 1107),
        visibleFrame: CGRect(x: 0, y: 59, width: 1710, height: 1015))
    /// The resting Dock as Accessibility reports it (top-left origin).
    static let finalBar = CGRect(x: 499, y: 1053, width: 712, height: 44)
    static let preferences = DockPreferences(tileSize: 30, edge: .bottom, autohide: false)

    /// Eight widgets in priority order, CPU and memory first.
    static let widgets: [DockWidgetKind] = [.cpu, .memory, .temperature, .network, .calendar, .clock, .gpu, .disk]

    /// The usage panel as the app configures it with the widget strip on: 6 tiles, shrinking when
    /// crowded, trailing end, never moving to the strip's end.
    static let usage = DockPanelConfiguration(
        widthInTiles: 6,
        placement: .dockTrailing,
        allowsAlternateEnd: false,
        shrinksWhenCrowded: true,
        minimumTileSize: 0)

    private static func read(
        _ tracker: DockGeometryTracker,
        _ bar: CGRect?,
        at now: TimeInterval,
        preferences: DockPreferences = preferences,
        screens: [DockScreen] = [screen])
        -> DockGeometry?
    {
        tracker.geometry(observedTopLeftBar: bar, preferences: preferences, screens: screens, now: now)
    }

    /// The usage panel's frame for a geometry, as ``DockPanelController`` computes it.
    static func usageFrame(_ geometry: DockGeometry) -> CGRect {
        let tiles = DockPanelPlacementResolver.fittingTiles(
            requested: self.usage.widthInTiles,
            minimum: 1,
            placement: self.usage.placement,
            allowsAlternateEnd: self.usage.allowsAlternateEnd,
            geometry: geometry)
        return DockPanelPlacementResolver.frame(
            tiles: tiles,
            placement: self.usage.placement,
            allowsAlternateEnd: self.usage.allowsAlternateEnd,
            geometry: geometry)
    }

    /// Where the panels belong once the Dock is read: what the app showed after its relaunch.
    static func expectCorrect(_ geometry: DockGeometry?) throws {
        let geometry = try #require(geometry)
        #expect(geometry.dockBarFrame == CGRect(x: 499, y: 5, width: 712, height: 44))
        #expect(geometry.preferences.tileSize == 30)
        #expect(self.usageFrame(geometry) == CGRect(x: 1219, y: 5, width: 203, height: 42))
        #expect(DockPanelPlacementResolver.availableWidgetLength(placement: .dockLeading, geometry: geometry) == 483)
        // All eight widgets fit beside the Dock again.
        #expect(DockWidgetLayout.visible(self.widgets, availableLength: 483, metrics: geometry.metrics) == self.widgets)
        let strip = DockPanelPlacementResolver.frame(
            length: 339,
            placement: .dockLeading,
            allowsAlternateEnd: false,
            geometry: geometry)
        #expect(strip == CGRect(x: 152, y: 5, width: 339, height: 42))
    }

    @Test
    func `without a Dock frame the panels park in the corners at their narrowest, as seen after the reboot`() throws {
        let geometry = try #require(Self.read(DockGeometryTracker(), nil, at: 0))
        #expect(geometry.dockBarFrame == nil)
        #expect(Self.usageFrame(geometry) == CGRect(x: 1660, y: 5, width: 42, height: 42))
        // A short strip: the three-tile budget, room for CPU and memory only, in the leading corner.
        let budget = DockPanelPlacementResolver.availableWidgetLength(placement: .dockLeading, geometry: geometry)
        #expect(budget == 106)
        let visible = DockWidgetLayout.visible(Self.widgets, availableLength: budget, metrics: geometry.metrics)
        #expect(visible == [.cpu, .memory])
        let strip = DockPanelPlacementResolver.frame(
            length: DockWidgetLayout.length(for: visible, metrics: geometry.metrics),
            placement: .dockLeading,
            allowsAlternateEnd: false,
            geometry: geometry)
        // (8, 1060, 74×42) in Accessibility's top-left coordinates, as observed; the window server
        // rounds the 73.8pt strip to whole points.
        let rounded = CGRect(
            x: strip.minX.rounded(), y: strip.minY.rounded(),
            width: strip.width.rounded(), height: strip.height.rounded())
        #expect(rounded == CGRect(x: 8, y: 5, width: 74, height: 42))
    }

    @Test
    func `the login sequence ends with the panels beside the Dock`() throws {
        let tracker = DockGeometryTracker()
        // No Dock process, then no Accessibility answer: no frame.
        #expect(Self.read(tracker, nil, at: 0)?.dockBarFrame == nil)
        #expect(Self.read(tracker, nil, at: 2)?.dockBarFrame == nil)
        // Odd frames while the Dock builds itself: wider than the screen, too thin to be a Dock.
        #expect(Self.read(tracker, CGRect(x: -200, y: 1053, width: 2400, height: 44), at: 4)?.dockBarFrame == nil)
        #expect(Self.read(tracker, CGRect(x: 855, y: 1096, width: 4, height: 1), at: 6)?.dockBarFrame == nil)
        // A few tiles so far: a real, short Dock, followed at once.
        let partial = try #require(Self.read(tracker, CGRect(x: 760, y: 1053, width: 190, height: 44), at: 8))
        #expect(partial.dockBarFrame?.width == 190)
        // The final frame.
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 10))
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 12))
    }

    @Test
    func `a frame no Dock can have is not kept through the grace period`() throws {
        let tracker = DockGeometryTracker()
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 0))
        // Rejected frames read as gaps: the last good frame stays, never the odd one.
        let wide = Self.read(tracker, CGRect(x: -100, y: 1053, width: 2000, height: 44), at: 1)
        #expect(wide?.dockBarFrame == CGRect(x: 499, y: 5, width: 712, height: 44))
        let thick = Self.read(tracker, CGRect(x: 499, y: 400, width: 712, height: 700), at: 2)
        #expect(thick?.dockBarFrame == CGRect(x: 499, y: 5, width: 712, height: 44))
    }

    @Test
    func `a thin Dock seen while it builds cannot latch a smaller panel size`() throws {
        let tracker = DockGeometryTracker()
        // Two identical, thin, resting frames: the Dock looks as if it shrank its icons to fit.
        let thin = CGRect(x: 499, y: 1067, width: 712, height: 30)
        _ = Self.read(tracker, thin, at: 0)
        let shrunk = try #require(Self.read(tracker, thin, at: 2))
        #expect(shrunk.preferences.tileSize < 30)
        // The real resting Dock is reported 2pt thicker than the icon size gives (44 against 42).
        // That is full size, not magnification: two readings restore the configured size.
        _ = Self.read(tracker, Self.finalBar, at: 4)
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 6))
    }

    @Test
    func `a magnified Dock still never counts as its resting size`() throws {
        let tracker = DockGeometryTracker()
        let magnified = CGRect(x: 420, y: 1013, width: 870, height: 84)
        _ = Self.read(tracker, magnified, at: 0)
        let geometry = try #require(Self.read(tracker, magnified, at: 2))
        #expect(geometry.preferences.tileSize == 30)
    }

    @Test
    func `a Dock restart is followed once the new Dock answers`() throws {
        let tracker = DockGeometryTracker()
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 0))
        // The Dock quits: briefly the last frame holds, then the panels fall back.
        #expect(Self.read(tracker, nil, at: 3)?.dockBarFrame != nil)
        let gone = Self.read(tracker, nil, at: 3 + DockGeometryTracker.accessibilityGracePeriod + 1)
        #expect(gone?.dockBarFrame == nil)
        // The new Dock builds itself and settles; the panels follow its first good frame.
        #expect(Self.read(tracker, CGRect(x: 830, y: 1053, width: 50, height: 44), at: 16)?.dockBarFrame?.width == 50)
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 18))
    }

    @Test
    func `a new icon size resizes the panels at once`() throws {
        let tracker = DockGeometryTracker()
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 0))
        let bigger = DockPreferences(tileSize: 48, edge: .bottom, autohide: false)
        let bar = CGRect(x: 380, y: 1031, width: 950, height: 66)
        let geometry = try #require(Self.read(tracker, bar, at: 2, preferences: bigger))
        #expect(geometry.preferences.tileSize == 48)
        #expect(geometry.dockBarFrame == CGRect(x: 380, y: 5, width: 950, height: 66))
    }

    @Test
    func `adding and removing Dock items moves the panels with the Dock's ends`() throws {
        let tracker = DockGeometryTracker()
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 0))
        let longer = try #require(Self.read(tracker, CGRect(x: 465, y: 1053, width: 780, height: 44), at: 2))
        #expect(Self.usageFrame(longer).minX == 465 + 780 + DockPanelPlacementResolver.dockGap)
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 4))
    }

    @Test
    func `displays sleeping and waking bring the panels back to the Dock`() throws {
        let tracker = DockGeometryTracker()
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 0))
        // Asleep: no screens and no Dock frame.
        #expect(Self.read(tracker, nil, at: 60, screens: []) == nil)
        // Awake: the first reading puts everything back.
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 62))
    }

    @Test
    func `Accessibility granted late is followed by the next read`() throws {
        let tracker = DockGeometryTracker()
        for second in stride(from: 0, through: 300, by: 2) {
            #expect(Self.read(tracker, nil, at: TimeInterval(second))?.dockBarFrame == nil)
        }
        try Self.expectCorrect(Self.read(tracker, Self.finalBar, at: 302))
    }

    @Test
    func `panels reach the Dock when the Dock refuses this process, as after the reboot`() async throws {
        let fake = DockBarReaderTests.FakeSystem()
        let reader = DockBarReader(system: fake.system)
        let tracker = DockGeometryTracker()
        let preferences = Self.preferences
        let monitor = DockGeometryMonitor(
            read: {
                let result = reader.read()
                return DockGeometryMonitor.Reading(
                    topLeftBar: result.read.frame,
                    preferences: preferences,
                    failure: result.read.failure)
            },
            resolve: { reading in
                tracker.geometry(
                    observedTopLeftBar: reading.topLeftBar,
                    preferences: reading.preferences,
                    screens: [Self.screen],
                    now: ProcessInfo.processInfo.systemUptime)
            },
            stopReading: { reader.stop() })
        let controller = DockPanelController(content: .usage, configuration: Self.usage, geometryMonitor: monitor)
        controller.show()
        defer { controller.hide() }

        let expected = CGRect(x: 1219, y: 5, width: 203, height: 42)
        for _ in 0..<400 where controller.frame != expected {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(controller.frame == expected)
        #expect(reader.usesHelper)
        controller.hide()
        for _ in 0..<400 where fake.helpersStopped == 0 {
            try? await Task.sleep(for: .milliseconds(5))
        }
        #expect(fake.helpersStopped == 1)
    }

    @Test
    func `implausible frames are recognised`() {
        let screens = [Self.screen.frame]
        let tooLong = CGRect(x: 0, y: 5, width: 1720, height: 44)
        #expect(DockBarPlausibility.rejection(of: tooLong, screenFrames: screens, edge: .bottom) == .longerThanScreens)
        #expect(DockBarPlausibility.rejection(
            of: CGRect(x: 0, y: 5, width: 700, height: 2), screenFrames: screens, edge: .bottom) == .tooThin)
        #expect(DockBarPlausibility.rejection(
            of: CGRect(x: 0, y: 5, width: 700, height: 700), screenFrames: screens, edge: .bottom) == .tooThick)
        // A Dock as long as the screen is wide is a long Dock, not an odd frame.
        #expect(DockBarPlausibility.rejection(
            of: CGRect(x: 0, y: 5, width: 1710, height: 44), screenFrames: screens, edge: .bottom) == nil)
        #expect(DockBarPlausibility.rejection(
            of: CGRect(x: 5, y: 100, width: 44, height: 900), screenFrames: screens, edge: .left) == nil)
        #expect(DockBarPlausibility.rejection(
            of: CGRect(x: 5, y: 0, width: 44, height: 1200), screenFrames: screens, edge: .left) == .longerThanScreens)
    }
}
