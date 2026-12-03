import AppKit

// The usage panel's AGENTS section: where it goes at each panel size, what each of its rows shows, and how it is
// drawn. Geometry lives in plain structs so drawing, click routing and hover previews agree, and tests can check it.
//
// Sizes, by panel length in Dock icons:
// - 4–6 icons: a full section about 1.5 icons wide beside SESSION and WEEKLY, with a header (title and pause glyph)
//   and two rows: counts, or up to two attention rows, or one attention row and "+N more need you".
// - 3 icons: a narrow section with the counts only and a needs-you dot.
// - 1–2 icons: a corner badge with the active count and a dot, or a pause symbol while paused.
// Side Docks stack the section below WEEKLY. Workspace names are never drawn, only shown in hover previews.

// MARK: - Layout

/// How the AGENTS section appears at the panel's current size.
enum DockAgentsStyle: Equatable {
    case full
    case narrow
    case badge
}

/// Where the usage panel's parts go once the AGENTS section shares it.
struct DockUsageSectionLayout: Equatable {
    /// Panel length in Dock icons, recovered from its bounds.
    var tiles: Int
    /// One icon long: the S/W grid instead of two halves.
    var isCompact: Bool
    /// The session and weekly halves; nil for the compact grid.
    var session: CGRect?
    var weekly: CGRect?
    /// What the usage readout draws in: both halves, or the compact grid.
    var usage: CGRect
    var agentsStyle: DockAgentsStyle?
    /// The full or narrow section.
    var agentsSection: CGRect?
    /// The part of the panel the section owns for clicks and hover previews, out to the panel's edges.
    var agentsRegion: CGRect?
    /// The corner badge, and the larger corner a click on it may land in.
    var badge: CGRect?
    var badgeHitRect: CGRect?
    /// The half whose header row the badge shares (two icons long); nil for the compact grid.
    var badgeHalf: DockUsageWindowKind?
    var separators: [CGRect]

    static let fullTiles = 4
    static let narrowTiles = 3
    /// Below this icon size there is no room for header rows.
    static let headerMinimumTileSize: CGFloat = 34

    /// The panel length in Dock icons, inverting ``DockPanelMetrics/length(tiles:)``. A panel clipped by the
    /// screen rounds down.
    static func tiles(length: CGFloat, metrics: DockPanelMetrics) -> Int {
        let tiles = (length - metrics.barPadding * 2 + metrics.tileSpacing) / (metrics.tileSize + metrics.tileSpacing)
        return max(1, Int((tiles + 0.25).rounded(.down)))
    }

    static func headerHeight(metrics: DockPanelMetrics) -> CGFloat {
        (9 * metrics.scale).rounded(.up)
    }

    static func gap(metrics: DockPanelMetrics, edge: DockEdge) -> CGFloat {
        (edge.isHorizontal ? 12 : 10) * metrics.scale
    }

    init(
        bounds: CGRect,
        content: CGRect,
        metrics: DockPanelMetrics,
        edge: DockEdge,
        isCompact: Bool,
        showsAgents: Bool,
        badgeWidth: CGFloat = 0,
        hairline: CGFloat = 0.5)
    {
        let scale = metrics.scale
        let horizontal = edge.isHorizontal
        let gap = Self.gap(metrics: metrics, edge: edge)
        let headerHeight = Self.headerHeight(metrics: metrics)
        let tiles = Self.tiles(length: horizontal ? bounds.width : bounds.height, metrics: metrics)
        self.tiles = tiles
        self.isCompact = isCompact
        self.separators = []

        var style: DockAgentsStyle?
        if showsAgents {
            if isCompact || tiles < Self.narrowTiles {
                style = .badge
            } else if tiles >= Self.fullTiles, metrics.tileSize >= Self.headerMinimumTileSize {
                style = .full
            } else {
                style = .narrow
            }
        }
        self.agentsStyle = style

        // The section takes a fixed share along the Dock; usage keeps the rest.
        var usage = content
        if let style, style != .badge {
            let extent = style == .full
                ? (1.5 * metrics.tileSize + metrics.tileSpacing).rounded()
                : (0.85 * metrics.tileSize).rounded()
            let section: CGRect
            let region: CGRect
            if horizontal {
                section = CGRect(x: content.maxX - extent, y: content.minY, width: extent, height: content.height)
                usage.size.width = max(0, content.width - extent - gap)
                region = CGRect(
                    x: usage.maxX + gap / 2,
                    y: bounds.minY,
                    width: bounds.maxX - usage.maxX - gap / 2,
                    height: bounds.height)
            } else {
                section = CGRect(x: content.minX, y: content.minY, width: content.width, height: extent)
                usage = CGRect(
                    x: content.minX,
                    y: section.maxY + gap,
                    width: content.width,
                    height: max(0, content.maxY - section.maxY - gap))
                region = CGRect(
                    x: bounds.minX,
                    y: bounds.minY,
                    width: bounds.width,
                    height: section.maxY + gap / 2 - bounds.minY)
            }
            self.agentsSection = section
            self.agentsRegion = region
            self.separators.append(Self.separator(between: usage, and: section, gap: gap, horizontal: horizontal,
                                                  hairline: hairline))
        }
        self.usage = usage

        if isCompact {
            self.session = nil
            self.weekly = nil
        } else if horizontal {
            let width = (usage.width - gap) / 2
            let session = CGRect(x: usage.minX, y: usage.minY, width: width, height: usage.height)
            let weekly = CGRect(x: usage.maxX - width, y: usage.minY, width: width, height: usage.height)
            self.session = session
            self.weekly = weekly
            self.separators.insert(
                Self.separator(between: session, and: weekly, gap: gap, horizontal: true, hairline: hairline), at: 0)
        } else {
            // Side Docks stack the halves: session on top, weekly below.
            let height = (usage.height - gap) / 2
            let session = CGRect(x: usage.minX, y: usage.maxY - height, width: usage.width, height: height)
            let weekly = CGRect(x: usage.minX, y: usage.minY, width: usage.width, height: height)
            self.session = session
            self.weekly = weekly
            self.separators.insert(
                Self.separator(between: weekly, and: session, gap: gap, horizontal: false, hairline: hairline), at: 0)
        }

        if style == .badge {
            let width = max(badgeWidth, headerHeight)
            let top = content.maxY
            let badge: CGRect
            let hit: CGRect
            if isCompact {
                // The one-icon grid's header row is empty above the provider icons: the badge sits there.
                badge = CGRect(x: content.minX, y: top - headerHeight, width: width, height: headerHeight)
                let hitWidth = max(badge.maxX + 4 * scale - bounds.minX, bounds.width * 0.4)
                hit = CGRect(x: bounds.minX, y: badge.minY - 2 * scale, width: hitWidth,
                             height: bounds.maxY - badge.minY + 2 * scale)
                self.badgeHalf = nil
            } else {
                // Two icons: the top-right corner, in the header row of the weekly half (session on a side Dock).
                badge = CGRect(x: content.maxX - width, y: top - headerHeight, width: width, height: headerHeight)
                let hitMinX = min(badge.minX - 4 * scale, bounds.maxX - bounds.width * 0.3)
                hit = CGRect(x: hitMinX, y: badge.minY - 2 * scale, width: bounds.maxX - hitMinX,
                             height: bounds.maxY - badge.minY + 2 * scale)
                self.badgeHalf = horizontal ? .weekly : .session
            }
            self.badge = badge
            self.badgeHitRect = hit
        }
    }

