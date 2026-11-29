import AppKit
import ApplicationServices

public enum DockEdge: String, Equatable, Sendable {
    case bottom
    case left
    case right

    public var isHorizontal: Bool {
        self == .bottom
    }
}

/// The user's Dock settings, read from the `com.apple.dock` preferences domain.
public struct DockPreferences: Equatable, Sendable {
    public var tileSize: CGFloat
    public var edge: DockEdge
    public var autohide: Bool

    public static let defaultTileSize: CGFloat = 48
    public static let changedNotification = Notification.Name("com.apple.dock.prefchanged")

    public init(tileSize: CGFloat = Self.defaultTileSize, edge: DockEdge = .bottom, autohide: Bool = false) {
        self.tileSize = tileSize
        self.edge = edge
        self.autohide = autohide
    }

    public static func current() -> DockPreferences {
        let domain = "com.apple.dock" as CFString
        CFPreferencesAppSynchronize(domain)
        let tileSize = (CFPreferencesCopyAppValue("tilesize" as CFString, domain) as? NSNumber)
            .map { CGFloat($0.doubleValue) }
        let orientation = CFPreferencesCopyAppValue("orientation" as CFString, domain) as? String
        let autohide = (CFPreferencesCopyAppValue("autohide" as CFString, domain) as? NSNumber)?.boolValue
        return DockPreferences(
            tileSize: Self.sanitizedTileSize(tileSize),
            edge: orientation.flatMap(DockEdge.init(rawValue:)) ?? .bottom,
            autohide: autohide ?? false)
    }

    static func sanitizedTileSize(_ value: CGFloat?) -> CGFloat {
        guard let value, value.isFinite else { return Self.defaultTileSize }
        return min(160, max(16, value))
    }
}

/// Sizes that make the panel line up with the system Dock. Everything scales with the Dock's icon
/// size: measured on macOS 27, the Dock bar is 72pt thick at 52pt icons and 52pt thick at 38pt
/// icons, so its padding is a fixed share of the icon size rather than a fixed number of points.
public struct DockPanelMetrics: Equatable, Sendable {
    public var tileSize: CGFloat

    public init(tileSize: CGFloat) {
        self.tileSize = tileSize
    }

    public static let referenceTileSize: CGFloat = 52

    /// The icon size of a Dock bar `thickness` points thick: the inverse of ``thickness``.
    public static func tileSize(forThickness thickness: CGFloat) -> CGFloat {
        thickness * 13 / 18
    }

    /// Scale applied to fonts and insets so the content tracks the Dock size setting.
    public var scale: CGFloat {
        self.tileSize / Self.referenceTileSize
    }

    /// Space between an icon and the edge of the Dock bar: 10pt at the reference size.
    public var barPadding: CGFloat {
        self.tileSize * 5 / 26
    }

    /// Space between neighbouring icons: 4pt at the reference size.
    public var tileSpacing: CGFloat {
        self.tileSize / 13
    }

    /// Thickness of the Dock bar across its short axis.
    public var thickness: CGFloat {
        (self.tileSize + self.barPadding * 2).rounded()
    }

    public var cornerRadius: CGFloat {
        (self.thickness * 0.3).rounded()
    }

    /// Length along the Dock axis for a panel that is `tiles` Dock icons wide.
    public func length(tiles: Int) -> CGFloat {
        let count = CGFloat(max(1, tiles))
        return (count * self.tileSize + (count - 1) * self.tileSpacing + self.barPadding * 2).rounded()
    }

    public func size(tiles: Int, edge: DockEdge) -> CGSize {
        let length = self.length(tiles: tiles)
        return edge.isHorizontal
            ? CGSize(width: length, height: self.thickness)
            : CGSize(width: self.thickness, height: length)
    }
}

/// Where the Dock is right now, in AppKit screen coordinates (origin bottom-left).
public struct DockGeometry: Equatable, Sendable {
    public var screenFrame: CGRect
    public var visibleFrame: CGRect
    /// The Dock's settings, except that ``DockPreferences/tileSize`` is the icon size the Dock draws
    /// at rest: smaller than the setting when a long Dock has shrunk its icons to fit.
    public var preferences: DockPreferences
    /// The Dock bar's frame when Accessibility access allows reading it; nil otherwise.
    public var dockBarFrame: CGRect?

    public init(
        screenFrame: CGRect,
        visibleFrame: CGRect,
        preferences: DockPreferences,
        dockBarFrame: CGRect? = nil)
    {
        self.screenFrame = screenFrame
        self.visibleFrame = visibleFrame
        self.preferences = preferences
        self.dockBarFrame = dockBarFrame
    }

