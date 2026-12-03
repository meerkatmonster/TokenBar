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
        let usage = DockUsageFormatting.summary(for: self.snapshot, now: now)
        guard let agents else { return usage }
        return usage + "\n" + DockAgentsFormatting.summary(for: agents, now: now)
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
            hairline: self.hairline)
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
            edge: self.edge)
    }

    // MARK: - Click routing

    /// Which part of the AGENTS section `point` (view coordinates) falls on; nil outside it.
    func agentsHitTarget(at point: CGPoint) -> DockAgentsHitTarget? {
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
        guard let agents else { return DockUsageFormatting.summary(for: self.snapshot, now: now) }
        switch part {
        case .usage:
            return DockUsageFormatting.summary(for: self.snapshot, now: now)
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
        guard let agents, self.onAgentsClick != nil else { return super.accessibilityCustomActions() }
        var actions = [self.agentsAction(DockAgentsText.string("dock_agents_action_show"), target: .agents)]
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
            if agents.status != .notRunning, agents.status != .notInstalled {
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
            let reserve = layout.badge.map { $0.width + 3 * self.metrics.scale }
            // When the badge leaves its half too little room for the title, both halves shrink to initials, so
            // they still match.
            var initials = false
            if let reserve, let half = layout.badgeHalf {
                let title = half == .session ? self.snapshot.sessionTitle : self.snapshot.weeklyTitle
                let width = (half == .session ? session : weekly).width - reserve
                initials = self.headerText(title).size().width > width
            }
            self.drawHalf(
                .session,
                title: self.snapshot.sessionTitle,
                in: session,
                trailingReserve: layout.badgeHalf == .session ? reserve : nil,
                reservesHeader: layout.badge != nil,
                initials: initials,
                now: now)
            self.drawHalf(
                .weekly,
                title: self.snapshot.weeklyTitle,
                in: weekly,
                trailingReserve: layout.badgeHalf == .weekly ? reserve : nil,
                reservesHeader: layout.badge != nil,
                initials: initials,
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
        for column in columns {
            let header = self.headerText(String(column.title.prefix(1)))
            header.draw(at: CGPoint(
                x: column.minX + columnWidth - header.size().width,
                y: content.maxY - headerHeight))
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

    /// - Parameters:
    ///   - trailingReserve: room kept free at the header's right end for the agents badge. The title shrinks to
    ///     its initial when it would not fit beside it.
    ///   - reservesHeader: keeps the header row even when the Dock is too small for header text, so the badge
    ///     never overlaps a row.
    ///   - initials: draws only the title's initial, as the one-icon grid does.
    private func drawHalf(
        _ kind: DockUsageWindowKind,
        title: String,
        in rect: CGRect,
        trailingReserve: CGFloat? = nil,
        reservesHeader: Bool = false,
        initials: Bool = false,
        now: Date)
    {
        let scale = self.metrics.scale
        var rowsRect = rect

        // The header is the first thing to go when the Dock is set very small.
        let showsHeader = self.metrics.tileSize >= DockUsageSectionLayout.headerMinimumTileSize
        if showsHeader || reservesHeader {
            let headerHeight = DockUsageSectionLayout.headerHeight(metrics: self.metrics)
            if showsHeader {
                let available = rect.width - (trailingReserve ?? 0)
                var header = self.headerText(title)
                if initials || header.size().width > available {
                    header = self.headerText(String(title.prefix(1)))
                }
                NSGraphicsContext.saveGraphicsState()
                NSBezierPath(rect: CGRect(x: rect.minX, y: rect.minY, width: max(0, available), height: rect.height))
                    .addClip()
                header.draw(at: CGPoint(x: rect.minX, y: rect.maxY - headerHeight))
                NSGraphicsContext.restoreGraphicsState()
            }
            rowsRect.size.height -= headerHeight + 3 * scale
        }

        let layout = DockPanelRowLayout(
            providerCount: self.snapshot.providers.count,
            availableWidth: rowsRect.width,
            scale: scale)
        guard layout.visibleCount > 0 else { return }

        let rowGap = 2 * scale
        let rowHeight = (rowsRect.height - CGFloat(layout.rowsPerColumn - 1) * rowGap) / CGFloat(layout.rowsPerColumn)
        let visible = self.snapshot.providers.prefix(layout.visibleCount)
        // One size for every number in the panel, both halves included.
        let numberSize = self.sharedValueSize(
            for: visible.flatMap { [self.displayValue($0.session), self.displayValue($0.weekly)] },
            unit: "%",
            preferredSize: (layout.isLarge ? 24 : 15) * scale,
            fitting: layout.columnWidth - (layout.isLarge ? 15 : 11) * scale - 2 * scale)
        for (index, provider) in visible.enumerated() {
            let column = index / layout.rowsPerColumn
            let row = index % layout.rowsPerColumn
            let rowRect = CGRect(
                x: rowsRect.minX + CGFloat(column) * (layout.columnWidth + layout.columnGap),
                y: rowsRect.maxY - CGFloat(row + 1) * rowHeight - CGFloat(row) * rowGap,
                width: layout.columnWidth,
                height: rowHeight)
            self.drawRow(
                provider: provider,
                cell: provider.cell(kind, now: now),
                in: rowRect,
                isLarge: layout.isLarge,
                numberSize: numberSize)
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
        numberSize: CGFloat)
    {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let scale = self.metrics.scale
        context.saveGState()
        defer { context.restoreGState() }
        let now = self.now()
        if provider.isOutdated(now: now) {
            context.setAlpha(0.45)
        }

        let barHeight = max(2, ((isLarge ? 4 : 3) * scale).rounded())
        let barRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: barHeight)

        // Icon on the left, number right-aligned, both centred in the space above the bar.
        let textArea = CGRect(
            x: rect.minX,
            y: barRect.maxY + 1 * scale,
            width: rect.width,
            height: rect.maxY - barRect.maxY - 1 * scale)
        let iconSide = min(textArea.height, (isLarge ? 15 : 11) * scale)
        let iconRect = CGRect(
            x: textArea.minX,
            y: textArea.midY - iconSide / 2,
            width: iconSide,
            height: iconSide)
        self.drawIcon(for: provider, in: iconRect)

        let numberMinX = iconRect.maxX + 2 * scale
        let numberArea = CGRect(
            x: numberMinX, y: textArea.minY, width: textArea.maxX - numberMinX, height: textArea.height)
        let numberStart = self.drawReading(
            cell, tint: provider.tint, in: numberArea, bar: barRect, numberSize: numberSize)

        // Wide columns have room for the reset countdown between the icon and the number.
        if case let .measured(window) = cell, let resetsAt = window.resetsAt, let numberStart {
            let countdown = NSAttributedString(
                string: DockUsageFormatting.compactReset(at: resetsAt, now: now),
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5 * scale, weight: .medium),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ])
            let countdownSize = countdown.size()
            let start = iconRect.maxX + 4 * scale
            if numberStart - start >= countdownSize.width + 5 * scale {
                countdown.draw(at: CGPoint(x: start, y: textArea.midY - countdownSize.height / 2))
            }
        }
    }

    /// Draws one window's figure and bar, in the compact grid and the standard rows alike. Returns where the figure
    /// starts, or nil when there is none.
    @discardableResult
    private func drawReading(
        _ cell: DockUsageCell,
        tint: NSColor,
        in textArea: CGRect,
        bar: CGRect,
        numberSize: CGFloat) -> CGFloat?
    {
        if !cell.showsTrack {
            // No track: an empty one would read as a missing or used-up quota.
            self.drawNoLimit(in: textArea, numberSize: numberSize)
            return nil
        }
        let window: DockUsageWindow? = if case let .measured(window) = cell {
            window
        } else {
            nil
        }
        let state = window?.quotaState(showsUsed: self.snapshot.showsUsed) ?? .normal
        self.drawMeter(
            in: bar,
            fraction: window.map { $0.displayPercent(showsUsed: self.snapshot.showsUsed) / 100 },
            color: state.color(normal: tint))
        // With nothing left there is no fill to colour, so the track itself turns red.
        if state == .exhausted, !self.snapshot.showsUsed {
            NSColor.systemRed.withAlphaComponent(0.45).setFill()
            NSBezierPath(roundedRect: bar, xRadius: bar.height / 2, yRadius: bar.height / 2).fill()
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
        return x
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
