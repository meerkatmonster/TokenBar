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
        hairline: CGFloat = 0.5,
        notice: CGRect? = nil)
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
                // Two icons: the top-right corner, in the header row of the weekly half (session on a side Dock),
                // or just left of the Accessibility notice while that holds the corner.
                let corner = CGRect(x: content.maxX - width, y: top - headerHeight, width: width, height: headerHeight)
                let maxX = notice.map { $0.intersects(corner) ? $0.minX - 2 * scale : corner.maxX } ?? corner.maxX
                badge = corner.offsetBy(dx: maxX - corner.maxX, dy: 0)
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

/// What the PAUSED header holds: its title, whether the pause symbol leads it, and the time beside it.
struct DockAgentsPausedHeader: Equatable {
    var title: String
    var showsSymbol: Bool
    var time: String?
}

/// What one of the section's rows shows.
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
        edge: DockEdge,
        notice: CGRect? = nil)
    {
        let scale = metrics.scale
        let showsHeader = metrics.tileSize >= DockUsageSectionLayout.headerMinimumTileSize
        let headerHeight = DockUsageSectionLayout.headerHeight(metrics: metrics)

        var rowsArea = section
        if showsHeader {
            let header = DockUsageContentView.clearing(
                notice,
                from: CGRect(
                    x: section.minX, y: section.maxY - headerHeight, width: section.width, height: headerHeight),
                scale: scale)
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
            self.glyph = CGRect(x: header.maxX - side, y: midY - side / 2, width: side, height: side)
            let top = edge.isHorizontal ? bounds.maxY : header.maxY + 1.5 * scale
            let minX = header.maxX - (5.2 * scale).rounded() - 6 * scale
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
        guard let inner = self.agentsSectionLayout(in: layout) else { return }
        if let header = inner.header {
            self.drawAgentsHeader(in: header, inner: inner, style: style, summary: summary, now: now)
        }

        guard let context = NSGraphicsContext.current?.cgContext else { return }
        context.saveGState()
        defer { context.restoreGState() }
        let level = self.sharedCountRowLevel(inner: inner, style: style, summary: summary)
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
                // Not a missing figure: a full section has the room to say why there is none.
                if style == .full, summary.status == .notRunning, self.drawOrcaClosedRow(in: row) { continue }
                let dot = style == .narrow ? self.drawnUrgentColor(for: summary) : nil
                var label = self.activeRowLabel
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
                    dot: dot,
                    minimumLevel: level)
            case .peak:
                self.drawAgentsCountRow(
                    in: row,
                    labels: self.peakRowLabels(style: style),
                    value: self.peakRowValue(summary),
                    color: .secondaryLabelColor,
                    dot: nil,
                    minimumLevel: level)
            case let .attention(index):
                guard summary.attention.indices.contains(index) else { continue }
                self.drawAttentionRow(summary.attention[index], in: row)
            case let .more(count):
                self.drawMoreRow(count: count, hidden: Array(summary.attention.suffix(count)), in: row)
            case .frozen:
                // The row takes the time when neither the header nor a row of its own holds it.
                let showsTime = !inner.rowContents.contains(.pauseTime) && inner.header.map {
                    self.pausedHeader(summary, style: style, hasTimeRow: false, width: $0.width, now: now).time == nil
                } ?? true
                self.drawFrozenRow(
                    in: row, showsTime: showsTime, hasHeader: inner.header != nil, summary: summary, now: now)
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

    private var activeRowLabel: String {
        DockAgentsText.string("dock_agents_row_active")
    }

    private func peakRowLabels(style: DockAgentsStyle) -> [String] {
        ((style == .narrow ? [] : ["dock_agents_row_peak_today"]) + ["dock_agents_row_peak"])
            .map(DockAgentsText.string)
    }

    private func peakRowValue(_ summary: DockAgentsSummary) -> String? {
        summary.status == .formatChanged && summary.peakToday == 0 ? nil : "\(summary.peakToday)"
    }

    /// The active and peak rows take one size, the smaller of what each needs for its label.
    private func sharedCountRowLevel(
        inner: DockAgentsSectionLayout,
        style: DockAgentsStyle,
        summary: DockAgentsSummary) -> Int
    {
        zip(inner.rows, inner.rowContents).compactMap { row, content in
            switch content {
            case .active:
                self.countRowFit(
                    labels: [self.activeRowLabel],
                    value: self.agentsCountText(summary.activeCount, summary: summary),
                    hasDot: style == .narrow && self.drawnUrgentColor(for: summary) != nil,
                    in: row)?.level
            case .peak:
                self.countRowFit(
                    labels: self.peakRowLabels(style: style),
                    value: self.peakRowValue(summary),
                    hasDot: false,
                    in: row)?.level
            default:
                nil
            }
        }.max() ?? 0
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
        let trailing = inner.glyph.map { $0.minX - 3 * scale } ?? header.maxX

        if let glyph = inner.glyph {
            self.drawHeaderGlyph(in: glyph, isHovered: self.hoveredAgentsTarget == .pauseButton)
        }

        if case .paused = summary.pause {
            self.drawPausedHeader(in: header, inner: inner, style: style, summary: summary, now: now)
            return
        }

        if case .failed = summary.pause {
            // In words, so a pause that may have left agents frozen cannot pass for a normal section.
            let keys = style == .full ? ["dock_agents_header_pause_problem", "dock_agents_header_problem"]
                : ["dock_agents_header_problem"]
            var titles = keys.map { self.headerText(DockAgentsText.string($0), color: .systemRed) }
            // A size smaller before it would be cut off, on a small narrow section.
            titles.append(self.usageHeaderText(
                DockAgentsText.string("dock_agents_header_problem"), style: .small, color: .systemRed))
            if let title = titles.first(where: { $0.size().width <= header.width }) ?? titles.last {
                self.drawClipped(title, at: origin, maxX: header.maxX)
            }
            return
        }

        let title: String
        var showsCounts = false
        switch summary.pause {
        case .pausing:
            title = DockAgentsText.string("dock_agents_header_pausing")
        case .resuming:
            title = DockAgentsText.string("dock_agents_header_resuming")
        case .running, .failed, .paused:
            title = DockAgentsText.string("dock_agents_header")
            showsCounts = true
        }
        let titleText = self.headerText(title)
        self.drawClipped(titleText, at: origin, maxX: trailing)

        // With attention rows in its place, the header carries the active count the rows gave up. The peak stays in
        // the hover preview and the Agents menu.
        guard style == .full, showsCounts, !inner.rowContents.contains(.active) else { return }
        let room = trailing - header.minX - titleText.size().width - 2.5 * scale
        // A size smaller before it is dropped, for a small Dock or a long word.
        guard let count = [1, 0.9, 0.82].lazy.map({ self.headerActiveText(summary, fontScale: $0) })
            .first(where: { $0.size().width <= room })
        else { return }
        NSGraphicsContext.saveGraphicsState()
        defer { NSGraphicsContext.restoreGraphicsState() }
        if summary.isDimmed {
            NSGraphicsContext.current?.cgContext.setAlpha(0.45)
        }
        count.draw(at: CGPoint(x: trailing - count.size().width, y: header.minY))
    }

    /// What the PAUSED header holds at one width. A deliberate pause is not a warning: it is drawn in the secondary
    /// colour, and turns orange only once the reminder is due.
    func pausedHeader(
        _ summary: DockAgentsSummary,
        style: DockAgentsStyle,
        hasTimeRow: Bool,
        width: CGFloat,
        now: Date) -> DockAgentsPausedHeader
    {
        let reminder = DockAgentsFormatting.isPauseReminderDue(summary.pause, now: now)
        let paused = DockAgentsText.string("dock_agents_header_paused")
        let stillPaused = DockAgentsText.string("dock_agents_header_still_paused")
        let titles = reminder ? [stillPaused, paused] : [paused]
        // Only a full section has room for the time beside the title; a narrow one leaves it to the first row, which
        // carries the pause symbol too. A time left is never cut to a bare duration, which would read as elapsed.
        let full = style == .full
        let time = full && !hasTimeRow ? DockAgentsFormatting.pauseTime(summary.pause, now: now)?.full : nil
        // In order of preference; the last always draws, clipped if it must be.
        var candidates: [DockAgentsPausedHeader] = []
        if let time {
            for title in titles {
                candidates.append(DockAgentsPausedHeader(title: title, showsSymbol: true, time: time))
                candidates.append(DockAgentsPausedHeader(title: title, showsSymbol: false, time: time))
            }
        }
        for title in titles {
            if full {
                candidates.append(DockAgentsPausedHeader(title: title, showsSymbol: true, time: nil))
            }
            candidates.append(DockAgentsPausedHeader(title: title, showsSymbol: false, time: nil))
        }
        return candidates.first { self.width(of: $0, reminder: reminder) <= width }
            ?? DockAgentsPausedHeader(title: paused, showsSymbol: false, time: nil)
    }

    private func width(of header: DockAgentsPausedHeader, reminder: Bool) -> CGFloat {
        let scale = self.metrics.scale
        var width = self.headerText(header.title).size().width
        if header.showsSymbol, let symbol = self.headerPauseSymbol {
            width += symbol.size.width + 3 * scale
        }
        if let time = header.time {
            width += self.agentsSmallText(time, color: .labelColor, font: self.headerDigitFont).size().width
                + 4 * scale
        }
        return width
    }

    private var headerPauseSymbol: NSImage? {
        self.agentsSymbol("pause.fill", pointSize: 6.5 * self.metrics.scale, weight: .bold)
    }

    private func drawPausedHeader(
        in header: CGRect,
        inner: DockAgentsSectionLayout,
        style: DockAgentsStyle,
        summary: DockAgentsSummary,
        now: Date)
    {
        let scale = self.metrics.scale
        let content = self.pausedHeader(
            summary,
            style: style,
            hasTimeRow: inner.rowContents.contains(.pauseTime),
            width: header.width,
            now: now)
        let reminder = DockAgentsFormatting.isPauseReminderDue(summary.pause, now: now)
        let color: NSColor = reminder ? .systemOrange : .secondaryLabelColor
        var x = header.minX
        if content.showsSymbol, let symbol = self.headerPauseSymbol {
            // Centred on the title's capitals.
            let midY = header.minY - self.headerFont.descender + self.headerFont.capHeight / 2
            self.drawAgentsSymbol(
                symbol, in: CGRect(origin: CGPoint(x: x, y: midY - symbol.size.height / 2), size: symbol.size),
                color: color)
            x += symbol.size.width + 3 * scale
        }
        var maxX = header.maxX
        if let time = content.time {
            let text = self.agentsSmallText(time, color: color, font: self.headerDigitFont)
            text.draw(at: CGPoint(x: header.maxX - text.size().width, y: header.minY))
            maxX -= text.size().width + 4 * scale
        }
        self.drawClipped(self.headerText(content.title, color: color), at: CGPoint(x: x, y: header.minY), maxX: maxX)
    }

    private var headerDigitFont: NSFont {
        Self.roundedDigitFont(ofSize: 7.5 * self.metrics.scale, weight: .semibold)
    }

    /// "7 active" for the header: the count bold in the label colour, the word secondary.
    func headerActiveText(_ summary: DockAgentsSummary, fontScale: CGFloat = 1) -> NSAttributedString {
        let count = self.agentsCountText(summary.activeCount, summary: summary) ?? "–"
        let size = 7.5 * self.metrics.scale * fontScale
        let phrase = DockAgentsText.format("dock_agents_header_active_count", count)
        let text = NSMutableAttributedString(string: phrase, attributes: [
            .font: NSFont.systemFont(ofSize: size, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        let range = (phrase as NSString).range(of: count)
        if range.location != NSNotFound {
            text.addAttributes([
                .font: Self.roundedDigitFont(ofSize: size * 1.1, weight: .bold),
                .foregroundColor: NSColor.labelColor,
            ], range: range)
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
        guard let symbol = self.agentsSymbol("pause.circle", pointSize: glyph.height, weight: .semibold)
        else { return }
        self.drawAgentsSymbol(symbol, in: glyph, color: isHovered ? .labelColor : .secondaryLabelColor)
    }

    func agentsSymbol(_ name: String, pointSize: CGFloat, weight: NSFont.Weight) -> NSImage? {
        NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight))
    }

    /// Draws a template symbol in `color`, as large as fits `rect` in its own proportions, centred.
    func drawAgentsSymbol(_ symbol: NSImage, in rect: CGRect, color: NSColor) {
        guard symbol.size.width > 0, symbol.size.height > 0,
              let context = NSGraphicsContext.current?.cgContext
        else { return }
        let fit = min(rect.width / symbol.size.width, rect.height / symbol.size.height)
        let size = CGSize(width: symbol.size.width * fit, height: symbol.size.height * fit)
        let target = CGRect(
            x: rect.midX - size.width / 2, y: rect.midY - size.height / 2, width: size.width, height: size.height)
        // Tint the template inside its own layer so the fill only lands on the symbol's pixels.
        context.saveGState()
        context.beginTransparencyLayer(in: target, auxiliaryInfo: nil)
        symbol.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
        color.setFill()
        target.fill(using: .sourceAtop)
        context.endTransparencyLayer()
        context.restoreGState()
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
        dot: NSColor?,
        minimumLevel: Int = 0)
    {
        let scale = self.metrics.scale
        let textArea = self.agentsTextArea(for: row)
        let fit = self.countRowFit(labels: labels, value: value, hasDot: dot != nil, in: row, from: minimumLevel)
        let number = self.countNumber(value, color: color, level: fit?.level ?? minimumLevel, textArea: textArea)
        let numberSize = number.text.size()
        let baseline = textArea.midY - number.font.capHeight / 2
        let numberX = textArea.maxX - numberSize.width
        number.text.draw(at: CGPoint(x: numberX, y: baseline + number.font.descender))

        if let dot {
            let side = (4.5 * scale).rounded()
            let dotRect = CGRect(
                x: numberX - 3 * scale - side, y: baseline + number.font.capHeight / 2 - side / 2,
                width: side, height: side)
            dot.setFill()
            NSBezierPath(ovalIn: dotRect).fill()
        }
        guard let fit else { return }
        let font = self.countLabelFont(level: fit.level)
        self.agentsSmallText(fit.label, color: labelColor, font: font).draw(at: CGPoint(
            x: textArea.minX,
            y: baseline + font.descender + (number.font.capHeight - font.capHeight) / 2))
    }

    /// The sizes a count row steps down through before its label is dropped: the figure's share of its usual size,
    /// and the label's size. A long word in a narrow section needs them.
    private static let countRowLevels: [(figure: CGFloat, label: CGFloat)] = [
        (1, 8.5), (1, 7.5), (0.8, 7.5), (0.8, 6.5),
    ]

    private func countLabelFont(level: Int) -> NSFont {
        NSFont.systemFont(ofSize: Self.countRowLevels[level].label * self.metrics.scale, weight: .medium)
    }

    private func countNumber(_ value: String?, color: NSColor, level: Int, textArea: CGRect)
        -> (text: NSAttributedString, font: NSFont)
    {
        let preferred = min(15 * self.metrics.scale, textArea.height + 2 * self.metrics.scale)
        return self.valueText(
            value,
            unit: "",
            color: color,
            preferredSize: preferred * Self.countRowLevels[level].figure,
            fitting: textArea.width)
    }

    /// The first size from `level` on at which one of `labels` fits beside the figure; nil when none does.
    func countRowFit(labels: [String], value: String?, hasDot: Bool, in row: CGRect, from level: Int = 0)
        -> (level: Int, label: String)?
    {
        let scale = self.metrics.scale
        let textArea = self.agentsTextArea(for: row)
        for level in level..<Self.countRowLevels.count {
            let number = self.countNumber(value, color: .labelColor, level: level, textArea: textArea)
            let dot = hasDot ? (4.5 * scale).rounded() + 1.5 * scale : 0
            let room = textArea.width - number.text.size().width - 3 * scale - dot
            let font = self.countLabelFont(level: level)
            if let label = labels.first(where: {
                self.agentsSmallText($0, color: .labelColor, font: font).size().width <= room
            }) {
                return (level, label)
            }
        }
        return nil
    }

    /// "Orca closed" in place of "active –". False, drawing nothing, where the words do not fit.
    private func drawOrcaClosedRow(in row: CGRect) -> Bool {
        let textArea = self.agentsTextArea(for: row)
        let font = self.agentsLabelFont
        let text = self.agentsSmallText(
            DockAgentsText.string("dock_agents_row_orca_closed"), color: .secondaryLabelColor, font: font)
        guard text.size().width <= textArea.width else { return false }
        text.draw(at: CGPoint(x: textArea.minX, y: textArea.midY - font.capHeight / 2 + font.descender))
        return true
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
        let kindX = dotRect.maxX + 3 * scale
        var word = self.agentsSmallText(DockAgentsFormatting.stateWord(agent.state), color: color, font: wordFont)
        // A long word in a narrow side column shrinks to stay inside the section.
        let room = textArea.maxX - kindX
        if word.size().width > room {
            let size = wordFont.pointSize * room / word.size().width
            word = self.agentsSmallText(word.string, color: color, font: NSFont.systemFont(
                ofSize: (size * 2).rounded(.down) / 2, weight: self.neutralAttentionAccents ? .bold : .semibold))
        }
        let wordX = textArea.maxX - word.size().width
        word.draw(at: CGPoint(x: wordX, y: baselineY))

        let kind = self.agentsSmallText(DockAgentsFormatting.kindName(agent.kind), color: .labelColor, font: font)
        if kind.size().width <= wordX - 3 * scale - kindX {
            kind.draw(at: CGPoint(x: kindX, y: baselineY))
        }
    }

    private func drawMoreRow(count: Int, hidden: [OrcaAgent], in row: CGRect) {
        let textArea = self.agentsTextArea(for: row)
        let font = self.agentsLabelFont
        self.moreRowText(count: count, hidden: hidden, fitting: textArea.width)
            .draw(at: CGPoint(x: textArea.minX, y: textArea.midY - font.capHeight / 2 + font.descender))
    }

    /// "+N more need you", shortened to "+N more" and "+N" when the row is narrow. The words say "need you" only
    /// when every hidden item does, as the hover text and VoiceOver do; the orange "+N" marks that any of them does.
    func moreRowText(count: Int, hidden: [OrcaAgent], fitting width: CGFloat) -> NSAttributedString {
        let scale = self.metrics.scale
        let countColor: NSColor = hidden.contains(where: \.state.needsUser)
            ? (self.neutralAttentionAccents ? .labelColor : .systemOrange)
            : .secondaryLabelColor
        let more = DockAgentsText.string("dock_agents_row_more")
        let verb = DockAgentsText.string(
            hidden.allSatisfy(\.state.needsUser) ? "dock_agents_row_need_you" : "dock_agents_row_need_attention")
        let candidates = [" \(more) \(verb)", " \(more)", ""].map { rest -> NSAttributedString in
            let text = NSMutableAttributedString(string: "+\(count)", attributes: [
                .font: self.agentsWordFont,
                .foregroundColor: countColor,
            ])
            text.append(NSAttributedString(string: rest, attributes: [
                .font: self.agentsLabelFont,
                .foregroundColor: NSColor.secondaryLabelColor,
            ]))
            return text
        }
        return candidates.first { $0.size().width <= width - 1 * scale } ?? candidates[candidates.count - 1]
    }

    /// While paused: how many agents are paused, with the time on the left when nothing else holds it.
    private func drawFrozenRow(
        in row: CGRect,
        showsTime: Bool,
        hasHeader: Bool,
        summary: DockAgentsSummary,
        now: Date)
    {
        guard case let .paused(_, resumesAt, agentCount) = summary.pause else { return }
        let count = agentCount > 99 ? "99+" : "\(agentCount)"
        let time = DockAgentsFormatting.pauseTime(summary.pause, now: now)
        let reminder = DockAgentsFormatting.isPauseReminderDue(summary.pause, now: now)
        let labels: [String]
        if !hasHeader {
            // No PAUSED header at this size: the row says it, and says "still paused" once the reminder is due.
            let paused = DockAgentsText.string("dock_agents_row_paused")
            let words = reminder ? [DockAgentsText.string("dock_agents_row_still_paused"), paused] : [paused]
            labels = (words + [time?.short ?? ""]).filter { !$0.isEmpty }
        } else if showsTime, let time {
            self.drawPausedTime(in: row, time: time.full, isElapsed: resumesAt == nil, count: count,
                                color: reminder ? .systemOrange : .secondaryLabelColor)
            return
        } else {
            labels = [DockAgentsText.string("dock_agents_row_agents_frozen")]
        }
        self.drawAgentsCountRow(
            in: row,
            labels: labels,
            value: count,
            color: .labelColor,
            labelColor: reminder && !hasHeader ? .systemOrange : .secondaryLabelColor,
            dot: nil)
    }

    /// A narrow section's time and count. Time since an untimed pause began is led by the pause symbol; time left on
    /// a timed one says "left". Where both do not fit, the time says more than the count.
    private func drawPausedTime(in row: CGRect, time: String, isElapsed: Bool, count: String, color: NSColor) {
        let scale = self.metrics.scale
        let textArea = self.agentsTextArea(for: row)
        let number = self.valueText(
            count,
            unit: "",
            color: .labelColor,
            preferredSize: min(15 * scale, textArea.height + 2 * scale),
            fitting: textArea.width)
        let baseline = textArea.midY - number.font.capHeight / 2
        let symbol = isElapsed ? self.agentsSymbol("pause.fill", pointSize: 7 * scale, weight: .semibold) : nil
        let symbolWidth = symbol.map { $0.size.width + 2 * scale } ?? 0
        let room = textArea.width - number.text.size().width - 3 * scale
        // Times are figures, so they take the figures' rounded face, as the countdowns do.
        let fonts = [8.5, 7.5].map { Self.roundedDigitFont(ofSize: $0 * scale, weight: .medium) }
        let beside = fonts.first {
            symbolWidth + self.agentsSmallText(time, color: color, font: $0).size().width <= room
        }
        let font = beside ?? fonts[0]
        let midY = baseline + number.font.capHeight / 2
        if let symbol {
            self.drawAgentsSymbol(
                symbol,
                in: CGRect(origin: CGPoint(x: textArea.minX, y: midY - symbol.size.height / 2), size: symbol.size),
                color: color)
        }
        self.agentsSmallText(time, color: color, font: font).draw(at: CGPoint(
            x: textArea.minX + symbolWidth,
            y: midY - font.capHeight / 2 + font.descender))
        guard beside != nil else { return }
        number.text.draw(at: CGPoint(
            x: textArea.maxX - number.text.size().width,
            y: baseline + number.font.descender))
    }

    /// "for 12m" or "left 31m": the pause's time on its own row, orange once the reminder is due.
    private func drawPauseTimeRow(in row: CGRect, summary: DockAgentsSummary, now: Date) {
        guard case let .paused(_, resumesAt, _) = summary.pause,
              let time = DockAgentsFormatting.pauseTime(summary.pause, now: now) else { return }
        let scale = self.metrics.scale
        let textArea = self.agentsTextArea(for: row)
        let reminder = DockAgentsFormatting.isPauseReminderDue(summary.pause, now: now)
        let font = self.agentsLabelFont
        let value = self.agentsSmallText(
            time.short,
            color: reminder ? .systemOrange : .labelColor,
            font: Self.roundedDigitFont(ofSize: 8.5 * scale, weight: .semibold))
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

        let label = self.resumeLabel(fitting: rect.width)
        let font = label?.attribute(.font, at: 0, effectiveRange: nil) as? NSFont
            ?? NSFont.systemFont(ofSize: 8.5 * scale, weight: .semibold)
        let triangle = self.resumeTriangleSize(font: font)
        let gap = 2 * scale
        let total = triangle.width + (label.map { gap + $0.size().width } ?? 0)
        let startX = rect.midX - total / 2
        let baseline = rect.midY - font.capHeight / 2

        let path = NSBezierPath()
        path.move(to: CGPoint(x: startX, y: baseline))
        path.line(to: CGPoint(x: startX, y: baseline + triangle.height))
        path.line(to: CGPoint(x: startX + triangle.width, y: baseline + triangle.height / 2))
        path.close()
        (reminder ? NSColor.systemOrange : NSColor.labelColor).setFill()
        path.fill()

        label?.draw(at: CGPoint(x: startX + triangle.width + gap, y: baseline + font.descender))
    }

    private func resumeTriangleSize(font: NSFont) -> CGSize {
        let height = (font.capHeight * 0.95).rounded()
        return CGSize(width: height * 0.85, height: height)
    }

    /// The Resume button's word, a size smaller where it must be. Nil only where the triangle has to stand alone.
    func resumeLabel(fitting width: CGFloat) -> NSAttributedString? {
        let scale = self.metrics.scale
        for size in [8.5, 7.5, 6.5] {
            let font = NSFont.systemFont(ofSize: size * scale, weight: .semibold)
            let label = self.agentsSmallText(
                DockAgentsText.string("dock_agents_resume_button"), color: .labelColor, font: font)
            if label.size().width + self.resumeTriangleSize(font: font).width + 2 * scale <= width - 2 * scale {
                return label
            }
        }
        return nil
    }

    // MARK: Badge

    /// What the corner badge shows, and how wide it is.
    ///
    /// The dot sits on the pill's corner, like a notification badge, so it is not counted in the width: beside the
    /// count it would leave a two-icon panel's title no room.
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
            return (text, dot, nil, max(height, (text.size().width + padding * 2).rounded(.up)))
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
        // Once the reminder is due the pill turns solid orange, a change that reads without colour or motion.
        let fill = summary.pause.isPaused && reminder ? NSColor.systemOrange
            : NSColor.labelColor.withAlphaComponent(hovered ? 0.18 : 0.1)
        fill.setFill()
        NSBezierPath(roundedRect: pill, xRadius: pill.height / 2, yRadius: pill.height / 2).fill()

        switch content.symbol {
        case .pause:
            let height = (pill.height * 0.5).rounded()
            let width = (height * 0.9).rounded()
            self.drawPauseBars(
                in: CGRect(x: pill.midX - width / 2, y: pill.midY - height / 2, width: width, height: height),
                color: reminder ? .white : .secondaryLabelColor)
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
        text.draw(at: CGPoint(
            x: pill.midX - text.size().width / 2,
            y: pill.midY - font.capHeight / 2 + font.descender))
        guard let dot = content.dot else { return }
        // On the pill's top-right corner, like a notification badge.
        let side = (4.5 * scale).rounded()
        let corner = CGRect(x: pill.maxX - side * 0.75, y: pill.maxY - side * 0.75, width: side, height: side)
        if self.neutralAttentionAccents {
            // A white dot on the tinted glow along the panel's edge: a dark ring keeps it apart.
            NSColor(calibratedWhite: 0, alpha: 0.45).setFill()
            NSBezierPath(ovalIn: corner.insetBy(dx: -1 * scale, dy: -1 * scale)).fill()
        }
        dot.setFill()
        NSBezierPath(ovalIn: corner).fill()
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