    private static func separator(
        between first: CGRect,
        and second: CGRect,
        gap: CGFloat,
        horizontal: Bool,
        hairline: CGFloat) -> CGRect
    {
        if horizontal {
            let height = first.height * 0.72
            let x = first.maxX + gap / 2
            return CGRect(x: x - hairline / 2, y: first.midY - height / 2, width: hairline, height: height)
        }
        let width = first.width * 0.72
        let y = first.maxY + gap / 2
        return CGRect(x: first.midX - width / 2, y: y - hairline / 2, width: width, height: hairline)
    }
}

/// What one of the section's two rows shows.
enum DockAgentsRow: Equatable {
    /// "active" and the active count.
    case active
    /// "peak today" and today's peak.
    case peak
    /// An attention item, by its index in ``DockAgentsSummary/attention``.
    case attention(Int)
    /// "+N more need you", for the attention items past the rows.
    case more(Int)
    /// While paused: how many agents are paused.
    case frozen
    /// While paused, on a side Dock whose header has no room for it: how long, or how long is left.
    case pauseTime
    /// While paused, and after a pause that went wrong: the Resume control.
    case resume
}

/// The inside of a full or narrow AGENTS section.
struct DockAgentsSectionLayout: Equatable {
    var header: CGRect?
    var rows: [CGRect]
    var rowContents: [DockAgentsRow]
    /// The pause glyph in the header, and where a click on it may land.
    var glyph: CGRect?
    var glyphHitRect: CGRect?
    /// The Resume control, and where a click on it may land.
    var resume: CGRect?
    var resumeHitRect: CGRect?

    /// Two rows beside the halves; three on a side Dock, which has height to spare but no width for counts in
    /// the header. A narrow side section takes the third row only while paused, for the time.
    static func rowCount(style: DockAgentsStyle, edge: DockEdge, pause: AgentPauseState) -> Int {
        guard !edge.isHorizontal else { return 2 }
        return style == .full || pause.isPaused ? 3 : 2
    }

    /// The attention items shown as rows and the "+N" count, for `capacity` rows.
    static func attentionRows(count: Int, capacity: Int) -> [DockAgentsRow] {
        guard count > 0, capacity > 0 else { return [] }
        if count <= capacity {
            return (0..<count).map { .attention($0) }
        }
        return (0..<(capacity - 1)).map { .attention($0) } + [.more(count - capacity + 1)]
    }

    /// Whether the summary's attention list is current enough to draw: hidden while Orca cannot be read.
    static func showsAttention(_ summary: DockAgentsSummary) -> Bool {
        (summary.status == .ready || summary.status == .unreachable) && !summary.attention.isEmpty
    }

    /// Whether there may be agents to pause: Orca answered, or stopped answering while its last count stands.
    static func mayHaveAgents(_ summary: DockAgentsSummary) -> Bool {
        switch summary.status {
        case .ready: true
        case .unreachable: summary.isCountKnown
        case .notRunning, .formatChanged, .notInstalled: false
        }
    }

