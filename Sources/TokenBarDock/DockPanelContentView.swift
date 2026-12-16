import AppKit

/// Shared behaviour for whatever a Dock panel shows: Dock-matched insets, hover and press feedback,
/// click versus drag, and the context menu. Subclasses draw the readout.
@MainActor
class DockPanelContentView: NSView {
    var metrics = DockPanelMetrics(tileSize: DockPreferences.defaultTileSize) {
        didSet { if self.metrics != oldValue { self.needsDisplay = true } }
    }

    var edge: DockEdge = .bottom {
        didSet { if self.edge != oldValue { self.needsDisplay = true } }
    }

    /// Draws a hover/press wash. Off for interactive glass, which reacts on its own.
    var drawsInteractionWash = true

    /// This app is not trusted for Accessibility: the tooltip and the accessibility value say so first.
    var needsAccessibility = false {
        didSet { if self.needsAccessibility != oldValue { self.refreshDescription() } }
    }

    /// What a click on the Accessibility notice does: the same as the context menu's "Allow Accessibility…".
    var onAllowAccessibility: @MainActor () -> Void = { DockAccessibilityNotice.openSettings() }

    var onClick: (() -> Void)?
    var onDragBegan: (() -> Void)?
    /// Called with the mouse movement since the drag began, in screen points.
    var onDragMoved: ((CGSize) -> Void)?
    var onDragEnded: (() -> Void)?
    var menuProvider: (() -> NSMenu?)?
    /// Shows a context menu opened without a mouse event (VoiceOver, Switch Control, Voice Control).
    /// Falls back to popping it up at the panel when unset.
    var onShowMenu: ((NSMenu) -> Void)?

    private var isHovered = false { didSet { if self.isHovered != oldValue { self.needsDisplay = true } } }
    private var isPressed = false { didSet { if self.isPressed != oldValue { self.needsDisplay = true } } }
    private var dragStartLocation: CGPoint?
    /// Where the current press began, in view coordinates, so a click can be routed by where it landed.
    private var pressLocation: CGPoint?
    private var isDragging = false
    private var hoverTrackingArea: NSTrackingArea?

    private static let dragThreshold: CGFloat = 4

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        self.setAccessibilityElement(true)
        self.setAccessibilityRole(.button)
        self.refreshDescription()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    // MARK: - Subclass hooks

    /// Name announced by VoiceOver.
    var accessibilityTitle: String {
        "Best Dock Energy"
    }

    /// Text for the tooltip and the accessibility value.
    var contentDescription: String {
        ""
    }

    /// Draws the readout inside the Dock-matched content rectangle.
    func drawContent(in content: CGRect) {}

    /// Call after the data behind ``contentDescription`` changes. Also used for periodic redraws.
    func refreshDescription() {
        let description = self.withAccessibilityNotice(self.contentDescription)
        self.applyToolTips(description: description)
        self.setAccessibilityLabel(self.accessibilityTitle)
        self.setAccessibilityValue(description)
        self.needsDisplay = true
    }

    /// `text` led by the missing-permission sentence while ``needsAccessibility`` is set.
    func withAccessibilityNotice(_ text: String) -> String {
        DockAccessibilityNotice.prefixing(text, needsAccessibility: self.needsAccessibility)
    }

    /// Sets the hover text. Subclasses that give parts of the panel their own previews override this.
    func applyToolTips(description: String) {
        self.toolTip = description.isEmpty ? nil : description
    }

    /// A click that was not a drag. `point` is where the press began, in view coordinates; nil when an assistive
    /// app pressed the panel. Subclasses route clicks on parts of the panel; the default opens the panel's menu.
    func handleClick(at point: CGPoint?) {
        if self.handleAccessibilityNoticeClick(at: point) { return }
        self.onClick?()
    }

    // MARK: - Accessibility notice

    /// Where the missing-Accessibility glyph is drawn: the content's top-right corner. Nil while trusted or when
    /// the panel is too small to draw anything. Subclasses move it when their readout needs that corner.
    var accessibilityNoticeRect: CGRect? {
        guard self.needsAccessibility, let content = self.contentRect else { return nil }
        let side = Self.accessibilityNoticeSize(scale: self.metrics.scale)
        return CGRect(x: content.maxX - side, y: content.maxY - side, width: side, height: side)
    }

