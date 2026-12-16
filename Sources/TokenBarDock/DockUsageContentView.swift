import AppKit

/// Draws the usage readout: session quotas on one half, weekly on the other, and the Orca AGENTS section when the
/// snapshot carries one.
@MainActor
final class DockUsageContentView: DockPanelContentView {
    var snapshot: DockPanelSnapshot = .empty {
        didSet {
            self.updateHoveredAgentsTarget()
            self.refreshDescription()
        }
    }

    /// A click on the AGENTS section, its pause glyph or its Resume control. When nil, those clicks open the
    /// usage menu like any other.
    var onAgentsClick: ((DockAgentsHitTarget) -> Void)?
    /// Runs an accessibility action's work after the assistive app has its answer. Tests replace it.
    var scheduleAgentsAction: (@escaping @MainActor () -> Void) -> Void = { action in
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { action() }
        }
    }

    /// The pointer moved onto the AGENTS section (or its badge), so the host can get ready for a click.
    var onAgentsHover: (() -> Void)?
    private var isPointerInAgents = false

    /// Draws attention dots and words in the label colour, for a highlight strong enough that orange on it would
    /// lose contrast. The words still say what each agent needs.
    var neutralAttentionAccents = false {
        didSet { if self.neutralAttentionAccents != oldValue { self.needsDisplay = true } }
    }

    /// Injectable clock for the pause timer, the reminder and the previews.
    var now: () -> Date = Date.init

    /// The section part under the pointer, for hover feedback.
    private(set) var hoveredAgentsTarget: DockAgentsHitTarget?
    private var hoverLocation: CGPoint?
    /// What each hover-preview rectangle stands for, by the tag AppKit returned.
    fileprivate var toolTipParts: [NSView.ToolTipTag: DockUsageToolTipPart] = [:]

    override var metrics: DockPanelMetrics {
        didSet { if self.metrics != oldValue { self.refreshDescription() } }
    }

    override var edge: DockEdge {
        didSet { if self.edge != oldValue { self.refreshDescription() } }
    }

    override func setFrameSize(_ newSize: NSSize) {
        let changed = newSize != self.frame.size
        super.setFrameSize(newSize)
        if changed { self.refreshDescription() }
    }

    override var accessibilityTitle: String {
        DockAgentsText.string(self.agents == nil ? "dock_agents_label_usage" : "dock_agents_label_usage_and_agents")
    }

    override var contentDescription: String {
        let now = self.now()
        let usage = self.usageDescription(now: now)
        guard let agents else { return usage }
        return usage + "\n" + DockAgentsFormatting.summary(for: agents, now: now)
    }

    /// The figures in words, and how many providers the panel has no room for.
    private func usageDescription(now: Date) -> String {
        let summary = DockUsageFormatting.summary(for: self.snapshot, now: now)
        let hidden = self.hiddenProviderCount
        guard hidden > 0 else { return summary }
        return summary + "\n" + DockUsageText.plural("dock_usage_more_providers", count: hidden)
    }

    /// How many providers the panel's current size leaves out. They are all in the usage menu.
    var hiddenProviderCount: Int {
        guard let layout = self.sectionLayout else { return 0 }
        let visible: Int
        if self.isCompact {
            visible = DockPanelRowLayout.rowsPerFullColumn
        } else if let session = layout.session {
            visible = self.halfLayout(in: session, reservesHeader: layout.badge != nil).rows.count
        } else {
            return 0
        }
        return max(0, self.snapshot.providers.count - visible)
    }

    /// The AGENTS section's input, or nil when it is not shown. A pause that may hold agents always shows, even
    /// with Orca removed, so the panel keeps saying so and keeps its Resume control.
    var agents: DockAgentsSummary? {
        guard let agents = self.snapshot.agents, agents.status != .notInstalled || agents.pause != .running else {
            return nil
        }
        return agents
    }

    /// Where everything goes at the current size. Nil while the panel is too small to draw.
    var sectionLayout: DockUsageSectionLayout? {
        guard let content = self.contentRect else { return nil }
        return DockUsageSectionLayout(
            bounds: self.bounds,
            content: content,
            metrics: self.metrics,
            edge: self.edge,
            isCompact: self.isCompact,
            showsAgents: self.agents != nil,
            badgeWidth: self.agents.map { self.agentsBadgeContent(for: $0).width } ?? 0,
            hairline: self.hairline,
            notice: self.accessibilityNoticeRect)
    }

    /// `rect` ended short of the Accessibility notice, when the notice sits over it: the readout makes room, so the
    /// notice keeps the same corner at every size.
    func clearingNotice(_ rect: CGRect) -> CGRect {
        Self.clearing(self.accessibilityNoticeRect, from: rect, scale: self.metrics.scale)
    }

    nonisolated static func clearing(_ notice: CGRect?, from rect: CGRect, scale: CGFloat) -> CGRect {
        guard let notice, rect.intersects(notice) else { return rect }
        var clear = rect
        clear.size.width = max(0, notice.minX - 2 * scale - rect.minX)
        return clear
    }

    /// The inside of the full or narrow section, when one is shown.
    func agentsSectionLayout(in layout: DockUsageSectionLayout) -> DockAgentsSectionLayout? {
        guard let agents, let style = layout.agentsStyle, style != .badge,
              let section = layout.agentsSection, let region = layout.agentsRegion
        else { return nil }
        return DockAgentsSectionLayout(
            section: section,
            region: region,
            style: style,
            summary: agents,
            bounds: self.bounds,
            metrics: self.metrics,
            edge: self.edge,
            notice: self.accessibilityNoticeRect)
    }

    // MARK: - Click routing

    /// Which part of the AGENTS section `point` (view coordinates) falls on; nil outside it.
    func agentsHitTarget(at point: CGPoint) -> DockAgentsHitTarget? {
        // The Accessibility notice lies over the section's corner at some sizes, and takes the click there.
        if self.accessibilityNoticeHitRect?.contains(point) == true { return nil }
        guard let agents, let layout = self.sectionLayout else { return nil }
        if let badgeHit = layout.badgeHitRect {
            guard badgeHit.contains(point) else { return nil }
            return agents.pause.isPaused ? .pauseButton : .agents
        }
        guard let region = layout.agentsRegion, region.contains(point) else { return nil }
        if let inner = self.agentsSectionLayout(in: layout) {
            if inner.glyphHitRect?.contains(point) == true { return .pauseButton }
            if inner.resumeHitRect?.contains(point) == true { return .resumeButton }
        }
        return .agents
    }

    override func handleClick(at point: CGPoint?) {
        if self.handleAccessibilityNoticeClick(at: point) { return }
        if let point, let onAgentsClick, let target = self.agentsHitTarget(at: point) {
            DockClickTrace.log("agentsClick target=\(target)")
            onAgentsClick(target)
            return
        }
        super.handleClick(at: point)
    }

    override func hoverLocationChanged(_ point: CGPoint?) {
        self.hoverLocation = point
        self.updateHoveredAgentsTarget()
    }

    private func updateHoveredAgentsTarget() {
        let target = self.hoverLocation.flatMap { self.agentsHitTarget(at: $0) }
        let inAgents = target != nil
        if inAgents != self.isPointerInAgents {
            self.isPointerInAgents = inAgents
            if inAgents { self.onAgentsHover?() }
        }
        // Only the two controls react; the section as a whole shares the panel's own hover wash.
        let control = target == .agents && self.sectionLayout?.badge == nil ? nil : target
        guard control != self.hoveredAgentsTarget else { return }
        self.hoveredAgentsTarget = control
        self.needsDisplay = true
    }

    // MARK: - Hover previews

    /// The hover-preview rectangles, which never overlap, and what each one describes.
    var toolTipRegions: [(rect: CGRect, part: DockUsageToolTipPart)] {
        guard self.agents != nil, let layout = self.sectionLayout else { return [] }
        var specific: [(CGRect, DockUsageToolTipPart)] = []
        let agentsArea: CGRect
        if let badgeHit = layout.badgeHitRect {
            agentsArea = badgeHit.intersection(self.bounds)
        } else if let region = layout.agentsRegion {
            agentsArea = region.intersection(self.bounds)
            if let inner = self.agentsSectionLayout(in: layout) {
                if let glyph = inner.glyphHitRect {
                    specific.append((glyph.intersection(self.bounds), .pauseButton))
                }
                if let resume = inner.resumeHitRect {
                    specific.append((resume.intersection(self.bounds), .resumeButton))
                }
                for (row, content) in zip(inner.rows, inner.rowContents) {
                    let part: DockUsageToolTipPart
                    switch content {
                    case let .attention(index): part = .attention(index)
                    case let .more(count): part = .more(count)
                    case .active, .peak, .frozen, .pauseTime, .resume: continue
                    }
                    // Rows reach across the whole region so the preview does not flicker between them.
                    let gap = 1 * self.metrics.scale
                    let rect = CGRect(x: region.minX, y: row.minY - gap, width: region.width, height: row.height
                        + gap * 2)
                    specific.append((rect, part))
                }
            }
        } else {
            return []
        }
        var regions: [(rect: CGRect, part: DockUsageToolTipPart)] = []
        var taken: [CGRect] = []
        for (rect, part) in specific where !rect.isEmpty {
            for piece in Self.subtracting(taken, from: [rect]) {
                regions.append((piece, part))
            }
            taken.append(rect)
        }
        for piece in Self.subtracting(taken, from: [agentsArea]) {
            regions.append((piece, .agents))
        }
        for piece in Self.subtracting([agentsArea], from: [self.bounds]) {
            regions.append((piece, .usage))
        }
        return regions.filter { $0.rect.width > 0.01 && $0.rect.height > 0.01 }
    }

    override func applyToolTips(description: String) {
        self.toolTip = nil
        self.removeAllToolTips()
        self.toolTipParts = [:]
        let regions = self.toolTipRegions
        guard !regions.isEmpty else {
            super.applyToolTips(description: description)
            return
        }
        for region in regions {
            let tag = self.addToolTip(region.rect, owner: self, userData: nil)
            self.toolTipParts[tag] = region.part
        }
    }

    /// The preview for one part of the panel, built when AppKit asks so ages are current.
    func toolTipText(for part: DockUsageToolTipPart) -> String {
        self.withAccessibilityNotice(self.partDescription(for: part))
    }

    private func partDescription(for part: DockUsageToolTipPart) -> String {
        let now = self.now()
        guard let agents else { return self.usageDescription(now: now) }
        switch part {
        case .usage:
            return self.usageDescription(now: now)
        case .agents:
            return DockAgentsFormatting.summary(for: agents, now: now)
        case let .attention(index):
            guard agents.attention.indices.contains(index) else {
                return DockAgentsFormatting.summary(for: agents, now: now)
            }
            return DockAgentsFormatting.attentionPreview(for: agents.attention[index], now: now)
        case let .more(count):
            return DockAgentsFormatting.morePreview(for: Array(agents.attention.suffix(count)), now: now)
        case .pauseButton:
            if case let .failed(message) = agents.pause {
                return DockAgentsFormatting.pauseSentence(.failed(message: message), now: now)
                    ?? DockAgentsText.string("dock_agents_pause_problem")
            }
            return DockAgentsText.string("dock_agents_tip_pause")
        case .resumeButton:
            let detail = DockAgentsFormatting.pauseSentence(agents.pause, now: now).map { "\n\($0)" } ?? ""
            return DockAgentsText.string("dock_agents_tip_resume") + detail
        }
    }

    /// `rects` with every rectangle in `holes` cut out, as non-overlapping rectangles.
    static func subtracting(_ holes: [CGRect], from rects: [CGRect]) -> [CGRect] {
        holes.reduce(rects) { pieces, hole in
            pieces.flatMap { piece -> [CGRect] in
                let cut = piece.intersection(hole)
                guard !cut.isNull, cut.width > 0, cut.height > 0 else { return [piece] }
                return [
                    CGRect(x: piece.minX, y: cut.maxY, width: piece.width, height: piece.maxY - cut.maxY),
                    CGRect(x: piece.minX, y: piece.minY, width: piece.width, height: cut.minY - piece.minY),
                    CGRect(x: piece.minX, y: cut.minY, width: cut.minX - piece.minX, height: cut.height),
                    CGRect(x: cut.maxX, y: cut.minY, width: piece.maxX - cut.maxX, height: cut.height),
                ].filter { $0.width > 0 && $0.height > 0 }
            }
        }
    }

    // MARK: - Accessibility actions

    /// Show agents, pause and resume, beside the panel's own press (usage menu) and show-menu actions.
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        // First while Accessibility is missing, as in the context menu.
        let notice = self.accessibilityNoticeActions
        guard let agents, self.onAgentsClick != nil else {
            return notice.isEmpty ? super.accessibilityCustomActions() : notice
        }
        var actions = notice + [self.agentsAction(DockAgentsText.string("dock_agents_action_show"), target: .agents)]
        switch agents.pause {
        case .paused, .failed:
            // A pause that went wrong may still hold agents: resuming is always offered, and always safe.
            actions.append(self.agentsAction(
                DockAgentsText.string("dock_agents_action_resume"),
                target: .resumeButton))
            actions.append(self.agentsAction(
                DockAgentsText.string("dock_agents_action_pause_options"),
                target: .pauseButton))
        case .running:
            if DockAgentsSectionLayout.mayHaveAgents(agents) {
                actions.append(self.agentsAction(
                    DockAgentsText.string("dock_agents_action_pause"),
                    target: .pauseButton))
            }
        case .pausing, .resuming:
            break
        }
        return actions
    }

    private func agentsAction(_ name: String, target: DockAgentsHitTarget) -> NSAccessibilityCustomAction {
        NSAccessibilityCustomAction(name: name) { [weak self] in
            guard let self, self.onAgentsClick != nil else { return false }
            DockClickTrace.log("accessibilityAgentsAction target=\(target)")
            // The action usually opens a menu, which blocks while it tracks; answer the assistive app first. The run
            // loop, not a Swift task, runs it, so main-actor work can still update the menu while it is open.
            self.scheduleAgentsAction { [weak self] in
                self?.onAgentsClick?(target)
            }
            return true
        }
    }

    // MARK: - Drawing

    override func drawContent(in content: CGRect) {
        guard let layout = self.sectionLayout else { return }
        let agents = self.agents
        let now = self.now()
        guard !self.snapshot.providers.isEmpty else {
            self.drawCenteredMessage(self.snapshot.emptyText, in: layout.usage)
            if let agents {
                self.drawSeparators(layout)
                self.drawAgentsSection(layout, summary: agents, now: self.now())
            }
            return
        }
        if self.isCompact {
            self.drawCompactGrid(in: layout.usage, now: now)
        } else if let session = layout.session, let weekly = layout.weekly {
            self.drawSeparators(layout)
            let countdowns = self.countdownPlacement(now: now)
            // From the badge's left edge to the half's right: the badge itself keeps clear of the notice.
            let badgeHalfMaxX = (layout.badgeHalf == .session ? session : weekly).maxX
            let reserve = layout.badge.map { badgeHalfMaxX - $0.minX + 3 * self.metrics.scale }
            let headerStyle = self.headerStyle(in: layout)
            self.drawHalf(
                .session,
                title: self.snapshot.sessionTitle,
                in: session,
                trailingReserve: layout.badgeHalf == .session ? reserve : nil,
                reservesHeader: layout.badge != nil,
                headerStyle: headerStyle,
                countdowns: countdowns,
                now: now)
            self.drawHalf(
                .weekly,
                title: self.snapshot.weeklyTitle,
                in: weekly,
                trailingReserve: layout.badgeHalf == .weekly ? reserve : nil,
                reservesHeader: layout.badge != nil,
                headerStyle: headerStyle,
                hiddenCount: self.hiddenProviderCount,
                countdowns: countdowns,
                now: now)
        }
        if let agents {
            self.drawAgentsSection(layout, summary: agents, now: self.now())
        }
    }

    private func drawSeparators(_ layout: DockUsageSectionLayout) {
        NSColor.labelColor.withAlphaComponent(0.14).setFill()
        for separator in layout.separators {
            separator.fill()
        }
    }

    /// One icon wide: a small grid with a session column and a weekly column, one row per provider.
    private func drawCompactGrid(in content: CGRect, now: Date) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let scale = self.metrics.scale
        let providers = Array(self.snapshot.providers.prefix(DockPanelRowLayout.rowsPerFullColumn))
        let iconColumn = 10 * scale
        let columnGap = 3 * scale
        let columnWidth = (content.width - iconColumn - columnGap * 2) / 2
        let columns: [(kind: DockUsageWindowKind, title: String, minX: CGFloat)] = [
            (.session, self.snapshot.sessionTitle, content.minX + iconColumn + columnGap),
            (.weekly, self.snapshot.weeklyTitle, content.maxX - columnWidth),
        ]

        // Column headers shrink to their initials: "S" and "W".
        let headerHeight = DockUsageSectionLayout.headerHeight(metrics: self.metrics)
        // The Accessibility notice takes the corner: "W" moves left of it, and "S" half as far to stay evenly spaced.
        let lastColumn = CGRect(
            x: content.maxX - columnWidth, y: content.maxY - headerHeight, width: columnWidth, height: headerHeight)
        let shift = lastColumn.maxX - self.clearingNotice(lastColumn).maxX
        for column in columns {
            let header = self.headerText(String(column.title.prefix(1)))
            let inset = column.kind == .weekly ? shift : shift / 2
            header.draw(at: CGPoint(
                x: column.minX + columnWidth - inset - header.size().width,
                y: content.maxY - headerHeight))
        }

        // The corner above the icons is free while no agents badge sits there.
        if self.agents == nil, let more = self.hiddenCountText(self.hiddenProviderCount) {
            more.draw(at: CGPoint(x: content.minX, y: content.maxY - headerHeight))
        }

        let rowsTop = content.maxY - headerHeight - 2 * scale
        let rowGap = 2 * scale
        let rowCount = CGFloat(max(1, providers.count))
        let rowHeight = (rowsTop - content.minY - (rowCount - 1) * rowGap) / rowCount
        let barHeight = max(2, (2.5 * scale).rounded())

        let numberSize = self.sharedValueSize(
            for: providers.flatMap { provider in columns.map { self.displayValue(provider.window($0.kind)) } },
            unit: "",
            preferredSize: min(13 * scale, rowHeight - barHeight - 1 * scale),
            fitting: columnWidth)

        for (index, provider) in providers.enumerated() {
            let rowMinY = rowsTop - CGFloat(index + 1) * rowHeight - CGFloat(index) * rowGap
            let textArea = CGRect(
                x: content.minX,
                y: rowMinY + barHeight + 1 * scale,
                width: content.width,
                height: rowHeight - barHeight - 1 * scale)

            context.saveGState()
            if provider.isOutdated(now: now) {
                context.setAlpha(0.45)
            }
            let iconSide = min(iconColumn, textArea.height)
            self.drawIcon(for: provider, in: CGRect(
                x: content.minX,
                y: textArea.midY - iconSide / 2,
                width: iconSide,
                height: iconSide))

            for column in columns {
                self.drawReading(
                    provider.cell(column.kind, now: now),
                    tint: provider.tint,
                    in: CGRect(x: column.minX, y: textArea.minY, width: columnWidth, height: textArea.height),
                    bar: CGRect(x: column.minX, y: rowMinY, width: columnWidth, height: barHeight),
                    numberSize: numberSize)
            }
            context.restoreGState()
        }
    }

    // MARK: - Halves

    /// Where one half's header and provider rows go. Both halves of a panel are laid out alike.
    ///
    /// A side Dock's halves are much taller than two rows need. Their rows stop growing at ``sideRowHeight`` and the
    /// header and rows are centred together, so a figure stays with its own bar.
    func halfLayout(in rect: CGRect, reservesHeader: Bool) -> DockHalfLayout {
        let scale = self.metrics.scale
        // The header is the first thing to go when the Dock is set very small.
        let showsHeader = self.metrics.tileSize >= DockUsageSectionLayout.headerMinimumTileSize
        let headerHeight = DockUsageSectionLayout.headerHeight(metrics: self.metrics)
        let headerBlock = showsHeader || reservesHeader ? headerHeight + 3 * scale : 0
        let layout = DockPanelRowLayout(
            providerCount: self.snapshot.providers.count,
            availableWidth: rect.width,
            scale: scale)
        guard layout.visibleCount > 0 else {
            return DockHalfLayout(header: nil, rows: [], isLarge: false)
        }

        let rowGap = 2 * scale
        let gaps = CGFloat(layout.rowsPerColumn - 1) * rowGap
        var rowHeight = (rect.height - headerBlock - gaps) / CGFloat(layout.rowsPerColumn)
        var top = rect.maxY
        let tallest = Self.sideRowHeight * scale
        if !self.edge.isHorizontal, rowHeight > tallest {
            rowHeight = tallest
            top = rect.midY + (headerBlock + gaps + CGFloat(layout.rowsPerColumn) * rowHeight) / 2
        }
        let rows = (0..<layout.visibleCount).map { index in
            let column = index / layout.rowsPerColumn
            let row = index % layout.rowsPerColumn
            return CGRect(
                x: rect.minX + CGFloat(column) * (layout.columnWidth + layout.columnGap),
                y: top - headerBlock - CGFloat(row + 1) * rowHeight - CGFloat(row) * rowGap,
                width: layout.columnWidth,
                height: rowHeight)
        }
        let header = showsHeader
            ? CGRect(x: rect.minX, y: top - headerHeight, width: rect.width, height: headerHeight) : nil
        return DockHalfLayout(header: header, rows: rows, isLarge: layout.isLarge)
    }

    /// The tallest a side Dock's provider row grows, bar included, in reference points.
    static let sideRowHeight: CGFloat = 30
    /// The shortest side Dock row with room for a countdown on a line of its own under the figure.
    private static let rowHeightForCountdownBelow: CGFloat = 28

    /// One size for every number in the panel, both halves included.
    private func halvesNumberSize(_ half: DockHalfLayout) -> CGFloat {
        guard let width = half.rows.first?.width else { return 0 }
        let scale = self.metrics.scale
        let visible = self.snapshot.providers.prefix(half.rows.count)
        return self.sharedValueSize(
            for: visible.flatMap { [self.displayValue($0.session), self.displayValue($0.weekly)] },
            unit: "%",
            preferredSize: (half.isLarge ? 24 : 15) * scale,
            fitting: width - (half.isLarge ? 15 : 11) * scale - 2 * scale)
    }

    /// The parts of one provider row: the icon on the left and the figure right-aligned, above the bar. With the
    /// countdown below, its line sits between them.
    private func rowGeometry(_ rect: CGRect, isLarge: Bool, countdownBelow: Bool) -> DockProviderRowGeometry {
        let scale = self.metrics.scale
        let barHeight = max(2, ((isLarge ? 4 : 3) * scale).rounded())
        let bar = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: barHeight)
        let countdownLine = countdownBelow
            ? CGRect(x: rect.minX, y: bar.maxY + 1 * scale, width: rect.width, height: 9 * scale) : nil
        let textMinY = (countdownLine?.maxY ?? bar.maxY) + (countdownBelow ? 0 : 1 * scale)
        let text = CGRect(x: rect.minX, y: textMinY, width: rect.width, height: rect.maxY - textMinY)
        let iconSide = min(text.height, (isLarge ? 15 : 11) * scale)
        let icon = CGRect(x: text.minX, y: text.midY - iconSide / 2, width: iconSide, height: iconSide)
        let number = CGRect(
            x: icon.maxX + 2 * scale, y: text.minY, width: text.maxX - icon.maxX - 2 * scale, height: text.height)
        return DockProviderRowGeometry(icon: icon, number: number, bar: bar, countdownLine: countdownLine)
    }

    // MARK: - Reset countdowns

    private func countdownText(_ cell: DockUsageCell, now: Date) -> NSAttributedString? {
        guard case let .measured(window) = cell, let resetsAt = window.resetsAt else { return nil }
        return NSAttributedString(
            string: DockUsageFormatting.compactReset(at: resetsAt, now: now),
            attributes: [
                .font: Self.roundedDigitFont(ofSize: 8.5 * self.metrics.scale, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
    }

    /// Where the reset countdowns go, decided once for the whole panel: every measured row with a reset, in both
    /// halves, shows one, or none does. Beside the figure where all of them fit; otherwise, on a side Dock with
    /// height to spare, on a line under it.
    func countdownPlacement(now: Date) -> DockCountdownPlacement {
        guard !self.isCompact, let layout = self.sectionLayout, let session = layout.session else { return .none }
        let half = self.halfLayout(in: session, reservesHeader: layout.badge != nil)
        let numberSize = self.halvesNumberSize(half)
        let scale = self.metrics.scale
        let providers = Array(self.snapshot.providers.prefix(half.rows.count))
        let fitsBeside = zip(providers, half.rows).allSatisfy { provider, row in
            let geometry = self.rowGeometry(row, isLarge: half.isLarge, countdownBelow: false)
            return [DockUsageWindowKind.session, .weekly].allSatisfy { kind in
                let cell = provider.cell(kind, now: now)
                guard let countdown = self.countdownText(cell, now: now), case let .measured(window) = cell else {
                    return true
                }
                let number = self.valueText(
                    self.displayValue(window), unit: "%", color: .labelColor, preferredSize: numberSize,
                    fitting: geometry.number.width)
                let room = geometry.number.maxX - number.text.size().width - (geometry.icon.maxX + 4 * scale)
                return room >= countdown.size().width + 5 * scale
            }
        }
        if fitsBeside { return .beside }
        let tallEnough = (half.rows.first?.height ?? 0) >= Self.rowHeightForCountdownBelow * scale - 0.01
        return !self.edge.isHorizontal && tallEnough ? .below : .none
    }

    // MARK: - Headers

    /// "+2" for providers there is no room for; nil when all are shown.
    private func hiddenCountText(_ count: Int) -> NSAttributedString? {
        guard count > 0 else { return nil }
        return NSAttributedString(string: "+\(count)", attributes: [
            .font: self.headerFont,
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }

    /// A half's title as its header draws it.
    func usageHeaderText(
        _ title: String,
        style: DockUsageHeaderStyle,
        color: NSColor = .secondaryLabelColor) -> NSAttributedString
    {
        switch style {
        case .regular:
            return self.headerText(title, color: color)
        case .small:
            return NSAttributedString(string: title.uppercased(), attributes: [
                .font: NSFont.systemFont(ofSize: 6.5 * self.metrics.scale, weight: .semibold),
                .foregroundColor: color,
                .kern: 0.2 * self.metrics.scale,
            ])
        case .initial:
            return self.headerText(String(title.prefix(1)), color: color)
        }
    }

    /// One style for both titles, so they match: the usual one; a smaller one where the agents badge or "+2" leaves
    /// too little room; initials where even that does not fit.
    func headerStyle(in layout: DockUsageSectionLayout) -> DockUsageHeaderStyle {
        guard let session = layout.session, let weekly = layout.weekly else { return .initial }
        let scale = self.metrics.scale
        let more = self.hiddenCountText(self.hiddenProviderCount).map { $0.size().width + 3 * scale } ?? 0
        // What each title has: its half, less the agents badge or the Accessibility notice over its header.
        func room(_ kind: DockUsageWindowKind, _ half: CGRect) -> CGFloat {
            if layout.badgeHalf == kind, let badge = layout.badge {
                return badge.minX - 3 * scale - half.minX
            }
            let header = self.halfLayout(in: half, reservesHeader: layout.badge != nil).header
            return header.map { self.clearingNotice($0).width } ?? half.width
        }
        let titles: [(String, CGFloat)] = [
            (self.snapshot.sessionTitle, room(.session, session)),
            (self.snapshot.weeklyTitle, room(.weekly, weekly) - more),
        ]
        return [DockUsageHeaderStyle.regular, .small].first { style in
            titles.allSatisfy { self.usageHeaderText($0.0, style: style).size().width <= $0.1 }
        } ?? .initial
    }

    private func drawHalf(
        _ kind: DockUsageWindowKind,
        title: String,
        in rect: CGRect,
        trailingReserve: CGFloat? = nil,
        reservesHeader: Bool = false,
        headerStyle: DockUsageHeaderStyle,
        hiddenCount: Int = 0,
        countdowns: DockCountdownPlacement,
        now: Date)
    {
        let half = self.halfLayout(in: rect, reservesHeader: reservesHeader)
        if let headerRect = half.header {
            var available = min(rect.width - (trailingReserve ?? 0), self.clearingNotice(headerRect).width)
            if let more = self.hiddenCountText(hiddenCount) {
                more.draw(at: CGPoint(x: rect.minX + available - more.size().width, y: headerRect.minY))
                available -= more.size().width + 3 * self.metrics.scale
            }
            let header = self.usageHeaderText(title, style: headerStyle)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: CGRect(x: rect.minX, y: rect.minY, width: max(0, available), height: rect.height))
                .addClip()
            header.draw(at: CGPoint(x: headerRect.minX, y: headerRect.minY))
            NSGraphicsContext.restoreGraphicsState()
        }

        let numberSize = self.halvesNumberSize(half)
        for (provider, row) in zip(self.snapshot.providers, half.rows) {
            self.drawRow(
                provider: provider,
                cell: provider.cell(kind, now: now),
                in: row,
                isLarge: half.isLarge,
                numberSize: numberSize,
                countdowns: countdowns,
                now: now)
        }
    }

    /// The number shown for a window: quota left, or quota used when the user prefers that.
    private func displayValue(_ window: DockUsageWindow?) -> String? {
        window.map { "\($0.shownPercent(showsUsed: self.snapshot.showsUsed))" }
    }

    private func drawRow(
        provider: DockProviderUsage,
        cell: DockUsageCell,
        in rect: CGRect,
        isLarge: Bool,
        numberSize: CGFloat,
        countdowns: DockCountdownPlacement,
        now: Date)
    {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let geometry = self.rowGeometry(rect, isLarge: isLarge, countdownBelow: countdowns == .below)
        // Non-template artwork is an official logo, drawn as published: an outdated row fades, its logo does not.
        let isArtwork = provider.icon.map { !$0.isTemplate } ?? false
        if isArtwork { self.drawIcon(for: provider, in: geometry.icon) }
        if provider.isOutdated(now: now) {
            context.setAlpha(0.45)
        }
        if !isArtwork { self.drawIcon(for: provider, in: geometry.icon) }
        self.drawReading(cell, tint: provider.tint, in: geometry.number, bar: geometry.bar, numberSize: numberSize)

        guard countdowns != .none, let countdown = self.countdownText(cell, now: now) else { return }
        let size = countdown.size()
        if let line = geometry.countdownLine {
            countdown.draw(at: CGPoint(x: line.maxX - size.width, y: line.midY - size.height / 2))
        } else {
            countdown.draw(at: CGPoint(
                x: geometry.icon.maxX + 4 * self.metrics.scale,
                y: geometry.number.midY - size.height / 2))
        }
    }

    /// Draws one window's figure and bar, in the compact grid and the standard rows alike.
    private func drawReading(
        _ cell: DockUsageCell,
        tint: NSColor,
        in textArea: CGRect,
        bar: CGRect,
        numberSize: CGFloat)
    {
        if !cell.showsTrack {
            // No track: an empty one would read as a missing or used-up quota.
            self.drawNoLimit(in: textArea, numberSize: numberSize)
            return
        }
        let window: DockUsageWindow? = if case let .measured(window) = cell {
            window
        } else {
            nil
        }
        let state = window?.quotaState(showsUsed: self.snapshot.showsUsed) ?? .normal
        // With nothing left there is no fill to colour, so the empty track itself says it.
        if state == .exhausted, !self.snapshot.showsUsed {
            self.drawExhaustedTrack(in: bar)
        } else {
            self.drawMeter(
                in: bar,
                fraction: window.map { $0.displayPercent(showsUsed: self.snapshot.showsUsed) / 100 },
                color: state.color(normal: tint))
        }

        let number = self.valueText(
            self.displayValue(window),
            unit: self.isCompact ? "" : "%",
            color: state.color(normal: .labelColor),
            preferredSize: numberSize,
            fitting: textArea.width)
        let x = textArea.maxX - number.text.size().width
        number.text.draw(at: CGPoint(
            x: x,
            y: textArea.midY - number.font.capHeight / 2 + number.font.descender))
    }

    /// A faintly red, outlined track. Anything stronger reads as a full bar, which means plenty left; the red figure
    /// carries the alarm.
    private func drawExhaustedTrack(in bar: CGRect) {
        let radius = bar.height / 2
        NSColor.systemRed.withAlphaComponent(0.25).setFill()
        NSBezierPath(roundedRect: bar, xRadius: radius, yRadius: radius).fill()
        let outline = NSBezierPath(
            roundedRect: bar.insetBy(dx: 0.5, dy: 0.5), xRadius: radius - 0.5, yRadius: radius - 0.5)
        outline.lineWidth = 1
        NSColor.systemRed.setStroke()
        outline.stroke()
    }

    /// The words for an omitted limit: "No limit" where it fits `width`, otherwise "∞" (the one-icon grid, and
    /// longer translations in narrow columns).
    func noLimitText(fitting width: CGFloat, numberSize: CGFloat) -> NSAttributedString {
        func text(_ string: String, size: CGFloat) -> NSAttributedString {
            NSAttributedString(string: string, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
        }
        let scale = self.metrics.scale
        // Grows a little with the figures, so a lone provider's large row does not get a footnote.
        let words = text(DockUsageText.string("dock_usage_no_limit"), size: max(9.5 * scale, numberSize * 0.55))
        // A lone glyph needs more size than words to carry the same weight.
        return words.size().width <= width ? words : text("∞", size: numberSize)
    }

    private func drawNoLimit(in textArea: CGRect, numberSize: CGFloat) {
        let label = self.noLimitText(fitting: textArea.width, numberSize: numberSize)
        guard let font = label.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else { return }
        // On the same baseline as the figures beside it.
        let baseline = textArea.midY - DockPanelContentView.roundedDigitFont(ofSize: numberSize, weight: .bold)
            .capHeight / 2
        label.draw(at: CGPoint(x: textArea.maxX - label.size().width, y: baseline + font.descender))
    }

    private func drawIcon(for provider: DockProviderUsage, in rect: CGRect) {
        // The panel is always dark (every background style sets darkAqua), whatever the system appearance, so icons
        // that pick a variant by appearance, and the template tint below, must draw as on dark.
        guard let dark = NSAppearance(named: .darkAqua) else {
            self.drawIconInCurrentAppearance(for: provider, in: rect)
            return
        }
        dark.performAsCurrentDrawingAppearance {
            self.drawIconInCurrentAppearance(for: provider, in: rect)
        }
    }

    private func drawIconInCurrentAppearance(for provider: DockProviderUsage, in rect: CGRect) {
        guard let image = provider.icon, image.size.width > 0, image.size.height > 0 else {
            // No artwork: a dot in the provider's colour still tells the rows apart.
            let side = rect.width * 0.62
            provider.tint.setFill()
            NSBezierPath(ovalIn: CGRect(
                x: rect.midX - side / 2,
                y: rect.midY - side / 2,
                width: side,
                height: side)).fill()
            return
        }

        let fit = min(rect.width / image.size.width, rect.height / image.size.height)
        let size = CGSize(width: image.size.width * fit, height: image.size.height * fit)
        let target = CGRect(
            x: rect.midX - size.width / 2,
            y: rect.midY - size.height / 2,
            width: size.width,
            height: size.height)

        guard image.isTemplate, let context = NSGraphicsContext.current?.cgContext else {
            image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
            return
        }
        // Tint the template inside its own layer so the fill only lands on the glyph's pixels.
        context.saveGState()
        context.beginTransparencyLayer(in: target, auxiliaryInfo: nil)
        image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
        NSColor.labelColor.withAlphaComponent(0.9).setFill()
        target.fill(using: .sourceAtop)
        context.endTransparencyLayer()
        context.restoreGState()
    }
}

/// How provider rows are arranged inside one half of the panel.
///
/// Each half shows up to two rows per column and adds columns as the panel gets wider,
/// so a 2-icon panel shows two providers and a 4-icon panel shows four.
struct DockPanelRowLayout: Equatable {
    static let rowsPerFullColumn = 2

    let visibleCount: Int
    let rowsPerColumn: Int
    let columnWidth: CGFloat
    let columnGap: CGFloat
    /// A lone provider gets one large row instead of a small one.
    let isLarge: Bool

    init(providerCount: Int, availableWidth: CGFloat, scale: CGFloat) {
        let minimumColumnWidth = 44 * scale
        let columnGap = 8 * scale
        let fittingColumns = max(1, Int((availableWidth + columnGap) / (minimumColumnWidth + columnGap)))
        let capacity = fittingColumns * Self.rowsPerFullColumn
        let visibleCount = max(0, min(providerCount, capacity))
        let rowsPerColumn = min(Self.rowsPerFullColumn, max(1, visibleCount))
        let usedColumns = max(1, Int((Double(visibleCount) / Double(rowsPerColumn)).rounded(.up)))

        self.visibleCount = visibleCount
        self.rowsPerColumn = rowsPerColumn
        self.columnGap = columnGap
        self.columnWidth = (availableWidth - CGFloat(usedColumns - 1) * columnGap) / CGFloat(usedColumns)
        self.isLarge = visibleCount == 1
    }
}

/// How the two halves' titles are drawn.
enum DockUsageHeaderStyle: Equatable {
    case regular
    case small
    case initial
}

/// One half's header row and provider rows, top left first.
struct DockHalfLayout: Equatable {
    var header: CGRect?
    var rows: [CGRect]
    var isLarge: Bool
}

/// The parts of one provider row.
struct DockProviderRowGeometry: Equatable {
    var icon: CGRect
    var number: CGRect
    var bar: CGRect
    var countdownLine: CGRect?
}

/// Where a panel's reset countdowns are drawn.
enum DockCountdownPlacement: Equatable {
    case beside
    case below
    case none
}

/// A part of the usage panel with a hover preview of its own.
enum DockUsageToolTipPart: Equatable {
    case usage
    case agents
    case attention(Int)
    case more(Int)
    case pauseButton
    case resumeButton
}

extension DockUsageContentView: NSViewToolTipOwner {
    func view(
        _ view: NSView,
        stringForToolTip tag: NSView.ToolTipTag,
        point: NSPoint,
        userData data: UnsafeMutableRawPointer?) -> String
    {
        self.toolTipText(for: self.toolTipParts[tag] ?? .usage)
    }
}