    /// Whether the header shows the pause glyph: agents run, and there may be some to pause. A pause that is
    /// under way or went wrong has its Resume control instead.
    static func showsGlyph(_ summary: DockAgentsSummary) -> Bool {
        summary.pause == .running && self.mayHaveAgents(summary)
    }

    init(
        section: CGRect,
        region: CGRect,
        style: DockAgentsStyle,
        summary: DockAgentsSummary,
        bounds: CGRect,
        metrics: DockPanelMetrics,
        edge: DockEdge)
    {
        let scale = metrics.scale
        let showsHeader = metrics.tileSize >= DockUsageSectionLayout.headerMinimumTileSize
        let headerHeight = DockUsageSectionLayout.headerHeight(metrics: metrics)

        var rowsArea = section
        if showsHeader {
            let header = CGRect(x: section.minX, y: section.maxY - headerHeight, width: section.width,
                                height: headerHeight)
            self.header = header
            rowsArea.size.height -= headerHeight + 3 * scale
        }
        let rowGap = 2 * scale
        let rowCount = Self.rowCount(style: style, edge: edge, pause: summary.pause)
        let rowHeight = max(0, (rowsArea.height - rowGap * CGFloat(rowCount - 1)) / CGFloat(rowCount))
        self.rows = (0..<rowCount).map { index in
            CGRect(
                x: rowsArea.minX,
                y: rowsArea.maxY - CGFloat(index + 1) * rowHeight - CGFloat(index) * rowGap,
                width: rowsArea.width,
                height: rowHeight)
        }

        var failed = false
        if case .failed = summary.pause { failed = true }
        if summary.pause.isPaused {
            self.rowContents = rowCount == 3 ? [.frozen, .pauseTime, .resume] : [.frozen, .resume]
        } else if failed {
            // Agents may still be frozen: the way out takes the last row, and the active count keeps the first.
            self.rowContents = rowCount == 3 ? [.active, .peak, .resume] : [.active, .resume]
        } else if style == .full, Self.showsAttention(summary) {
            if rowCount == 3 {
                // The active count keeps the first row; the peak stays while there is room for it.
                let attention = Self.attentionRows(count: summary.attention.count, capacity: 2)
                self.rowContents = attention.count == 1 ? [.active, .peak] + attention : [.active] + attention
            } else {
                // The header takes over the counts the rows give up.
                let attention = Self.attentionRows(count: summary.attention.count, capacity: rowCount)
                self.rowContents = attention.count == 1 ? [.active] + attention : attention
            }
        } else {
            self.rowContents = [.active, .peak]
        }

        // Narrow sections have no pause glyph; the Agents menu and the accessibility actions still pause.
        if style == .full, let header = self.header, Self.showsGlyph(summary) {
            let side = (9 * scale).rounded()
            let font = NSFont.systemFont(ofSize: 7.5 * scale, weight: .semibold)
            // Centred on the title's capitals.
            let midY = header.minY - font.descender + font.capHeight / 2
            self.glyph = CGRect(x: section.maxX - side, y: midY - side / 2, width: side, height: side)
            let top = edge.isHorizontal ? bounds.maxY : header.maxY + 1.5 * scale
            let minX = section.maxX - (5.2 * scale).rounded() - 6 * scale
            self.glyphHitRect = CGRect(
                x: minX,
                y: header.minY - 1.5 * scale,
                width: region.maxX - minX,
                height: top - header.minY + 1.5 * scale)
        }

        if self.rowContents.last == .resume, let row = self.rows.last {
            let height = min(row.height, (13 * scale).rounded())
            let resume = CGRect(x: row.minX, y: row.midY - height / 2, width: row.width, height: height)
            self.resume = resume
            let top = row.maxY + rowGap / 2
            self.resumeHitRect = CGRect(
                x: region.minX,
                y: bounds.minY,
                width: region.width,
                height: top - bounds.minY)
        }
    }
}

// MARK: - Drawing

extension DockUsageContentView {
    var agentsLabelFont: NSFont {
        NSFont.systemFont(ofSize: 8.5 * self.metrics.scale, weight: .medium)
    }

    var agentsWordFont: NSFont {
        NSFont.systemFont(ofSize: 8.5 * self.metrics.scale, weight: .semibold)
    }

    var agentsBadgeFont: NSFont {
        Self.roundedDigitFont(ofSize: 8 * self.metrics.scale, weight: .bold)
    }

    /// The colour of an attention item's dot and word.
    static func attentionColor(for state: OrcaAgentState) -> NSColor {
        switch state {
        case .needsApproval, .needsAnswer: .systemOrange
        case .failed: .systemRed
        case .stopped: .tertiaryLabelColor
        case .working, .monitoring, .finished, .unknown: .secondaryLabelColor
        }
    }

    /// The most urgent attention colour, for the narrow section's and the badge's dot.
    static func urgentColor(for summary: DockAgentsSummary) -> NSColor? {
        guard DockAgentsSectionLayout.showsAttention(summary), let first = summary.attention.first else { return nil }
        return self.attentionColor(for: first.state)
    }