    /// The glyph's side: 8 pt at the reference Dock size.
    static func accessibilityNoticeSize(scale: CGFloat) -> CGFloat {
        (8 * scale).rounded()
    }

    /// The glyph's click target: a little larger than the glyph, so it is not a pixel hunt.
    var accessibilityNoticeHitRect: CGRect? {
        self.accessibilityNoticeRect.map { $0.insetBy(dx: -4 * self.metrics.scale, dy: -4 * self.metrics.scale) }
    }

    /// Opens the Accessibility settings when `point` is on the notice glyph. True when it was, so the caller stops
    /// routing the click. Subclasses that override ``handleClick(at:)`` call this first.
    func handleAccessibilityNoticeClick(at point: CGPoint?) -> Bool {
        guard let point, let target = self.accessibilityNoticeHitRect, target.contains(point) else { return false }
        DockClickTrace.log("accessibilityNotice view=\(self.traceName)")
        self.onAllowAccessibility()
        return true
    }

    /// The custom action assistive apps offer while Accessibility is missing, for subclasses to list.
    var accessibilityNoticeActions: [NSAccessibilityCustomAction] {
        guard self.needsAccessibility else { return [] }
        let name = DockAccessibilityNotice.string("dock_accessibility_allow")
        return [NSAccessibilityCustomAction(name: name) { [weak self] in
            self?.onAllowAccessibility()
            return true
        }]
    }

    private func drawAccessibilityNotice() {
        guard let rect = self.accessibilityNoticeRect else { return }
        let configuration = NSImage.SymbolConfiguration(pointSize: rect.height, weight: .semibold)
            .applying(NSImage.SymbolConfiguration(paletteColors: [.systemOrange]))
        guard let image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        else { return }
        // Fit the symbol's own aspect inside the square, centred.
        let fit = min(rect.width / image.size.width, rect.height / image.size.height)
        let size = CGSize(width: image.size.width * fit, height: image.size.height * fit)
        image.draw(in: CGRect(x: rect.midX - size.width / 2, y: rect.midY - size.height / 2,
                              width: size.width, height: size.height))
    }

    /// The pointer moved over the panel (`point`), or left it (nil). For hover feedback on parts of the panel.
    func hoverLocationChanged(_ point: CGPoint?) {}

    /// True when the panel has narrowed to a single Dock icon and should show its compact readout.
    var isCompact: Bool {
        let length = self.edge.isHorizontal ? self.bounds.width : self.bounds.height
        return length < self.metrics.length(tiles: 2) - 1
    }

    // MARK: - Mouse

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool {
        let type = event.map { "\($0.type.rawValue)" } ?? "nil"
        DockClickTrace.log("acceptsFirstMouse view=\(self.traceName) type=\(type)")
        return true
    }

