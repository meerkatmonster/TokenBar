import AppKit

/// Background treatment for the panel.
public enum DockPanelStyle: String, CaseIterable, Equatable, Sendable {
    /// Matches the system Dock's material.
    case glass
    /// Solid dark bar for maximum legibility over busy wallpapers.
    case dark
}

public struct DockPanelConfiguration: Equatable, Sendable {
    public static let widthRange = 2...6

    /// Preferred panel length measured in Dock icons. A crowded Dock can narrow it, down to one icon.
    public var widthInTiles: Int
    public var placement: DockPanelPlacement
    public var style: DockPanelStyle
    /// The Dock hides in full-screen Spaces and so does the panel, unless this is on.
    public var showsOverFullScreenApps: Bool
    /// Whether the panel may move to the Dock's other end when its own end has no room.
    /// Turn off when a second panel lives at the other end.
    public var allowsAlternateEnd: Bool
    /// When the Dock leaves too little room: narrow to a compact readout (true), or keep the full
    /// width and float just above the Dock's corner (false).
    public var shrinksWhenCrowded: Bool
    /// The panel is sized as if Dock icons were at least this large, so shrinking the Dock does not
    /// shrink the readout past legibility. Set to 0 to follow the Dock's size exactly.
    public var minimumTileSize: CGFloat

    /// Widgets for a ``DockPanelContent/widgets`` panel, in priority order: when the Dock leaves
    /// too little room, widgets are dropped from the end first.
    public var widgetKinds: [DockWidgetKind]
    /// The zone the world clock widget follows, as a `TimeZone` identifier.
    public var worldClockTimeZoneIdentifier: String

    /// The Dock's default icon size: small enough to sit beside any Dock, large enough to read.
    public static let readableTileSize: CGFloat = 48

    public init(
        widthInTiles: Int = 2,
        placement: DockPanelPlacement = .dockTrailing,
        style: DockPanelStyle = .glass,
        showsOverFullScreenApps: Bool = false,
        allowsAlternateEnd: Bool = true,
        shrinksWhenCrowded: Bool = true,
        minimumTileSize: CGFloat = DockPanelConfiguration.readableTileSize,
        widgetKinds: [DockWidgetKind] = DockWidgetKind.defaultOrder,
        worldClockTimeZoneIdentifier: String = DockWorldClock.defaultTimeZoneIdentifier)
    {
        self.widthInTiles = min(Self.widthRange.upperBound, max(Self.widthRange.lowerBound, widthInTiles))
        self.placement = placement
        self.style = style
        self.showsOverFullScreenApps = showsOverFullScreenApps
        self.allowsAlternateEnd = allowsAlternateEnd
        self.shrinksWhenCrowded = shrinksWhenCrowded
        self.minimumTileSize = minimumTileSize
        self.widgetKinds = widgetKinds
        self.worldClockTimeZoneIdentifier = worldClockTimeZoneIdentifier
    }
}

/// What a Dock panel shows.
public enum DockPanelContent: Equatable, Sendable {
    /// Provider quotas: session on one half, weekly on the other.
    case usage
    /// A strip of system widgets (CPU, memory, network, battery, clock, …) that shows as many as fit.
    case widgets
}

/// Owns the floating panel that sits beside the system Dock and keeps it lined up as the Dock changes.
@MainActor
public final class DockPanelController {
    public var configuration: DockPanelConfiguration {
        didSet {
            guard self.configuration != oldValue else { return }
            if self.configuration.style != oldValue.style {
                self.installBackground()
            }
            if self.configuration.showsOverFullScreenApps != oldValue.showsOverFullScreenApps {
                self.applyCollectionBehavior()
            }
            self.applyWorldClockTimeZone()
            guard self.isVisible else { return }
            self.relayout(animated: true)
            if self.configuration.placement.isFree != oldValue.placement.isFree {
                // Which panel steps aside for which depends on the placements.
                self.relayoutOtherPanels()
            }
        }
    }

    public let content: DockPanelContent

    /// Provider usage to draw. Used by ``DockPanelContent/usage`` panels.
    public var snapshot: DockPanelSnapshot = .empty {
        didSet {
            (self.contentView as? DockUsageContentView)?.snapshot = self.snapshot
            self.updateCountdownTimer()
            self.updateAttention()
        }
    }

    /// Whether the usage panel changes colour while Orca agents need the user (Settings → Dock → Orca Agents).
    public var highlightsAttention = true {
        didSet { if self.highlightsAttention != oldValue { self.updateAttention() } }
    }