    public var metrics: DockPanelMetrics {
        DockPanelMetrics(tileSize: self.preferences.tileSize)
    }

    /// Space the Dock reserves along its edge on this screen. Zero when the Dock is hidden or elsewhere.
    public var reservedThickness: CGFloat {
        switch self.preferences.edge {
        case .bottom: self.visibleFrame.minY - self.screenFrame.minY
        case .left: self.visibleFrame.minX - self.screenFrame.minX
        case .right: self.screenFrame.maxX - self.visibleFrame.maxX
        }
    }
}

@MainActor
public enum DockGeometryReader {
    private static let tracker = DockGeometryTracker()

    /// Reads the Dock now, blocking on Accessibility. Panels use ``DockGeometryMonitor``, which makes
    /// that call off the main thread; this is for one-off reads such as the demo's simulated Dock.
    public static func current(preferences: DockPreferences = .current()) -> DockGeometry? {
        self.tracker.geometry(observedTopLeftBar: DockAccessibility.dockBarTopLeftFrame(), preferences: preferences)
    }
}

/// A display as Dock geometry needs it.
public struct DockScreen: Equatable, Sendable {
    /// The display's `CGDirectDisplayID`, which outlives rearrangements and resolution changes.
    public var id: UInt32
    public var frame: CGRect
    public var visibleFrame: CGRect

    public init(id: UInt32, frame: CGRect, visibleFrame: CGRect) {
        self.id = id
        self.frame = frame
        self.visibleFrame = visibleFrame
    }

    @MainActor
    static var current: [DockScreen] {
        NSScreen.screens.enumerated().map { index, screen in
            let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
            return DockScreen(
                id: number?.uint32Value ?? UInt32(index),
                frame: screen.frame,
                visibleFrame: screen.visibleFrame)
        }
    }
}

/// Turns Accessibility readings into ``DockGeometry``, remembering what earlier readings showed.
///
/// It remembers, per display and Dock edge, the gap a resting Dock leaves at the screen edge (reused
/// while the Dock is hidden and its reported frame sits off-screen) and the bar's resting thickness
/// (a long Dock shrinks its icons below the configured size). It also keeps the last good reading
/// through short Accessibility failures, so panels stay on the Dock's display instead of jumping to
/// the primary one and back.
@MainActor
public final class DockGeometryTracker {
    /// How long a failed Accessibility read may reuse the last good Dock frame.
    public static let accessibilityGracePeriod: TimeInterval = 10

    private struct Key: Hashable {
        var edge: DockEdge
        var display: UInt32
    }

    private struct Thickness {
        /// The configured icon size the readings were taken at.
        var configuredTileSize: CGFloat
        /// A thickness seen at rest twice in a row, so not a frame caught mid-animation.
        var accepted: CGFloat?
        /// The latest thickness seen at rest, waiting for a second reading to agree.
        var candidate: CGFloat?
    }

    private struct LastReading {
        var key: Key
        var screen: DockScreen
        var restingFrame: CGRect
        var time: TimeInterval
    }

    private var restingMargins: [Key: CGFloat] = [:]
    private var thicknesses: [Key: Thickness] = [:]
    private var lastReading: LastReading?

    public init() {}

    func geometry(observedTopLeftBar: CGRect?, preferences: DockPreferences) -> DockGeometry? {
        self.geometry(
            observedTopLeftBar: observedTopLeftBar,
            preferences: preferences,
            screens: DockScreen.current,
            now: ProcessInfo.processInfo.systemUptime)
    }