    /// Names the panel in trace lines without describing what it shows.
    private var traceName: String {
        String(describing: type(of: self))
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverTrackingArea {
            self.removeTrackingArea(hoverTrackingArea)
        }
        let area = NSTrackingArea(
            rect: .zero,
            options: [.mouseEnteredAndExited, .mouseMoved, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil)
        self.addTrackingArea(area)
        self.hoverTrackingArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        self.isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        self.isHovered = false
        self.hoverLocationChanged(nil)
    }

    override func mouseMoved(with event: NSEvent) {
        self.hoverLocationChanged(self.convert(event.locationInWindow, from: nil))
    }

    override func mouseDown(with event: NSEvent) {
        DockClickTrace.log(
            "mouseDown view=\(self.traceName) clickCount=\(event.clickCount) "
                + "eventAgeMs=\(DockClickTrace.ageMilliseconds(ofEventAt: event.timestamp)) "
                + "windowVisible=\(self.window?.isVisible ?? false) appActive=\(NSApp?.isActive ?? false) "
                + "previousStillDown=\(self.dragStartLocation != nil)")
        self.dragStartLocation = NSEvent.mouseLocation
        self.pressLocation = self.convert(event.locationInWindow, from: nil)
        self.isDragging = false
        self.isPressed = true
    }

    override func mouseDragged(with event: NSEvent) {
        guard let dragStartLocation else { return }
        let location = NSEvent.mouseLocation
        let delta = CGSize(width: location.x - dragStartLocation.x, height: location.y - dragStartLocation.y)
        if !self.isDragging {
            let distance = self.edge.isHorizontal ? abs(delta.width) : abs(delta.height)
            guard distance >= Self.dragThreshold else { return }
            self.isDragging = true
            self.isPressed = false
            DockClickTrace.log("dragBegan view=\(self.traceName) distance=\(String(format: "%.1f", distance))")
            self.onDragBegan?()
        }
        self.onDragMoved?(delta)
    }

    override func mouseUp(with event: NSEvent) {
        DockClickTrace.log(
            "mouseUp view=\(self.traceName) eventAgeMs=\(DockClickTrace.ageMilliseconds(ofEventAt: event.timestamp)) "
                + "hadMouseDown=\(self.dragStartLocation != nil) wasDragging=\(self.isDragging) "
                + "onClick=\(self.onClick == nil ? "nil" : "set")")
        let wasDragging = self.isDragging
        let pressLocation = self.pressLocation
        self.dragStartLocation = nil
        self.pressLocation = nil
        self.isDragging = false
        self.isPressed = false
        if wasDragging {
            self.onDragEnded?()
        } else {
            self.handleClick(at: pressLocation)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        DockClickTrace.log("contextMenu view=\(self.traceName) type=\(event.type.rawValue)")
        return self.menuProvider?() ?? super.menu(for: event)
    }

    // MARK: - Accessibility

    /// VoiceOver, Switch Control and Voice Control press the panel like a click.
    override func accessibilityPerformPress() -> Bool {
        guard self.onClick != nil else { return false }
        DockClickTrace.log("accessibilityPress view=\(self.traceName)")
        // A click usually opens a menu, which blocks while it tracks; answer the assistive app first.
        Task { @MainActor [weak self] in
            self?.handleClick(at: nil)
        }
        return true
    }

    /// The right-click menu, for assistive technologies that cannot right-click.
    override func accessibilityPerformShowMenu() -> Bool {
        guard self.menuProvider != nil else { return false }
        DockClickTrace.log("accessibilityShowMenu view=\(self.traceName)")
        Task { @MainActor [weak self] in
            self?.showContextMenu()
        }
        return true
    }

    func showContextMenu() {
        guard let menu = self.menuProvider?() else { return }
        if let onShowMenu {
            onShowMenu(menu)
        } else {
            menu.popUp(positioning: nil, at: CGPoint(x: self.bounds.minX, y: self.bounds.maxY), in: self)
        }
    }

    // MARK: - Drawing

    override final func draw(_ dirtyRect: NSRect) {
        self.drawInteractionWash()
        guard let content = self.contentRect else { return }
        self.drawContent(in: content)
        self.drawAccessibilityNotice()
    }

    /// The Dock-matched rectangle the readout draws in; nil when the panel is too small to draw anything.
    var contentRect: CGRect? {
        let scale = self.metrics.scale
        let insetAlongAxis = self.metrics.barPadding + 2 * scale
        let insetAcrossAxis = max(4, self.metrics.barPadding - 1 * scale)
        let content = self.edge.isHorizontal
            ? self.bounds.insetBy(dx: insetAlongAxis, dy: insetAcrossAxis)
            : self.bounds.insetBy(dx: insetAcrossAxis, dy: insetAlongAxis)
        guard content.width > 8, content.height > 8 else { return nil }
        return content
    }

    private func drawInteractionWash() {
        guard self.drawsInteractionWash, self.isHovered || self.isPressed else { return }
        let radius = self.metrics.cornerRadius
        NSColor.labelColor.withAlphaComponent(self.isPressed ? 0.12 : 0.06).setFill()
        NSBezierPath(roundedRect: self.bounds, xRadius: radius, yRadius: radius).fill()
    }

    // MARK: - Shared drawing helpers

    var hairline: CGFloat {
        1 / max(1, self.window?.backingScaleFactor ?? 2)
    }

    func drawCenteredMessage(_ message: String, in content: CGRect) {
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = .center
        paragraph.lineBreakMode = .byWordWrapping
        let text = NSAttributedString(string: message, attributes: [
            .font: NSFont.systemFont(ofSize: max(8, 10 * self.metrics.scale), weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: paragraph,
        ])
        let height = text.boundingRect(
            with: CGSize(width: content.width, height: .greatestFiniteMagnitude),
            options: [.usesLineFragmentOrigin]).height
        text.draw(
            with: CGRect(x: content.minX, y: content.midY - height / 2, width: content.width, height: height),
            options: [.usesLineFragmentOrigin])
    }

    func headerText(_ title: String, color: NSColor = .secondaryLabelColor) -> NSAttributedString {
        NSAttributedString(string: title.uppercased(), attributes: [
            .font: self.headerFont,
            .foregroundColor: color,
            .kern: 0.5 * self.metrics.scale,
        ])
    }

    var headerFont: NSFont {
        NSFont.systemFont(ofSize: 7.5 * self.metrics.scale, weight: .semibold)
    }

    /// A rounded meter: a faint track with `fraction` of it filled.
    func drawMeter(in rect: CGRect, fraction: Double?, color: NSColor) {
        let radius = rect.height / 2
        NSColor.labelColor.withAlphaComponent(0.18).setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
        guard let fraction, fraction > 0 else { return }
        var fill = rect
        // Never thinner than a dot, so a small non-zero value still shows.
        fill.size.width = max(rect.height, rect.width * CGFloat(min(1, fraction)))
        color.setFill()
        NSBezierPath(roundedRect: fill, xRadius: radius, yRadius: radius).fill()
    }

    /// The largest size, up to `preferredSize`, at which every value fits `width`. Sizing a group of
    /// numbers together keeps "100" from rendering smaller than the "82" beside it.
    func sharedValueSize(for values: [String?], unit: String, preferredSize: CGFloat, fitting width: CGFloat)
        -> CGFloat
    {
        values.reduce(preferredSize) { size, value in
            min(size, self.valueText(value, unit: unit, color: .labelColor, preferredSize: size, fitting: width)
                .font.pointSize)
        }
    }

    /// A bold number with a smaller unit, shrunk until it fits `width`.
    func valueText(_ value: String?, unit: String, color: NSColor, preferredSize: CGFloat, fitting width: CGFloat)
        -> (text: NSAttributedString, font: NSFont)
    {
        // A degree sign is already a small glyph; shrinking it like "%" turns it into a speck.
        let unitScale: CGFloat = unit == "°" ? 0.95 : 0.6
        var size = preferredSize
        while true {
            let font = Self.roundedDigitFont(ofSize: size, weight: .bold)
            let text: NSAttributedString
            if let value {
                let composed = NSMutableAttributedString(
                    string: value,
                    attributes: [.font: font, .foregroundColor: color])
                composed.append(NSAttributedString(string: unit, attributes: [
                    .font: Self.roundedDigitFont(ofSize: size * unitScale, weight: .semibold),
                    .foregroundColor: color.withAlphaComponent(0.7),
                ]))
                text = composed
            } else {
                text = Self.missingValueText(figureFont: font)
            }
            if text.size().width <= width || size <= 7 {
                return (text, font)
            }
            size -= 0.5
        }
    }

    /// The dash drawn where a figure has no reading: regular weight at 0.7 of the figure's size, in the tertiary
    /// colour. Drawn at the figure's size and weight it became a short bold pill that read as a tiny meter. It is
    /// raised to sit where the middle of the figure's digits would, so it still lines up with figures beside it.
    static func missingValueText(figureFont: NSFont) -> NSAttributedString {
        let font = NSFont.systemFont(ofSize: figureFont.pointSize * 0.7, weight: .regular)
        // An en dash sits at about half the x-height; centre it on the figure's cap height instead.
        let raise = max(0, figureFont.capHeight / 2 - font.xHeight / 2)
        return NSAttributedString(string: "–", attributes: [
            .font: font,
            .foregroundColor: NSColor.tertiaryLabelColor,
            .baselineOffset: raise,
        ])
    }

    static func roundedDigitFont(ofSize size: CGFloat, weight: NSFont.Weight) -> NSFont {
        let base = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        guard let descriptor = base.fontDescriptor.withDesign(.rounded),
              let rounded = NSFont(descriptor: descriptor, size: size)
        else { return base }
        return rounded
    }

    static func statusColor(for level: DockUsageLevel, normal: NSColor) -> NSColor {
        switch level {
        case .normal: normal
        case .low: .systemOrange
        case .critical: .systemRed
        }
    }
}
