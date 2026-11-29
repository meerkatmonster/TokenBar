import AppKit

/// Draws the usage readout: session quotas on one half, weekly on the other.
@MainActor
final class DockUsageContentView: DockPanelContentView {
    var snapshot: DockPanelSnapshot = .empty {
        didSet { self.refreshDescription() }
    }

    override var accessibilityTitle: String {
        "Token Bar usage"
    }

    override var contentDescription: String {
        DockUsageFormatting.summary(for: self.snapshot)
    }

    // MARK: - Drawing

    override func drawContent(in content: CGRect) {
        let scale = self.metrics.scale
        guard !self.snapshot.providers.isEmpty else {
            self.drawCenteredMessage(self.snapshot.emptyText, in: content)
            return
        }
        if self.isCompact {
            self.drawCompactGrid(in: content)
            return
        }

        let gap = (self.edge.isHorizontal ? 12 : 10) * scale
        let sessionRect: CGRect
        let weeklyRect: CGRect
        if self.edge.isHorizontal {
            let width = (content.width - gap) / 2
            sessionRect = CGRect(x: content.minX, y: content.minY, width: width, height: content.height)
            weeklyRect = CGRect(x: content.maxX - width, y: content.minY, width: width, height: content.height)
        } else {
            // Side Docks stack the halves: session on top, weekly below.
            let height = (content.height - gap) / 2
            sessionRect = CGRect(x: content.minX, y: content.maxY - height, width: content.width, height: height)
            weeklyRect = CGRect(x: content.minX, y: content.minY, width: content.width, height: height)
        }

        self.drawSeparator(in: content)
        self.drawHalf(.session, title: self.snapshot.sessionTitle, in: sessionRect)
        self.drawHalf(.weekly, title: self.snapshot.weeklyTitle, in: weeklyRect)
    }

    private func drawSeparator(in content: CGRect) {
        let hairline = self.hairline
        NSColor.labelColor.withAlphaComponent(0.14).setFill()
        if self.edge.isHorizontal {
            let height = content.height * 0.72
            CGRect(
                x: content.midX - hairline / 2,
                y: content.midY - height / 2,
                width: hairline,
                height: height).fill()
        } else {
            let width = content.width * 0.72
            CGRect(
                x: content.midX - width / 2,
                y: content.midY - hairline / 2,
                width: width,
                height: hairline).fill()
        }
    }

    /// One icon wide: a small grid with a session column and a weekly column, one row per provider.
    private func drawCompactGrid(in content: CGRect) {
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
        let headerHeight = (9 * scale).rounded(.up)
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
            if provider.isOutdated() {
                context.setAlpha(0.45)
            }
            let iconSide = min(iconColumn, textArea.height)
            self.drawIcon(for: provider, in: CGRect(
                x: content.minX,
                y: textArea.midY - iconSide / 2,
                width: iconSide,
                height: iconSide))

            for column in columns {
                let window = provider.window(column.kind)
                let level = window?.level ?? .normal
                let value = window.map { self.snapshot.showsUsed ? $0.percentUsed : $0.percentLeft }
                // No percent sign: at this size the digits need the room.
                let number = self.valueText(
                    self.displayValue(window),
                    unit: "",
                    color: Self.statusColor(for: level, normal: .labelColor),
                    preferredSize: numberSize,
                    fitting: columnWidth)
                number.text.draw(at: CGPoint(
                    x: column.minX + columnWidth - number.text.size().width,
                    y: textArea.midY - number.font.capHeight / 2 + number.font.descender))
                self.drawMeter(
                    in: CGRect(x: column.minX, y: rowMinY, width: columnWidth, height: barHeight),
                    fraction: value.map { $0 / 100 },
                    color: Self.statusColor(for: level, normal: provider.tint))
            }
            context.restoreGState()
        }
    }

    private func drawHalf(_ kind: DockUsageWindowKind, title: String, in rect: CGRect) {
        let scale = self.metrics.scale
        var rowsRect = rect

        // The header is the first thing to go when the Dock is set very small.
        if self.metrics.tileSize >= 34 {
            let headerHeight = (9 * scale).rounded(.up)
            let header = self.headerText(title)
            NSGraphicsContext.saveGraphicsState()
            NSBezierPath(rect: rect).addClip()
            header.draw(at: CGPoint(x: rect.minX, y: rect.maxY - headerHeight))
            NSGraphicsContext.restoreGraphicsState()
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
                window: provider.window(kind),
                in: rowRect,
                isLarge: layout.isLarge,
                numberSize: numberSize)
        }
    }

    /// The number shown for a window: quota left, or quota used when the user prefers that.
    private func displayValue(_ window: DockUsageWindow?) -> String? {
        window.map { "\(Int((self.snapshot.showsUsed ? $0.percentUsed : $0.percentLeft).rounded()))" }
    }

    private func drawRow(
        provider: DockProviderUsage,
        window: DockUsageWindow?,
        in rect: CGRect,
        isLarge: Bool,
        numberSize: CGFloat)
    {
        guard let context = NSGraphicsContext.current?.cgContext else { return }
        let scale = self.metrics.scale
        context.saveGState()
        defer { context.restoreGState() }
        if provider.isOutdated() {
            context.setAlpha(0.45)
        }

        let level = window?.level ?? .normal
        let accent = Self.statusColor(for: level, normal: provider.tint)
        let numberColor = Self.statusColor(for: level, normal: .labelColor)

        // Bar along the bottom of the row.
        let barHeight = max(2, ((isLarge ? 4 : 3) * scale).rounded())
        let barRect = CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: barHeight)
        let value = window.map { self.snapshot.showsUsed ? $0.percentUsed : $0.percentLeft }
        self.drawMeter(in: barRect, fraction: value.map { $0 / 100 }, color: accent)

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

        let numberWidth = textArea.width - iconSide - 2 * scale
        let number = self.valueText(
            self.displayValue(window),
            unit: "%",
            color: numberColor,
            preferredSize: numberSize,
            fitting: numberWidth)
        let numberSize = number.text.size()
        let baseline = textArea.midY - number.font.capHeight / 2
        let numberOrigin = CGPoint(x: textArea.maxX - numberSize.width, y: baseline + number.font.descender)
        number.text.draw(at: numberOrigin)

        // Wide columns have room for the reset countdown between the icon and the number.
        if let resetsAt = window?.resetsAt {
            let countdown = NSAttributedString(
                string: DockUsageFormatting.compactReset(at: resetsAt),
                attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: 8.5 * scale, weight: .medium),
                    .foregroundColor: NSColor.secondaryLabelColor,
                ])
            let countdownSize = countdown.size()
            let start = iconRect.maxX + 4 * scale
            if numberOrigin.x - start >= countdownSize.width + 5 * scale {
                countdown.draw(at: CGPoint(x: start, y: textArea.midY - countdownSize.height / 2))
            }
        }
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