    /// Builds the geometry from a Dock bar frame already read through Accessibility (top-left origin
    /// on the primary screen, the first of `screens`), or nil when it could not be read.
    func geometry(
        observedTopLeftBar: CGRect?,
        preferences: DockPreferences,
        screens: [DockScreen],
        now: TimeInterval)
        -> DockGeometry?
    {
        guard let primary = screens.first else { return nil }
        let edge = preferences.edge

        if let observedTopLeftBar {
            let observed = DockAccessibility.convertToAppKit(
                observedTopLeftBar,
                primaryScreenHeight: primary.frame.height)
            let frames = screens.map(\.frame)
            // Pick the display first, so the margin remembered for that display is the one applied.
            if let first = DockBarResolver.resolve(
                observed: observed,
                screenFrames: frames,
                edge: edge,
                knownMargin: nil)
            {
                let screen = screens[first.screenIndex]
                let key = Key(edge: edge, display: screen.id)
                let resolved = DockBarResolver.resolve(
                    observed: observed,
                    screenFrames: frames,
                    edge: edge,
                    knownMargin: self.restingMargins[key]) ?? first
                if resolved.isAtRest {
                    self.restingMargins[key] = resolved.margin
                }
                self.lastReading = LastReading(key: key, screen: screen, restingFrame: resolved.restingFrame, time: now)
                return DockGeometry(
                    screenFrame: screen.frame,
                    visibleFrame: screen.visibleFrame,
                    preferences: self.effectivePreferences(
                        preferences,
                        key: key,
                        observedThickness: edge.isHorizontal ? observed.height : observed.width,
                        isAtRest: resolved.isAtRest),
                    dockBarFrame: resolved.restingFrame)
            }
        }

        // No usable reading. Briefly keep the last one while its display is still there unchanged:
        // Accessibility fails now and then, and an auto-hiding Dock or a display rearrangement can
        // leave it with nothing to report for a moment.
        if let last = self.lastReading, last.key.edge == edge,
           let screen = screens.first(where: { $0.id == last.screen.id }), screen.frame == last.screen.frame
        {
            if now - last.time <= Self.accessibilityGracePeriod {
                return DockGeometry(
                    screenFrame: screen.frame,
                    visibleFrame: screen.visibleFrame,
                    preferences: self.effectivePreferences(preferences, key: last.key),
                    dockBarFrame: last.restingFrame)
            }
        }

        // Without the real frame, the Dock is on the display that reserves space along its edge, or
        // else still on the display it was last seen on.
        let lastScreen = self.lastReading.flatMap { last in
            last.key.edge == edge ? screens.first(where: { $0.id == last.screen.id }) : nil
        }
        let screen = Self.reservingScreen(screens: screens, edge: edge) ?? lastScreen ?? primary
        return DockGeometry(
            screenFrame: screen.frame,
            visibleFrame: screen.visibleFrame,
            preferences: self.effectivePreferences(preferences, key: Key(edge: edge, display: screen.id)),
            dockBarFrame: nil)
    }

    /// The preferences with `tileSize` set to the size the Dock actually draws its icons at: the
    /// configured size, or smaller once a long Dock has visibly shrunk them to fit.
    ///
    /// A thickness counts only when the bar was at rest in two readings in a row, so a frame caught
    /// mid-animation is not used. A thicker bar than the configured size gives is magnification,
    /// which is transient and never counts.
    private func effectivePreferences(
        _ preferences: DockPreferences,
        key: Key,
        observedThickness: CGFloat? = nil,
        isAtRest: Bool = false)
        -> DockPreferences
    {
        let configured = preferences.tileSize
        var state = self.thicknesses[key] ?? Thickness(configuredTileSize: configured)
        if state.configuredTileSize != configured {
            // A new icon size makes earlier readings meaningless.
            state = Thickness(configuredTileSize: configured)
        }
        let configuredThickness = DockPanelMetrics(tileSize: configured).thickness
        if let observedThickness, isAtRest, observedThickness > 1, observedThickness <= configuredThickness + 1 {
            if let candidate = state.candidate, abs(candidate - observedThickness) <= 0.5 {
                state.accepted = observedThickness
            }
            state.candidate = observedThickness
        } else if observedThickness != nil {
            state.candidate = nil
        }
        self.thicknesses[key] = state

        var effective = preferences
        if let accepted = state.accepted {
            effective.tileSize = min(configured, DockPreferences.sanitizedTileSize(
                DockPanelMetrics.tileSize(forThickness: accepted)))
        }
        return effective
    }

    private static func reservingScreen(screens: [DockScreen], edge: DockEdge) -> DockScreen? {
        screens.first { screen in
            let geometry = DockGeometry(
                screenFrame: screen.frame,
                visibleFrame: screen.visibleFrame,
                preferences: DockPreferences(edge: edge))
            return geometry.reservedThickness > 1
        }
    }
}

/// Turns the Dock bar frame reported by Accessibility into the frame the Dock rests at.
///
/// A hidden Dock (auto-hide, or a full-screen Space) reports a frame slid off its screen edge. Its
/// extent along the edge is still right, so the bar is projected back to where it sits when shown.
public enum DockBarResolver {
    public struct Resolution: Equatable, Sendable {
        public var screenIndex: Int
        /// The Dock bar's frame when shown, in AppKit screen coordinates.
        public var restingFrame: CGRect
        /// Gap between the screen edge and the resting bar.
        public var margin: CGFloat
        /// True when the observed frame was fully on screen, so `margin` was measured rather than assumed.
        public var isAtRest: Bool
    }

    /// Accessibility reports the Dock bar this much further from the screen edge than it is drawn
    /// (measured on macOS 27: reported 10pt, drawn 5pt).
    public static let accessibilityInset: CGFloat = 5