    /// Overrides the system display settings the highlight follows, for the demo and tests. Nil reads the system's.
    public var attentionDisplayOptionsOverride: DockAttentionDisplayOptions? {
        didSet { if self.attentionDisplayOptionsOverride != oldValue { self.updateAttention() } }
    }

    /// The highlight the panel shows now.
    public private(set) var attentionLevel = DockAttentionLevel.none

    /// Speaks a sentence through VoiceOver. Tests replace it.
    public var announce: @MainActor (String) -> Void = DockAttentionAnnouncement.post

    /// This app is not trusted for Accessibility, so the panel cannot follow the Dock; its tooltip and
    /// accessibility value say so.
    public var needsAccessibility: Bool {
        get { self.contentView.needsAccessibility }
        set { self.contentView.needsAccessibility = newValue }
    }

    /// Called when a new Dock reading moved or resized the Dock, or lost it.
    public var onDockChanged: (() -> Void)?

    /// Machine vitals to draw. Used by ``DockPanelContent/widgets`` panels.
    public var systemStats = SystemStatsSnapshot() {
        didSet {
            guard let widgets = self.contentView as? DockWidgetsContentView else { return }
            widgets.snapshot = self.systemStats
            // A widget whose data source appears or disappears (a battery, say) changes what fits.
            if self.availableWidgetKinds != self.laidOutWidgetKinds {
                self.relayout(animated: true)
            }
        }
    }

    /// Recorded temperatures: today's peak for the gauge's marker and hover text. Nil when nothing records them.
    public var temperatureOverview: TemperatureOverview? {
        didSet { (self.contentView as? DockWidgetsContentView)?.temperatureOverview = self.temperatureOverview }
    }

    /// Recent readings for widgets that draw a trend.
    public var systemStatsHistory = SystemStatsHistory() {
        didSet { (self.contentView as? DockWidgetsContentView)?.history = self.systemStatsHistory }
    }

    /// Calendar state for the calendar widget.
    public var calendar = DockCalendarSnapshot() {
        didSet { (self.contentView as? DockWidgetsContentView)?.calendar = self.calendar }
    }

    /// The widgets currently on screen: the enabled ones that fit beside the Dock.
    public var visibleWidgetKinds: [DockWidgetKind] {
        (self.contentView as? DockWidgetsContentView)?.kinds ?? []
    }

    /// Left click on the panel. The host usually answers with ``popUp(menu:)``.
    public var onClick: (() -> Void)?
    /// A click on the usage panel's AGENTS section (or its compact badge), its pause glyph or its Resume control.
    /// Also run by the panel's accessibility actions for showing agents, pausing and resuming. While nil, those
    /// clicks fall through to ``onClick``. The host usually answers with ``popUp(menu:)``.
    public var onAgentsClick: ((DockAgentsHitTarget) -> Void)? {
        didSet { self.wireAgentsClick() }
    }
    /// The pointer moved onto the usage panel's AGENTS section, so the host can prepare what a click opens (the
    /// pause menu's plan takes a moment to measure).
    public var onAgentsHover: (() -> Void)? {
        didSet { self.wireAgentsClick() }
    }
    /// Called after the user drags the panel to a new spot, so the host can persist it.
    public var onPlacementChanged: ((DockPanelPlacement) -> Void)?
    /// Context menu for right click.
    public var menuProvider: (() -> NSMenu?)? {
        didSet { self.contentView.menuProvider = self.menuProvider }
    }

    /// Injectable for tests and previews. By default returns the shared monitor's last reading of the
    /// live Dock; the monitor's updates trigger relayout either way.
    public var geometryProvider: @MainActor () -> DockGeometry?

    public private(set) var isVisible = false
    public private(set) var geometry: DockGeometry?

    /// True while the panel is ordered in but nobody can see it: a full-screen Space without the Dock, or the
    /// lock screen. What it draws can wait until it shows again.
    public var isOccluded: Bool {
        self.panel.isVisible && !self.panel.occlusionState.contains(.visible)
    }

    public var frame: CGRect {
        self.panel.frame
    }

    private let panel: DockPanelWindow
    private let contentView: DockPanelContentView
    /// Holds the highlight behind the readout; it is what sits inside the glass.
    private let stage = NSView(frame: .zero)
    private let attentionOverlay = DockAttentionOverlayView(frame: .zero)
    private var displayOptionsObserver: NSObjectProtocol?
    private let geometryMonitor: DockGeometryMonitor
    private var geometryObserver: Int?
    private var countdownTimer: Timer?
    private var dragOriginFrame: CGRect?
    /// Width actually in use: the configured width, narrowed when the Dock leaves less room.
    private var effectiveTiles = DockPanelConfiguration.widthRange.lowerBound
    /// Length along the Dock actually in use; the widget strip's varies with what fits.
    private var currentLength: CGFloat = 0
    /// The enabled, available widgets the last layout was computed from.
    private var laidOutWidgetKinds: [DockWidgetKind] = []
    /// True while the widget strip has no room for even one widget and stays off screen.
    private var isCollapsed = false {
        didSet { if self.isCollapsed { self.publishTarget(nil) } }
    }
    /// The frame the last layout settled on, while the panel is on screen. Other panels steer clear of it.
    private var target: CGRect?
    /// Creation order, which settles which of two freely placed panels steps aside.
    private let order: Int