    /// The urgent dot as drawn: white while the panel's own colour already says how urgent it is.
    func drawnUrgentColor(for summary: DockAgentsSummary) -> NSColor? {
        guard let color = Self.urgentColor(for: summary) else { return nil }
        return self.neutralAttentionAccents ? .labelColor : color
    }

    func drawAgentsSection(_ layout: DockUsageSectionLayout, summary: DockAgentsSummary, now: Date) {
        guard let style = layout.agentsStyle else { return }
        if style == .badge {
            if let badge = layout.badge {
                self.drawAgentsBadge(in: badge, summary: summary, now: now)
            }
            return
        }
        guard let section = layout.agentsSection, let region = layout.agentsRegion else { return }
        let inner = DockAgentsSectionLayout(
            section: section,
            region: region,
            style: style,
            summary: summary,
            bounds: self.bounds,
            metrics: self.metrics,
            edge: self.edge)
        if let header = inner.header {
            self.drawAgentsHeader(in: header, inner: inner, style: style, summary: summary, now: now)
        }

        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        for (row, content) in zip(inner.rows, inner.rowContents) {
            context.saveGState()
            defer { context.restoreGState() }
            if summary.isDimmed, content != .resume {
                // The same dimming as a provider row whose figures are out of date. Resume is a control, not a
                // reading, so it stays as it is.
                context.setAlpha(0.45)
            }
            switch content {
            case .active:
                let dot = style == .narrow ? self.drawnUrgentColor(for: summary) : nil
                var label = DockAgentsText.string(
                    style == .narrow ? "dock_agents_row_now" : "dock_agents_row_active")
                var labelColor = NSColor.secondaryLabelColor
                if case .failed = summary.pause, inner.header == nil {
                    // No header at this size to say a pause went wrong, so the row marks it.
                    label = "!"
                    labelColor = .systemRed
                }
                self.drawAgentsCountRow(
                    in: row,
                    labels: [label],
                    value: self.agentsCountText(summary.activeCount, summary: summary),
                    color: .labelColor,
                    labelColor: labelColor,
                    dot: dot)
            case .peak:
                self.drawAgentsCountRow(
                    in: row,
                    labels: ((style == .narrow ? [] : ["dock_agents_row_peak_today"])
                        + ["dock_agents_row_peak", "dock_agents_row_peak_short"]).map(DockAgentsText.string),
                    value: summary.status == .formatChanged && summary.peakToday == 0 ? nil : "\(summary.peakToday)",
                    color: .secondaryLabelColor,
                    dot: nil)
            case let .attention(index):
                guard summary.attention.indices.contains(index) else { continue }
                self.drawAttentionRow(summary.attention[index], in: row)
            case let .more(count):
                self.drawMoreRow(count: count, hidden: Array(summary.attention.suffix(count)), in: row)
            case .frozen:
                self.drawFrozenRow(in: row, style: style, showsTime: !inner.rowContents.contains(.pauseTime),
                                   hasHeader: inner.header != nil, summary: summary, now: now)
            case .pauseTime:
                self.drawPauseTimeRow(in: row, summary: summary, now: now)
            case .resume:
                if let resume = inner.resume {
                    self.drawResumeControl(in: resume, summary: summary, now: now,
                                           isHovered: self.hoveredAgentsTarget == .resumeButton)
                }
            }
        }
    }

    /// The active count as drawn: a dash while Orca cannot be read.
    func agentsCountText(_ count: Int, summary: DockAgentsSummary) -> String? {
        guard summary.isCountKnown else { return nil }
        switch summary.status {
        case .notRunning, .formatChanged, .notInstalled: return nil
        case .ready, .unreachable: return count > 99 ? "99+" : "\(count)"
        }
    }

    // MARK: Header