    public static func resolve(
        observed: CGRect,
        screenFrames: [CGRect],
        edge: DockEdge,
        knownMargin: CGFloat?)
        -> Resolution?
    {
        // The Dock belongs to the screen it spans along its axis and whose edge it is closest to.
        let candidates = screenFrames.enumerated().filter { _, screen in
            edge.isHorizontal
                ? (screen.minX...screen.maxX).contains(observed.midX)
                : (screen.minY...screen.maxY).contains(observed.midY)
        }
        guard let (index, screen) = candidates.min(by: { lhs, rhs in
            abs(self.margin(of: observed, on: lhs.element, edge: edge))
                < abs(self.margin(of: observed, on: rhs.element, edge: edge))
        }) else { return nil }

        let observedMargin = self.margin(of: observed, on: screen, edge: edge)
        let isAtRest = observedMargin >= 0 && screen.contains(observed)
        let margin = isAtRest
            ? max(0, observedMargin - self.accessibilityInset)
            : (knownMargin ?? DockPanelPlacementResolver.fallbackEdgeMargin)

        var resting = observed
        switch edge {
        case .bottom: resting.origin.y = screen.minY + margin
        case .left: resting.origin.x = screen.minX + margin
        case .right: resting.origin.x = screen.maxX - margin - observed.width
        }
        return Resolution(screenIndex: index, restingFrame: resting, margin: margin, isAtRest: isAtRest)
    }

    private static func margin(of bar: CGRect, on screen: CGRect, edge: DockEdge) -> CGFloat {
        switch edge {
        case .bottom: bar.minY - screen.minY
        case .left: bar.minX - screen.minX
        case .right: screen.maxX - bar.maxX
        }
    }
}

/// Reads the Dock bar's frame through the Accessibility API. Optional: the panel still works
/// without access, it just cannot hug the Dock's end as the Dock grows and shrinks.
///
/// Not tied to the main actor: the read is a blocking IPC round trip to the Dock, so
/// ``DockGeometryMonitor`` makes it on a background queue.
public enum DockAccessibility {
    public static var isTrusted: Bool {
        AXIsProcessTrusted()
    }

    /// Shows the system prompt that sends the user to Privacy & Security > Accessibility.
    @discardableResult
    public static func requestAccess() -> Bool {
        let options = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        return AXIsProcessTrustedWithOptions(options)
    }

    static func dockBarFrame(primaryScreenHeight: CGFloat) -> CGRect? {
        self.dockBarTopLeftFrame().map { Self.convertToAppKit($0, primaryScreenHeight: primaryScreenHeight) }
    }

    /// The Dock bar's frame as Accessibility reports it: top-left origin on the primary screen.
    static func dockBarTopLeftFrame() -> CGRect? {
        guard self.isTrusted,
              let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
        else { return nil }

        let application = AXUIElementCreateApplication(dock.processIdentifier)
        // Never let a hung Dock stall the reader for long.
        AXUIElementSetMessagingTimeout(application, 0.25)

        var childrenValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(application, kAXChildrenAttribute as CFString, &childrenValue) == .success,
              let children = childrenValue as? [AXUIElement]
        else { return nil }

        for child in children {
            var roleValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleValue) == .success,
                  (roleValue as? String) == (kAXListRole as String),
                  let topLeftFrame = Self.frame(of: child)
            else { continue }
            guard topLeftFrame.width > 1, topLeftFrame.height > 1 else { return nil }
            return topLeftFrame
        }
        return nil
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        var positionValue: CFTypeRef?
        var sizeValue: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionValue) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeValue) == .success,
              let positionValue, CFGetTypeID(positionValue) == AXValueGetTypeID(),
              let sizeValue, CFGetTypeID(sizeValue) == AXValueGetTypeID()
        else { return nil }

        var origin = CGPoint.zero
        var size = CGSize.zero
        // The type IDs were checked above, so these casts cannot fail.
        guard AXValueGetValue(positionValue as! AXValue, .cgPoint, &origin),
              AXValueGetValue(sizeValue as! AXValue, .cgSize, &size)
        else { return nil }
        return CGRect(origin: origin, size: size)
    }

    /// Accessibility frames use a top-left origin on the primary screen; AppKit uses bottom-left.
    static func convertToAppKit(_ frame: CGRect, primaryScreenHeight: CGFloat) -> CGRect {
        CGRect(
            x: frame.minX,
            y: primaryScreenHeight - frame.maxY,
            width: frame.width,
            height: frame.height)
    }
}