    /// Every panel, in creation order, so a freely placed one can keep clear of the others.
    private static var panels: [WeakPanel] = []
    private static var createdCount = 0

    private var availableWidgetKinds: [DockWidgetKind] {
        self.configuration.widgetKinds.filter { $0.isAvailable(in: self.systemStats) }
    }

    private static let countdownInterval: TimeInterval = 30

    public init(
        content: DockPanelContent = .usage,
        configuration: DockPanelConfiguration = DockPanelConfiguration(),
        geometryMonitor: DockGeometryMonitor = .shared)
    {
        self.content = content
        self.configuration = configuration
        self.geometryMonitor = geometryMonitor
        self.geometryProvider = { geometryMonitor.geometry }
        Self.createdCount += 1
        self.order = Self.createdCount
        self.contentView = switch content {
        case .usage: DockUsageContentView(frame: .zero)
        case .widgets: DockWidgetsContentView(frame: .zero)
        }
        self.panel = DockPanelWindow(
            contentRect: CGRect(x: 0, y: 0, width: 128, height: 72),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true)
        self.configurePanel()
        self.configureStage()
        self.installBackground()
        self.wireInteractions()
        self.applyWorldClockTimeZone()
        Self.panels.removeAll { $0.controller == nil }
        Self.panels.append(WeakPanel(self))
    }

    // MARK: - Lifecycle

    public func show() {
        guard !self.isVisible else { return }
        self.isVisible = true
        self.startObserving()
        // Orders the panel front once it has somewhere to go; with no Dock reading yet, the first one
        // from the monitor does that.
        self.relayout(animated: false)
        self.updateCountdownTimer()
    }

    public func hide() {
        guard self.isVisible else { return }
        self.isVisible = false
        self.stopObserving()
        self.panel.orderOut(nil)
        self.publishTarget(nil)
        self.updateCountdownTimer()
    }