    private func drawAgentsHeader(
        in header: CGRect,
        inner: DockAgentsSectionLayout,
        style: DockAgentsStyle,
        summary: DockAgentsSummary,
        now: Date)
    {
        let scale = self.metrics.scale
        let origin = CGPoint(x: header.minX, y: header.minY)
        let trailing = inner.glyph.map { $0.minX - 4 * scale } ?? header.maxX

        if let glyph = inner.glyph {
            self.drawHeaderGlyph(in: glyph, isHovered: self.hoveredAgentsTarget == .pauseButton)
        }

        if case .paused = summary.pause {
            let reminder = DockAgentsFormatting.isPauseReminderDue(summary.pause, now: now)
            let timeColor: NSColor = reminder ? .systemOrange : .secondaryLabelColor
            let timeInHeader = style == .full && !inner.rowContents.contains(.pauseTime)
            let time = timeInHeader ? DockAgentsFormatting.pauseTime(summary.pause, now: now) : nil
            // In order of preference; the last always draws, clipped if it must be.
            var candidates: [(title: String, time: String?)] = []
            let paused = DockAgentsText.string("dock_agents_header_paused")
            let stillPaused = DockAgentsText.string("dock_agents_header_still_paused")
            for title in reminder ? [stillPaused, paused] : [paused] {
                if let time {
                    candidates += [(title, time.full), (title, time.short)]
                }
            }
            // Without a time beside it, the reminder still shows in words when they fit.
            if reminder {
                candidates.append((stillPaused, nil))
            }
            candidates.append((paused, nil))
            for (index, candidate) in candidates.enumerated() {
                let titleText = self.headerText(candidate.title, color: .systemOrange)
                let timeText = candidate.time.map {
                    self.agentsSmallText($0, color: timeColor, font: self.headerDigitFont)
                }
                let needed = titleText.size().width + (timeText.map { $0.size().width + 4 * scale } ?? 0)
                guard needed <= trailing - header.minX || index == candidates.count - 1 else { continue }
                self.drawClipped(titleText, at: origin, maxX: trailing)
                if let timeText {
                    timeText.draw(at: CGPoint(x: trailing - timeText.size().width, y: header.minY))
                }
                break
            }
            return
        }

        if case .failed = summary.pause {
            // In words, so a pause that may have left agents frozen cannot pass for a normal section.
            let keys = style == .full ? ["dock_agents_header_pause_problem", "dock_agents_header_problem"]
                : ["dock_agents_header_problem"]
            let titles = keys.map { self.headerText(DockAgentsText.string($0), color: .systemRed) }
            if let title = titles.first(where: { $0.size().width <= header.width }) ?? titles.last {
                self.drawClipped(title, at: origin, maxX: header.maxX)
            }
            return
        }

        let title: String
        var titleColor = NSColor.secondaryLabelColor
        var showsCounts = false
        switch summary.pause {
        case .pausing:
            title = DockAgentsText.string("dock_agents_header_pausing")
            titleColor = .systemOrange
        case .resuming:
            title = DockAgentsText.string("dock_agents_header_resuming")
        case .running, .failed, .paused:
            title = DockAgentsText.string("dock_agents_header")
            showsCounts = true
        }
        let titleText = self.headerText(title, color: titleColor)
        self.drawClipped(titleText, at: origin, maxX: trailing)

        // With attention rows below, the header carries the counts the rows gave up.
        guard style == .full, showsCounts else { return }
        let start = header.minX + titleText.size().width + 5 * scale
        let contents = inner.rowContents
        let showsActive = !contents.contains(.active)
        let showsPeak = !contents.contains(.peak) && summary.peakToday > 0
        guard showsActive || showsPeak else { return }
        let active = self.agentsCountText(summary.activeCount, summary: summary) ?? "–"
        var candidates: [NSAttributedString] = []
        if showsActive, showsPeak {
            // A bare second number would read as a ratio; without room for "pk", the peak goes.
            let short = DockAgentsText.string("dock_agents_row_peak_short")
            candidates.append(self.headerCounts(active: active, peak: "\(short)\u{2009}\(summary.peakToday)"))
        }
        if showsActive {
            candidates.append(self.headerCounts(active: active, peak: nil))
        } else {
            let short = DockAgentsText.string("dock_agents_row_peak_short")
            candidates.append(self.headerCounts(active: nil, peak: "\(short) \(summary.peakToday)"))
        }
        guard let fitting = candidates.first(where: { $0.size().width <= trailing - start }) else { return }
        fitting.draw(at: CGPoint(x: trailing - fitting.size().width, y: header.minY))
    }

    private var headerDigitFont: NSFont {
        NSFont.monospacedDigitSystemFont(ofSize: 7.5 * self.metrics.scale, weight: .semibold)
    }

