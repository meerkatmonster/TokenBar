import AppKit
import ApplicationServices
import os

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
        /// A shrunk thickness seen at rest twice in a row, so not a frame caught mid-animation. Nil
        /// while the icons are at the configured size.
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

        let observed = observedTopLeftBar.map {
            DockAccessibility.convertToAppKit($0, primaryScreenHeight: primary.frame.height)
        }
        let frames = screens.map(\.frame)
        // A frame no resting or animating Dock could have (caught while the Dock builds itself at
        // login, say) counts as no reading at all, so it can neither place the panels nor be kept.
        let rejection = observed.flatMap { DockBarPlausibility.rejection(of: $0, screenFrames: frames, edge: edge) }
        self.noteRejection(rejection, observed: observed)

        if let observed, rejection == nil {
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
    /// mid-animation is not used, and the latest such pair always wins, so no reading is kept for
    /// good. A pair at about the configured thickness (Accessibility reports a few points more than
    /// ``DockPanelMetrics/thickness`` at small icon sizes) means the icons are at full size again. A
    /// bar much thicker than that is magnification, which is transient and never counts.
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
        let previouslyAccepted = state.accepted
        if let observedThickness, isAtRest, observedThickness > 1,
           observedThickness <= configuredThickness + Self.fullSizeTolerance(configuredThickness)
        {
            if let candidate = state.candidate, abs(candidate - observedThickness) <= 0.5 {
                // Nil means full size: the configured icon size applies.
                state.accepted = observedThickness < configuredThickness - 1 ? observedThickness : nil
            }
            state.candidate = observedThickness
        } else if observedThickness != nil {
            state.candidate = nil
        }
        self.thicknesses[key] = state
        if state.accepted != previouslyAccepted {
            let thickness = state.accepted.map { "\(Double($0))pt, icons shrunk to fit" } ?? "full size"
            let place = "display \(key.display) (\(key.edge.rawValue))"
            DockGeometryLog.logger.notice("""
            Dock resting thickness on \(place, privacy: .public): \(thickness, privacy: .public); \
            configured icon size \(Double(configured), privacy: .public)pt
            """)
        }

        var effective = preferences
        if let accepted = state.accepted {
            effective.tileSize = min(configured, DockPreferences.sanitizedTileSize(
                DockPanelMetrics.tileSize(forThickness: accepted)))
        }
        return effective
    }

    /// How much thicker than ``DockPanelMetrics/thickness`` a resting, unmagnified bar may be reported.
    static func fullSizeTolerance(_ configuredThickness: CGFloat) -> CGFloat {
        max(4, configuredThickness * 0.1)
    }

    /// The last reason a frame was rejected, so the log says so once per change rather than per read.
    private var lastRejection: DockBarPlausibility.Rejection?

    private func noteRejection(_ rejection: DockBarPlausibility.Rejection?, observed: CGRect?) {
        guard rejection != self.lastRejection else { return }
        self.lastRejection = rejection
        if let rejection, let observed {
            DockGeometryLog.logger.notice("""
            Dock frame \(DockGeometryLog.describe(observed), privacy: .public) rejected: \
            \(rejection.rawValue, privacy: .public); treated as no reading
            """)
        } else if let observed {
            DockGeometryLog.logger.notice("Dock frame \(DockGeometryLog.describe(observed), privacy: .public) accepted")
        }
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

/// Frames no Dock bar can have. They show up while the Dock is still building itself at login or tearing
/// itself down, and are treated as no reading rather than trusted.
public enum DockBarPlausibility {
    public enum Rejection: String, Equatable, Sendable {
        case tooThin = "thinner than any Dock"
        case tooThick = "thicker than any Dock, even magnified"
        case longerThanScreens = "longer than the screens along its edge"
    }

    /// A Dock bar is at least this thick: 16pt icons plus padding.
    static let minimumThickness: CGFloat = 8
    /// Fully magnified 512pt icons stay below this.
    static let maximumThickness: CGFloat = 600

    /// Why `bar` (AppKit coordinates) cannot be a Dock bar on these screens, or nil when it can.
    public static func rejection(of bar: CGRect, screenFrames: [CGRect], edge: DockEdge) -> Rejection? {
        let thickness = edge.isHorizontal ? bar.height : bar.width
        let length = edge.isHorizontal ? bar.width : bar.height
        if thickness < self.minimumThickness { return .tooThin }
        if thickness > self.maximumThickness { return .tooThick }
        let span = screenFrames.reduce(CGRect.null) { $0.union($1) }
        let available = edge.isHorizontal ? span.width : span.height
        if !span.isNull, length > available + 1 { return .longerThanScreens }
        return nil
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

/// Why a read of the Dock bar produced no frame.
public enum DockBarReadFailure: Equatable, Sendable, CustomStringConvertible {
    /// This process is not trusted for Accessibility (as this process's cached answer has it).
    case notTrusted
    /// No Dock process is running: the Dock is starting or restarting.
    case noDock
    /// The Dock refused the request (`kAXErrorAPIDisabled`) although this process is trusted. The Dock
    /// checks each client once and keeps the answer for that client's lifetime; a check that failed at
    /// login (tccd out of file descriptors) leaves this process refused until it is replaced.
    case refused
    /// Any other Accessibility error, such as `kAXErrorCannotComplete` from a Dock that is busy starting.
    case accessibilityError(Int32)
    /// The Dock answered but has no bar (list) yet.
    case noDockList
    /// The Dock's bar has no size yet.
    case emptyFrame

    public var description: String {
        switch self {
        case .notTrusted: "not trusted for Accessibility"
        case .noDock: "no Dock process"
        case .refused: "the Dock refused Accessibility requests from this process"
        case let .accessibilityError(code): "Accessibility error \(code)"
        case .noDockList: "the Dock has no bar yet"
        case .emptyFrame: "the Dock bar has no size yet"
        }
    }
}

/// One read of the Dock bar: its frame as Accessibility reports it (top-left origin on the primary
/// screen), or why there is none.
public enum DockBarRead: Equatable, Sendable {
    case frame(CGRect)
    case failed(DockBarReadFailure)

    public var frame: CGRect? {
        if case let .frame(frame) = self { return frame }
        return nil
    }

    public var failure: DockBarReadFailure? {
        if case let .failed(failure) = self { return failure }
        return nil
    }
}

/// Reads the Dock bar's frame through the Accessibility API. Optional: the panel still works
/// without access, it just cannot hug the Dock's end as the Dock grows and shrinks.
///
/// Not tied to the main actor: the read is a blocking IPC round trip to the Dock, so
/// ``DockGeometryMonitor`` makes it on a background queue.
public enum DockAccessibility {
    public static let dockBundleIdentifier = "com.apple.dock"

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
        guard self.isTrusted, let pid = self.dockProcessIdentifier() else { return nil }
        return self.readDockBar(dockPID: pid).frame
    }

    /// The running Dock's process, or nil while it is starting or restarting.
    static func dockProcessIdentifier() -> pid_t? {
        NSRunningApplication.runningApplications(withBundleIdentifier: self.dockBundleIdentifier)
            .first { !$0.isTerminated }?.processIdentifier
    }

    /// Reads the bar of the Dock running as `dockPID`. Makes Accessibility calls without checking trust
    /// first, so callers check ``isTrusted`` (an untrusted caller's attempt registers it with the system).
    static func readDockBar(dockPID: pid_t) -> DockBarRead {
        let application = AXUIElementCreateApplication(dockPID)
        // Never let a hung Dock stall the reader for long.
        AXUIElementSetMessagingTimeout(application, 0.25)

        var childrenValue: CFTypeRef?
        let error = AXUIElementCopyAttributeValue(application, kAXChildrenAttribute as CFString, &childrenValue)
        guard error == .success else { return .failed(Self.failure(for: error)) }
        guard let children = childrenValue as? [AXUIElement] else { return .failed(.noDockList) }

        for child in children {
            var roleValue: CFTypeRef?
            guard AXUIElementCopyAttributeValue(child, kAXRoleAttribute as CFString, &roleValue) == .success,
                  (roleValue as? String) == (kAXListRole as String),
                  let topLeftFrame = Self.frame(of: child)
            else { continue }
            guard topLeftFrame.width > 1, topLeftFrame.height > 1 else { return .failed(.emptyFrame) }
            return .frame(topLeftFrame)
        }
        return .failed(.noDockList)
    }

    static func failure(for error: AXError) -> DockBarReadFailure {
        error == .apiDisabled ? .refused : .accessibilityError(error.rawValue)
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