    /// A controller released while shown takes its panel, observer and timer with it.
    isolated deinit {
        self.stopObserving()
        if let displayOptionsObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(displayOptionsObserver)
        }
        self.countdownTimer?.invalidate()
        self.panel.orderOut(nil)
    }

    /// Re-reads the Dock and moves the panel if needed.
    public func refreshGeometry(animated: Bool = true) {
        self.relayout(animated: animated)
        self.geometryMonitor.refresh()
    }

    /// Opens a menu just above the panel (or beside it for a side Dock), like a Dock menu, and
    /// reports what happened while it was open. Blocks until the menu closes.
    @discardableResult
    public func popUp(menu: NSMenu) -> DockMenuPopUpResult {
        let frame = self.panel.frame
        let start = ProcessInfo.processInfo.systemUptime
        DockClickTrace.log("popUp.update begin panel=\(self.content) items=\(menu.numberOfItems)")
        // Let the menu's delegate fill it in first, so it is measured at its real size.
        menu.update()
        DockClickTrace.log(
            "popUp.update done items=\(menu.numberOfItems) "
                + "ms=\(DockClickTrace.milliseconds(ProcessInfo.processInfo.systemUptime - start))")
        // An empty menu measures 16 x 10, so it would be placed far from the panel and then grow
        // in the wrong place if a delegate filled it on open. The host fills menus before this call.
        guard menu.numberOfItems > 0 else {
            DockClickTrace.log("popUp.skipped reason=empty")
            return .notShown
        }
        let size = menu.size
        let screen = self.panel.screen?.frame ?? self.geometry?.screenFrame ?? frame
        let gap: CGFloat = 6
        var topLeft: CGPoint
        switch self.geometry?.preferences.edge ?? .bottom {
        case .bottom:
            topLeft = CGPoint(x: frame.midX - size.width / 2, y: frame.maxY + gap + size.height)
        case .left:
            topLeft = CGPoint(x: frame.maxX + gap, y: frame.midY + size.height / 2)
        case .right:
            topLeft = CGPoint(x: frame.minX - gap - size.width, y: frame.midY + size.height / 2)
        }
        topLeft.x = min(screen.maxX - size.width - 4, max(screen.minX + 4, topLeft.x))
        topLeft.y = min(screen.maxY - 4, topLeft.y)
        DockClickTrace.log(
            "popUp.size w=\(Int(size.width)) h=\(Int(size.height)) "
                + "panelVisible=\(self.panel.isVisible) panelOnScreen=\(self.panel.screen != nil)")
        DockClickTrace.log("popUp.call x=\(Int(topLeft.x)) y=\(Int(topLeft.y))")
        let itemChanges = DockMenuItemChangeCounter(menu: menu)
        let inputBefore = DockInputCounters.current()
        let callStart = ProcessInfo.processInfo.systemUptime
        let borrowsKeyFocus = self.borrowKeyFocusForMenu()
        let choseItem = menu.popUp(positioning: nil, at: topLeft, in: nil)
        self.returnKeyFocus(borrowed: borrowsKeyFocus)
        // popUp blocks while the menu tracks, so this measures how long it stayed open.
        let result = DockMenuPopUpResult(
            shown: true,
            choseItem: choseItem,
            inputEvents: DockInputCounters.current().events(since: inputBefore),
            itemChanges: itemChanges.finish(),
            duration: ProcessInfo.processInfo.systemUptime - callStart)
        DockClickTrace.log(
            "popUp.return result=\(choseItem) ms=\(DockClickTrace.milliseconds(result.duration)) "
                + "input=\(result.inputEvents) itemChanges=\(result.itemChanges)")
        return result
    }

    /// Lets a menu this panel opens receive Escape and the arrow keys while the app is inactive.
    ///
    /// Key presses go to whichever window holds keyboard focus. The panel never takes it, so with the
    /// app inactive nothing in this app holds it while the menu tracks; the menu's own window refuses
    /// key status too (AppKit logs `canBecomeKeyWindow` returning NO for it). Accessibility then reports
    /// no focused application at all, and whether a key press reaches the menu is down to chance, which
    /// is how Escape could leave the widget menu open for 11 seconds. A non-activating panel can take
    /// key focus without making its app frontmost, so the user's app keeps the menu bar and its active
    /// state; ``returnKeyFocus(borrowed:)`` hands focus straight back once the menu closes.
    private func borrowKeyFocusForMenu() -> Bool {
        guard let app = NSApp, !app.isActive else { return false }
        self.panel.acceptsKeyForMenu = true
        self.panel.makeKey()
        DockClickTrace.log("popUp.keyFocus borrowed=\(self.panel.isKeyWindow)")
        return true
    }

    private func returnKeyFocus(borrowed: Bool) {
        guard borrowed else { return }
        self.panel.acceptsKeyForMenu = false
        // Resigning gives keyboard focus back to the frontmost app's key window.
        if self.panel.isKeyWindow {
            self.panel.resignKey()
        }
    }

    // MARK: - Setup

    private func configurePanel() {
        let panel = self.panel
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.hidesOnDeactivate = false
        panel.becomesKeyOnlyIfNeeded = true
        // Same level as the Dock: above app windows, below menus and system overlays.
        // (Not `isFloatingPanel`, which would drop the panel back to the floating level.)
        panel.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
        panel.isMovable = false
        panel.isReleasedWhenClosed = false
        panel.isExcludedFromWindowsMenu = true
        panel.animationBehavior = .none
        panel.title = switch self.content {
        case .usage: "Best Dock Energy Usage"
        case .widgets: "Best Dock Energy Widgets"
        }
        self.applyCollectionBehavior()
    }

    private func applyCollectionBehavior() {
        // Present on every desktop Space. Full-screen Spaces hide the Dock, so the panel only joins
        // them when the user asks for it.
        var behavior: NSWindow.CollectionBehavior = [.canJoinAllSpaces, .stationary, .ignoresCycle]
        behavior.insert(self.configuration.showsOverFullScreenApps ? .fullScreenAuxiliary : .fullScreenNone)
        self.panel.collectionBehavior = behavior
    }

    private func configureStage() {
        self.stage.autoresizingMask = [.width, .height]
        self.attentionOverlay.autoresizingMask = [.width, .height]
        self.contentView.autoresizingMask = [.width, .height]
        self.stage.addSubview(self.attentionOverlay)
        self.stage.addSubview(self.contentView)
        guard self.content == .usage else { return }
        // Accessibility display settings can change while the panel is up; the highlight follows them.
        self.displayOptionsObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification,
            object: nil,
            queue: .main)
        { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateAttention(forceRedraw: true)
            }
        }
    }

    /// Black under the readout of a Liquid Glass panel at rest, so white text keeps 4.5:1 and secondary text 3:1
    /// over a light wallpaper. Over a dark one the glass is already darker than this needs.
    static let glassRestingShade: CGFloat = 0.35

    private func installBackground() {
        let container = NSView(frame: CGRect(origin: .zero, size: self.panel.frame.size))
        container.autoresizingMask = [.width, .height]
        let content = self.stage
        content.removeFromSuperview()
        content.frame = container.bounds
        self.attentionOverlay.frame = content.bounds
        self.contentView.frame = content.bounds
        self.contentView.drawsInteractionWash = true

        let background: NSView
        self.attentionOverlay.restingShade = 0
        switch self.configuration.style {
        case .glass:
            if #available(macOS 26.0, *) {
                let glass = NSGlassEffectView(frame: container.bounds)
                // Clear glass with a dark tint reads like the Dock and keeps light text legible
                // over any wallpaper.
                glass.style = .clear
                glass.tintColor = NSColor(calibratedWhite: 0, alpha: 0.3)
                // The tint alone leaves the glass mid-grey over a light wallpaper (white text near 2.7:1). The
                // overlay's resting shade deepens it to the floor the attention highlight already keeps.
                self.attentionOverlay.restingShade = Self.glassRestingShade
                glass.appearance = NSAppearance(named: .darkAqua)
                glass.contentView = content
                if #available(macOS 27.0, *) {
                    glass.effectIsInteractive = true
                    self.contentView.drawsInteractionWash = false
                }
                background = glass
            } else {
                let effect = NSVisualEffectView(frame: container.bounds)
                effect.material = .hudWindow
                effect.appearance = NSAppearance(named: .darkAqua)
                effect.blendingMode = .behindWindow
                effect.state = .active
                effect.wantsLayer = true
                effect.layer?.masksToBounds = true
                effect.addSubview(content)
                background = effect
            }
            self.panel.hasShadow = false
        case .dark:
            let solid = NSView(frame: container.bounds)
            solid.appearance = NSAppearance(named: .darkAqua)
            solid.wantsLayer = true
            solid.layer?.backgroundColor = NSColor(calibratedWhite: 0.09, alpha: 0.94).cgColor
            solid.layer?.borderColor = NSColor(calibratedWhite: 1, alpha: 0.14).cgColor
            solid.layer?.borderWidth = 0.5
            solid.layer?.masksToBounds = true
            solid.addSubview(content)
            background = solid
            self.panel.hasShadow = true
        }
        background.autoresizingMask = [.width, .height]
        container.addSubview(background)
        self.panel.contentView = container
        self.applyCornerRadius()
        self.panel.invalidateShadow()
    }

    private func applyCornerRadius() {
        let radius = self.contentView.metrics.cornerRadius
        self.attentionOverlay.cornerRadius = radius
        guard let background = self.panel.contentView?.subviews.first else { return }
        if #available(macOS 26.0, *), let glass = background as? NSGlassEffectView {
            glass.cornerRadius = radius
        } else {
            background.layer?.cornerRadius = radius
            background.layer?.cornerCurve = .continuous
        }
    }

    private func applyWorldClockTimeZone() {
        (self.contentView as? DockWidgetsContentView)?.worldClockTimeZone = DockWorldClock.timeZone(
            for: self.configuration.worldClockTimeZoneIdentifier)
    }

    private func wireInteractions() {
        self.contentView.onClick = { [weak self] in
            DockClickTrace.log("onClick panel=\(self.map { "\($0.content)" } ?? "gone") "
                + "handler=\(self?.onClick == nil ? "nil" : "set")")
            self?.onClick?()
        }
        self.contentView.onDragBegan = { [weak self] in
            guard let self else { return }
            self.dragOriginFrame = self.panel.frame
        }
        self.contentView.onDragMoved = { [weak self] delta in
            self?.dragMoved(by: delta)
        }
        self.contentView.onDragEnded = { [weak self] in
            self?.dragEnded()
        }
        self.contentView.onShowMenu = { [weak self] menu in
            self?.popUp(menu: menu)
        }
    }

    private func wireAgentsClick() {
        guard let usage = self.contentView as? DockUsageContentView else { return }
        usage.onAgentsHover = self.onAgentsHover
        guard self.onAgentsClick != nil else {
            usage.onAgentsClick = nil
            return
        }
        usage.onAgentsClick = { [weak self] target in
            DockClickTrace.log("onAgentsClick panel=\(self.map { "\($0.content)" } ?? "gone") target=\(target)")
            self?.onAgentsClick?(target)
        }
    }

    // MARK: - Layout

    private func relayout(animated: Bool) {
        // The user's hand wins while a drag is in progress.
        guard self.dragOriginFrame == nil else { return }
        guard var geometry = self.geometryProvider() else { return }
        // Size the panel for a Dock at least `minimumTileSize` tall. The Dock bar's real frame is
        // untouched, so the panel still lines up with the Dock's edge and ends.
        geometry.preferences.tileSize = max(geometry.preferences.tileSize, self.configuration.minimumTileSize)
        self.geometry = geometry
        self.contentView.metrics = geometry.metrics
        self.contentView.edge = geometry.preferences.edge
        self.applyCornerRadius()
        self.updateAttention()

        switch self.content {
        case .usage:
            self.effectiveTiles = DockPanelPlacementResolver.fittingTiles(
                requested: self.configuration.widthInTiles,
                minimum: self.configuration.shrinksWhenCrowded ? 1 : self.configuration.widthInTiles,
                placement: self.configuration.placement,
                allowsAlternateEnd: self.configuration.allowsAlternateEnd,
                geometry: geometry)
            self.currentLength = min(
                geometry.metrics.length(tiles: self.effectiveTiles),
                DockPanelPlacementResolver.maximumLength(geometry: geometry))
        case .widgets:
            guard self.layOutWidgets(geometry: geometry) else { return }
        }

        let target = DockPanelPlacementResolver.frame(
            length: self.currentLength,
            placement: self.configuration.placement,
            allowsAlternateEnd: self.configuration.allowsAlternateEnd,
            avoiding: self.obstacles(),
            geometry: geometry)
        self.setFrame(target, animated: animated)
        if self.isVisible, !self.panel.isVisible {
            self.panel.orderFrontRegardless()
        }
        if self.isVisible {
            self.publishTarget(target)
        }
    }

    /// Picks the widgets that fit beside the Dock. Returns false when none do and the strip is hidden.
    private func layOutWidgets(geometry: DockGeometry) -> Bool {
        let metrics = geometry.metrics
        let kinds = self.availableWidgetKinds
        self.laidOutWidgetKinds = kinds

        // A freely placed strip has the whole edge to itself, up to the menu bar on a side Dock.
        let available = DockPanelPlacementResolver.availableWidgetLength(
            placement: self.configuration.placement,
            geometry: geometry)
        let edge = geometry.preferences.edge
        let visible = DockWidgetLayout.visible(kinds, availableLength: available, metrics: metrics, edge: edge)
        (self.contentView as? DockWidgetsContentView)?.kinds = visible

        self.isCollapsed = visible.isEmpty
        guard !visible.isEmpty else {
            self.panel.orderOut(nil)
            return false
        }
        self.currentLength = DockWidgetLayout.length(for: visible, metrics: metrics, edge: edge)
        return true
    }

    private func setFrame(_ target: CGRect, animated: Bool) {
        let current = self.panel.frame
        guard abs(current.minX - target.minX) > 0.5 || abs(current.minY - target.minY) > 0.5
            || abs(current.width - target.width) > 0.5 || abs(current.height - target.height) > 0.5
        else { return }

        guard animated, self.isVisible, self.panel.isVisible else {
            self.panel.setFrame(target, display: true)
            return
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            self.panel.animator().setFrame(target, display: true)
        }
    }

    // MARK: - Attention

    /// The treatment the overlay should show now.
    var attentionTreatment: DockAttentionTreatment {
        DockAttentionTreatment.make(
            level: self.attentionLevel,
            options: self.attentionDisplayOptions,
            scale: self.contentView.metrics.scale)
    }

    var attentionDisplayOptions: DockAttentionDisplayOptions {
        self.attentionDisplayOptionsOverride ?? .current
    }

    /// Recomputes the highlight from the snapshot and the setting, and fades it in or out when it changes.
    private func updateAttention(forceRedraw: Bool = false) {
        guard self.content == .usage else { return }
        let level = self.highlightsAttention ? DockAttentionLevel(summary: self.snapshot.agents) : .none
        let previous = self.attentionLevel
        self.attentionLevel = level
        // Once each time it rises, so a growing list does not repeat it; colour is not the only signal.
        if level > previous, self.isVisible, let summary = self.snapshot.agents,
           let sentence = DockAttentionAnnouncement.text(for: level, summary: summary)
        {
            self.announce(sentence)
        }
        let treatment = self.attentionTreatment
        guard forceRedraw || treatment != self.attentionOverlay.treatment else { return }
        let old = self.attentionOverlay.treatment
        let options = self.attentionDisplayOptions
        self.attentionOverlay.apply(treatment, options: options)
        if let usage = self.contentView as? DockUsageContentView,
           usage.neutralAttentionAccents != treatment.neutralAccents
        {
            // The readout's accents change colour in the same fade as the highlight.
            if let fade = DockAttentionTransition.animation(from: old, to: treatment, options: options) {
                usage.layer?.add(fade, forKey: DockAttentionTransition.animationKey)
            }
            usage.neutralAttentionAccents = treatment.neutralAccents
        }
    }

    /// The overlay, for tests.
    var attentionOverlayForTesting: DockAttentionOverlayView {
        self.attentionOverlay
    }

    var usageContentForTesting: DockUsageContentView? {
        self.contentView as? DockUsageContentView
    }

    // MARK: - Other panels

    /// A freely placed panel steps aside for panels hugging the Dock and for free panels created
    /// before it. Panels hugging the Dock already keep to their own ends. The order makes the
    /// dependency one-way, so two panels never chase each other.
    private func yields(to other: DockPanelController) -> Bool {
        guard other !== self, self.configuration.placement.isFree else { return false }
        return !other.configuration.placement.isFree || other.order < self.order
    }

    private func obstacles() -> [CGRect] {
        Self.panels.compactMap { entry in
            guard let other = entry.controller, self.yields(to: other) else { return nil }
            return other.target
        }
    }

    /// Records where this panel settled; panels that step aside for it lay out again when that moves.
    private func publishTarget(_ target: CGRect?) {
        guard target != self.target else { return }
        self.target = target
        for entry in Self.panels {
            guard let other = entry.controller, other.isVisible, other.yields(to: self) else { continue }
            other.relayout(animated: true)
        }
    }

    private func relayoutOtherPanels() {
        for entry in Self.panels {
            guard let other = entry.controller, other !== self, other.isVisible else { continue }
            other.relayout(animated: true)
        }
    }

    // MARK: - Dragging

    private func dragMoved(by delta: CGSize) {
        guard let origin = self.dragOriginFrame, let geometry = self.geometry else { return }
        let proposed = origin.offsetBy(
            dx: geometry.preferences.edge.isHorizontal ? delta.width : 0,
            dy: geometry.preferences.edge.isHorizontal ? 0 : delta.height)
        let constrained = DockPanelPlacementResolver.constrainedDragFrame(
            proposed,
            length: self.currentLength,
            geometry: geometry)
        self.panel.setFrame(constrained, display: true)
    }

    private func dragEnded() {
        guard self.dragOriginFrame != nil else { return }
        self.dragOriginFrame = nil
        guard let geometry = self.geometry else { return }
        let placement = DockPanelPlacementResolver.placement(
            forDraggedFrame: self.panel.frame,
            length: self.currentLength,
            geometry: geometry)
        if placement == self.configuration.placement {
            self.relayout(animated: true)
        } else {
            self.configuration.placement = placement
        }
        self.onPlacementChanged?(placement)
    }

    // MARK: - Observation

    private func startObserving() {
        guard self.geometryObserver == nil else { return }
        self.geometryObserver = self.geometryMonitor.addObserver(owner: self) { [weak self] in
            self?.relayout(animated: true)
            self?.onDockChanged?()
        }
    }

    private func stopObserving() {
        guard let geometryObserver else { return }
        self.geometryMonitor.removeObserver(geometryObserver)
        self.geometryObserver = nil
    }

    /// Reset countdowns are drawn as text, and rows dim as their figures age, so both need a periodic redraw
    /// while visible. So do the pause's elapsed or remaining time and its reminder, and the waiting times the
    /// AGENTS section's accessibility value reads out.
    private func updateCountdownTimer() {
        let agentsNeedTimer = self.snapshot.agents.map { agents in
            agents.pause != .running || !agents.attention.isEmpty || agents.status == .unreachable
        } ?? false
        let needsTimer = self.isVisible && (agentsNeedTimer || self.snapshot.providers.contains { provider in
            provider.session?.resetsAt != nil || provider.weekly?.resetsAt != nil || provider.updatedAt != nil
        })
        guard needsTimer != (self.countdownTimer != nil) else { return }
        self.countdownTimer?.invalidate()
        self.countdownTimer = nil
        guard needsTimer else { return }
        let timer = Timer(timeInterval: Self.countdownInterval, repeats: true) { [weak self] timer in
            guard self != nil else {
                timer.invalidate()
                return
            }
            MainActor.assumeIsolated {
                // Refreshes the tooltip text and redraws.
                self?.contentView.refreshDescription()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.countdownTimer = timer
    }
}

@MainActor
private final class WeakPanel {
    weak var controller: DockPanelController?

    init(_ controller: DockPanelController) {
        self.controller = controller
    }
}

extension DockPanelPlacement {
    var isFree: Bool {
        if case .free = self { return true }
        return false
    }
}

/// Borderless panel that never takes main status, and takes key only while a menu it opened is
/// tracking, so clicking it does not steal focus.
final class DockPanelWindow: NSPanel {
    /// Set by ``DockPanelController/popUp(menu:)`` for the length of a menu's tracking.
    var acceptsKeyForMenu = false

    override var canBecomeKey: Bool {
        self.acceptsKeyForMenu
    }

    override var canBecomeMain: Bool {
        false
    }

    /// AppKit reports a borderless, non-activating panel as a system dialog, which is what VoiceOver
    /// then announces. The panels are small floating windows beside the Dock.
    override func accessibilitySubrole() -> NSAccessibility.Subrole? {
        .floatingWindow
    }
}

// MARK: - Menu tracking outcome

/// What happened while a menu the panel popped up was open, so the host can tell a menu the user
/// dismissed from one that closed on its own.
public struct DockMenuPopUpResult: Equatable, Sendable {
    /// False when the panel did not show the menu at all, because it was empty.
    public var shown: Bool
    /// The user chose an item.
    public var choseItem: Bool
    /// Clicks and key presses anywhere in the login session while the menu was open. Any of them
    /// can dismiss a menu; mouse moves and scrolling cannot, so they are not counted.
    public var inputEvents: Int
    /// Items added to or removed from the menu while it was open. Non-zero means its owner rebuilt it in place.
    public var itemChanges: Int
    public var duration: TimeInterval

    public init(shown: Bool, choseItem: Bool, inputEvents: Int, itemChanges: Int, duration: TimeInterval) {
        self.shown = shown
        self.choseItem = choseItem
        self.inputEvents = inputEvents
        self.itemChanges = itemChanges
        self.duration = duration
    }

    public static let notShown = DockMenuPopUpResult(
        shown: false,
        choseItem: false,
        inputEvents: 0,
        itemChanges: 0,
        duration: 0)

    /// True when the menu was rebuilt while open and then closed with nothing from the user to
    /// explain it: no item chosen, no click or key press, and no code asking it to close.
    ///
    /// Such a menu should be shown again where it was. Anything the user did, and any deliberate
    /// close (Settings, Quit, a card's action, app shutdown all cancel tracking), rules it out.
    public func closedByRebuild(trackingCancelledByApp: Bool) -> Bool {
        self.shown && !self.choseItem && self.inputEvents == 0 && self.itemChanges > 0
            && !trackingCancelledByApp
    }
}

/// Session-wide counts of the input events that can dismiss a menu. `NSMenu` tracking pulls events
/// itself, so event monitors never see them; WindowServer's counters do, and reading them needs no
/// permission.
struct DockInputCounters: Equatable {
    static let eventTypes: [CGEventType] = [.leftMouseDown, .rightMouseDown, .otherMouseDown, .keyDown]

    var values: [UInt32]

    static func current(
        read: (CGEventType) -> UInt32 = { CGEventSource.counterForEventType(.combinedSessionState, eventType: $0) })
        -> DockInputCounters
    {
        DockInputCounters(values: self.eventTypes.map(read))
    }

    /// Events counted since `earlier`, allowing for counters that wrap around.
    func events(since earlier: DockInputCounters) -> Int {
        zip(self.values, earlier.values).reduce(0) { total, pair in total + Int(pair.0 &- pair.1) }
    }
}

/// Counts items added to or removed from one menu (not its submenus) until ``finish()``.
@MainActor
final class DockMenuItemChangeCounter {
    /// Posted by `removeAllItems()`; AppKit does not export a constant for it.
    static let didRemoveAllItems = Notification.Name("NSMenuDidRemoveAllItemsNotification")
    static let names: [Notification.Name] = [
        NSMenu.didAddItemNotification,
        NSMenu.didRemoveItemNotification,
        DockMenuItemChangeCounter.didRemoveAllItems,
    ]

    private let center: NotificationCenter
    private var count = 0
    private var observers: [NSObjectProtocol] = []

    init(menu: NSMenu, center: NotificationCenter = .default) {
        self.center = center
        self.observers = Self.names.map { name in
            // Menus post these synchronously on the main thread, from the code that changes them.
            center.addObserver(forName: name, object: menu, queue: nil) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.count += 1
                }
            }
        }
    }

    /// Stops counting and returns the total.
    func finish() -> Int {
        for observer in self.observers {
            self.center.removeObserver(observer)
        }
        self.observers.removeAll()
        return self.count
    }
}