    /// "7 · pk 12" in the header: the active count in the label colour, the peak secondary.
    private func headerCounts(active: String?, peak: String?) -> NSAttributedString {
        let font = self.headerDigitFont
        let text = NSMutableAttributedString()
        if let active {
            text.append(NSAttributedString(string: active, attributes: [
                .font: Self.roundedDigitFont(ofSize: font.pointSize * 1.12, weight: .bold),
                .foregroundColor: NSColor.labelColor,
            ]))
        }
        if let peak {
            if active != nil {
                text.append(NSAttributedString(string: "\u{2009}·\u{2009}", attributes: [
                    .font: font,
                    .foregroundColor: NSColor.tertiaryLabelColor,
                ]))
            }
            text.append(NSAttributedString(string: peak, attributes: [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
        }
        return text
    }

    /// The pause control: the system's pause-in-a-circle, so it reads as a button and not as a numeral.
    private func drawHeaderGlyph(in glyph: CGRect, isHovered: Bool) {
        let scale = self.metrics.scale
        if isHovered {
            let wash = glyph.insetBy(dx: -3 * scale, dy: -2.5 * scale)
            NSColor.labelColor.withAlphaComponent(0.14).setFill()
            NSBezierPath(roundedRect: wash, xRadius: 2.5 * scale, yRadius: 2.5 * scale).fill()
        }
        let color: NSColor = isHovered ? .labelColor : .secondaryLabelColor
        self.agentsSymbol("pause.circle", pointSize: glyph.height, weight: .semibold, color: color)?
            .draw(in: glyph)
    }

    /// A system symbol in one colour.
    func agentsSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight, color: NSColor) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(
            NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
                .applying(NSImage.SymbolConfiguration(paletteColors: [color])))
    }

    func drawPauseBars(in rect: CGRect, color: NSColor) {
        let bar = rect.width * 0.36
        let radius = min(bar / 2, 0.8 * self.metrics.scale)
        color.setFill()
        for x in [rect.minX, rect.maxX - bar] {
            NSBezierPath(roundedRect: CGRect(x: x, y: rect.minY, width: bar, height: rect.height),
                         xRadius: radius, yRadius: radius).fill()
        }
    }

    // MARK: Rows

    /// A label on the left and a number on the right, centred like a provider row's number.
    private func drawAgentsCountRow(
        in row: CGRect,
        labels: [String],
        value: String?,
        color: NSColor,
        labelColor: NSColor = .secondaryLabelColor,
        dot: NSColor?)
    {
        let scale = self.metrics.scale
        let textArea = self.agentsTextArea(for: row)
        let number = self.valueText(
            value,
            unit: "",
            color: color,
            preferredSize: min(15 * scale, textArea.height + 2 * scale),
            fitting: textArea.width)
        let numberSize = number.text.size()
        let baseline = textArea.midY - number.font.capHeight / 2
        let numberX = textArea.maxX - numberSize.width
        number.text.draw(at: CGPoint(x: numberX, y: baseline + number.font.descender))

        var labelMaxX = numberX - 3 * scale
        if let dot {
            let side = (5 * scale).rounded()
            let dotRect = CGRect(x: labelMaxX - side, y: baseline + number.font.capHeight / 2 - side / 2,
                                 width: side, height: side)
            dot.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
            labelMaxX = dotRect.minX - 3 * scale
        }
        let labelFont = self.agentsLabelFont
        for label in labels {
            let text = self.agentsSmallText(label, color: labelColor, font: labelFont)
            guard text.size().width <= labelMaxX - textArea.minX else { continue }
            text.draw(at: CGPoint(x: textArea.minX, y: baseline + labelFont.descender
                    + (number.font.capHeight - labelFont.capHeight) / 2))
            break
        }
    }

    /// The part of a row text is centred in: above where a provider row draws its bar, so the section's numbers
    /// line up with the providers' numbers beside it.
    private func agentsTextArea(for row: CGRect) -> CGRect {
        let scale = self.metrics.scale
        let bar = max(2, (3 * scale).rounded()) + 1 * scale
        guard row.height > 14 * scale else { return row }
        return CGRect(x: row.minX, y: row.minY + bar, width: row.width, height: row.height - bar)
    }

    /// A coloured dot, the agent kind, and the state word on the right. The kind gives way first.
    private func drawAttentionRow(_ agent: OrcaAgent, in row: CGRect) {
        let scale = self.metrics.scale
        let textArea = self.agentsTextArea(for: row)
        let color = self.neutralAttentionAccents ? NSColor.labelColor : Self.attentionColor(for: agent.state)
        let font = self.agentsLabelFont
        let midY = textArea.midY
        let baselineY = midY - font.capHeight / 2 + font.descender

        let side = (5 * scale).rounded()
        let dotRect = CGRect(x: textArea.minX, y: midY - side / 2, width: side, height: side)
        color.setFill()
        NSBezierPath(ovalIn: dotRect).fill()

        // On the tinted panel the word is white, so it is bolder to keep carrying the meaning.
        let wordFont = self.neutralAttentionAccents
            ? NSFont.systemFont(ofSize: self.agentsWordFont.pointSize, weight: .bold)
            : self.agentsWordFont
        let word = self.agentsSmallText(DockAgentsFormatting.stateWord(agent.state), color: color, font: wordFont)
        let wordX = textArea.maxX - word.size().width
        let kindX = dotRect.maxX + 3 * scale
        word.draw(at: CGPoint(x: max(kindX, wordX), y: baselineY))

        let kind = self.agentsSmallText(DockAgentsFormatting.kindName(agent.kind), color: .labelColor, font: font)
        if kind.size().width <= wordX - 3 * scale - kindX {
            kind.draw(at: CGPoint(x: kindX, y: baselineY))
        }
    }

    /// "+N more need you", shortened to "+N more" and "+N" when the row is narrow.
    private func drawMoreRow(count: Int, hidden: [OrcaAgent], in row: CGRect) {
        let scale = self.metrics.scale
        let textArea = self.agentsTextArea(for: row)
        let font = self.agentsLabelFont
        let needsYou = hidden.contains(where: \.state.needsUser)
        let countColor: NSColor = needsYou ? (self.neutralAttentionAccents ? .labelColor : .systemOrange)
            : .secondaryLabelColor
        let more = DockAgentsText.string("dock_agents_row_more")
        let verb = DockAgentsText.string(needsYou ? "dock_agents_row_need_you" : "dock_agents_row_need_attention")
        let candidates = [" \(more) \(verb)", " \(more)", ""].map { rest -> NSAttributedString in
            let text = NSMutableAttributedString(string: "+\(count)", attributes: [
                .font: self.agentsWordFont,
                .foregroundColor: countColor,
            ])
            text.append(NSAttributedString(string: rest, attributes: [
                .font: font,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
            return text
        }
        let text = candidates.first { $0.size().width <= textArea.width - 1 * scale }
            ?? candidates[candidates.count - 1]
        text.draw(at: CGPoint(x: textArea.minX, y: textArea.midY - font.capHeight / 2 + font.descender))
    }

    /// While paused: how many agents are frozen, with the time on the left when the header has no room for it.
    private func drawFrozenRow(
        in row: CGRect,
        style: DockAgentsStyle,
        showsTime: Bool,
        hasHeader: Bool,
        summary: DockAgentsSummary,
        now: Date)
    {
        guard case let .paused(_, _, agentCount) = summary.pause else { return }
        let labels: [String]
        let time = DockAgentsFormatting.pauseTime(summary.pause, now: now)?.short
        let frozen = DockAgentsText.string("dock_agents_row_frozen")
        if !hasHeader {
            // No PAUSED header at this size: the row says it, and says "still paused" once the reminder is due.
            let paused = DockAgentsText.string("dock_agents_row_paused")
            let words = DockAgentsFormatting.isPauseReminderDue(summary.pause, now: now)
                ? [DockAgentsText.string("dock_agents_row_still_paused"), paused] : [paused]
            labels = (words + [time ?? ""]).filter { !$0.isEmpty }
        } else if style == .full || !showsTime {
            labels = [DockAgentsText.string("dock_agents_row_agents_frozen"), frozen]
        } else {
            labels = [time ?? "", frozen].filter { !$0.isEmpty }
        }
        self.drawAgentsCountRow(
            in: row,
            labels: labels,
            value: agentCount > 99 ? "99+" : "\(agentCount)",
            color: .labelColor,
            labelColor: hasHeader ? .secondaryLabelColor : .systemOrange,
            dot: nil)
    }

    /// "for 12m" or "left 31m": the pause's time on its own row, orange once the reminder is due.
    private func drawPauseTimeRow(in row: CGRect, summary: DockAgentsSummary, now: Date) {
        guard case let .paused(_, resumesAt, _) = summary.pause,
              let time = DockAgentsFormatting.pauseTime(summary.pause, now: now) else { return }
        let scale = self.metrics.scale
        let textArea = self.agentsTextArea(for: row)
        let reminder = DockAgentsFormatting.isPauseReminderDue(summary.pause, now: now)
        let font = self.agentsLabelFont
        let value = self.agentsSmallText(time.short, color: reminder ? .systemOrange : .labelColor,
                                         font: self.agentsWordFont)
        let baselineY = textArea.midY - font.capHeight / 2 + font.descender
        let valueX = textArea.maxX - value.size().width
        value.draw(at: CGPoint(x: valueX, y: baselineY))
        let labels = (resumesAt == nil ? ["dock_agents_row_paused_for", "dock_agents_row_for"]
            : ["dock_agents_row_resumes_in", "dock_agents_row_left"]).map(DockAgentsText.string)
        for label in labels {
            let text = self.agentsSmallText(label, color: .secondaryLabelColor, font: font)
            guard text.size().width <= valueX - 3 * scale - textArea.minX else { continue }
            text.draw(at: CGPoint(x: textArea.minX, y: baselineY))
            break
        }
    }

    /// A capsule button: a play triangle and "Resume". After the reminder time it turns orange, and after a pause
    /// that went wrong red, without animating.
    private func drawResumeControl(in rect: CGRect, summary: DockAgentsSummary, now: Date, isHovered: Bool) {
        let scale = self.metrics.scale
        let reminder = DockAgentsFormatting.isPauseReminderDue(summary.pause, now: now)
        let radius = rect.height / 2
        var failed = false
        if case .failed = summary.pause { failed = true }
        let fill: NSColor = if failed {
            NSColor.systemRed.withAlphaComponent(isHovered ? 0.38 : 0.25)
        } else if reminder {
            NSColor.systemOrange.withAlphaComponent(isHovered ? 0.42 : 0.3)
        } else {
            NSColor.labelColor.withAlphaComponent(isHovered ? 0.2 : 0.11)
        }
        fill.setFill()
        NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()

        let font = NSFont.systemFont(ofSize: 8.5 * scale, weight: .semibold)
        let triangleHeight = (font.capHeight * 0.95).rounded()
        let triangleWidth = triangleHeight * 0.85
        let gap = 3 * scale
        let label = NSAttributedString(string: DockAgentsText.string("dock_agents_resume_button"), attributes: [
            .font: font,
            .foregroundColor: NSColor.labelColor,
        ])
        let showsLabel = label.size().width + triangleWidth + gap <= rect.width - 6 * scale
        let total = showsLabel ? triangleWidth + gap + label.size().width : triangleWidth
        let startX = rect.midX - total / 2
        let baseline = rect.midY - font.capHeight / 2

        let triangle = NSBezierPath()
        triangle.move(to: CGPoint(x: startX, y: baseline))
        triangle.line(to: CGPoint(x: startX, y: baseline + triangleHeight))
        triangle.line(to: CGPoint(x: startX + triangleWidth, y: baseline + triangleHeight / 2))
        triangle.close()
        (reminder ? NSColor.systemOrange : NSColor.labelColor).setFill()
        triangle.fill()

        if showsLabel {
            label.draw(at: CGPoint(x: startX + triangleWidth + gap, y: baseline + font.descender))
        }
    }

    // MARK: Badge

    /// What the corner badge shows, and how wide it is.
    ///
    /// In the one-icon grid there is no room for a dot beside the count, so the dot sits on the pill's corner, like
    /// a notification badge; `dot` is then drawn there rather than counted in the width.
    func agentsBadgeContent(for summary: DockAgentsSummary) -> (text: NSAttributedString?, dot: NSColor?,
                                                                 symbol: DockAgentsBadgeSymbol?, width: CGFloat)
    {
        let scale = self.metrics.scale
        let height = DockUsageSectionLayout.headerHeight(metrics: self.metrics)
        let padding = 3 * scale
        switch summary.pause {
        case .paused:
            return (nil, nil, .pause, (height * 1.5).rounded())
        case .failed:
            return (nil, nil, .alert, height)
        case .pausing, .resuming:
            let text = self.agentsSmallText("…", color: .secondaryLabelColor, font: self.agentsBadgeFont)
            return (text, nil, nil, max(height, text.size().width + padding * 2))
        case .running:
            let value = self.agentsCountText(summary.activeCount, summary: summary) ?? "–"
            let color: NSColor = value == "–" ? .tertiaryLabelColor : .labelColor
            let text = self.agentsSmallText(value, color: color, font: self.agentsBadgeFont)
            let dot = self.drawnUrgentColor(for: summary)
            let dotWidth = dot == nil || self.isCompact ? 0 : (4 * scale).rounded() + 2 * scale
            return (text, dot, nil, max(height, (text.size().width + dotWidth + padding * 2).rounded(.up)))
        }
    }

    private func drawAgentsBadge(in rect: CGRect, summary: DockAgentsSummary, now: Date) {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let scale = self.metrics.scale
        let content = self.agentsBadgeContent(for: summary)
        let pill = CGRect(x: rect.maxX - content.width, y: rect.minY, width: content.width, height: rect.height)
        context.saveGState()
        defer { context.restoreGState() }
        if summary.isDimmed {
            context.setAlpha(0.45)
        }

        let reminder = DockAgentsFormatting.isPauseReminderDue(summary.pause, now: now)
        let hovered = self.hoveredAgentsTarget != nil
        let fill: NSColor
        if summary.pause.isPaused {
            // Once the reminder is due the pill turns solid, a change that reads without colour or motion.
            fill = reminder ? NSColor.systemOrange : NSColor.systemOrange.withAlphaComponent(0.2)
        } else {
            fill = NSColor.labelColor.withAlphaComponent(hovered ? 0.18 : 0.1)
        }
        fill.setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()

        switch content.symbol {
        case .pause:
            let height = (pill.height * 0.5).rounded()
            let width = (height * 0.9).rounded()
            self.drawPauseBars(
                in: CGRect(x: pill.midX - width / 2, y: pill.midY - height / 2, width: width, height: height),
                color: reminder ? .white : .systemOrange)
            return
        case .alert:
            let font = NSFont.systemFont(ofSize: 8 * scale, weight: .heavy)
            let mark = NSAttributedString(string: "!", attributes: [
                .font: font,
                .foregroundColor: NSColor.systemRed,
            ])
            mark.draw(at: CGPoint(x: pill.midX - mark.size().width / 2,
                                  y: pill.midY - font.capHeight / 2 + font.descender))
            return
        case nil:
            break
        }

        guard let text = content.text else { return }
        let font = self.agentsBadgeFont
        let dotSide = (4 * scale).rounded()
        let dotBeside = content.dot != nil && !self.isCompact
        let total = text.size().width + (dotBeside ? dotSide + 2 * scale : 0)
        let startX = pill.midX - total / 2
        text.draw(at: CGPoint(x: startX, y: pill.midY - font.capHeight / 2 + font.descender))
        if let dot = content.dot, !dotBeside {
            // On the pill's top-right corner, like a notification badge.
            let side = (4.5 * scale).rounded()
            let rect = CGRect(x: pill.maxX - side * 0.75, y: pill.maxY - side * 0.75, width: side, height: side)
            if self.neutralAttentionAccents {
                // A white dot on the tinted glow along the panel's edge: a dark ring keeps it apart.
                NSColor(calibratedWhite: 0, alpha: 0.45).setFill()
                NSBezierPath(ovalIn: rect.insetBy(dx: -1 * scale, dy: -1 * scale)).fill()
            }
            dot.setFill()
            NSBezierPath(ovalIn: rect).fill()
        } else if let dot = content.dot {
            dot.setFill()
            NSBezierPath(ovalIn: CGRect(
                x: startX + text.size().width + 2 * scale,
                y: pill.midY - dotSide / 2,
                width: dotSide,
                height: dotSide)).fill()
        }
    }

    // MARK: Text

    func agentsSmallText(_ string: String, color: NSColor, font: NSFont) -> NSAttributedString {
        NSAttributedString(string: string, attributes: [.font: font, .foregroundColor: color])
    }

    /// Draws `text` at `point`, clipped at `maxX` so it never runs into what sits to its right.
    private func drawClipped(_ text: NSAttributedString, at point: CGPoint, maxX: CGFloat) {
        guard maxX > point.x else { return }
        NSGraphicsContext.saveGraphicsState()
        CGRect(x: point.x, y: point.y - 2, width: maxX - point.x, height: text.size().height + 4).clip()
        text.draw(at: point)
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// A symbol the corner badge shows instead of the count.
enum DockAgentsBadgeSymbol: Equatable {
    case pause
    case alert
}
