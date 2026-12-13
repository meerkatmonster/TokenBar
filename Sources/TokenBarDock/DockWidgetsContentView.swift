import AppKit

/// Draws the widget strip: a row of small system readouts, in the user's priority order.
@MainActor
final class DockWidgetsContentView: DockPanelContentView {
    /// The widgets that currently fit, in display order.
    var kinds: [DockWidgetKind] = [] {
        didSet {
            guard self.kinds != oldValue else { return }
            self.refreshDescription()
            self.updateMinuteTimer()
        }
    }

    var snapshot = SystemStatsSnapshot() {
        didSet { if self.snapshot != oldValue { self.refreshDescription() } }
    }

    var history = SystemStatsHistory() {
        didSet { if self.history != oldValue { self.needsDisplay = true } }
    }

    var calendar = DockCalendarSnapshot() {
        didSet { if self.calendar != oldValue { self.refreshDescription() } }
    }

    var temperatureOverview: TemperatureOverview? {
        didSet { if self.temperatureOverview != oldValue { self.refreshDescription() } }
    }

    var temperatureUnit = SystemTemperatureUnit.current() {
        didSet { if self.temperatureUnit != oldValue { self.refreshDescription() } }
    }

    /// The zone the world clock widget follows.
    var worldClockTimeZone = DockWorldClock.timeZone(for: DockWorldClock.defaultTimeZoneIdentifier) {
        didSet { if self.worldClockTimeZone != oldValue { self.refreshDescription() } }
    }

    /// Injectable so tests and previews can pin the clock.
    var now: () -> Date = Date.init

    /// Date and time formatters for the local zone and locale, rebuilt when either changes.
    private var formatters = LocalFormatters()
    /// Redraws the time-based widgets as each minute turns; the sensor sampler may not be running at all.
    private var minuteTimer: Timer?
    private var timeObservers: [NSObjectProtocol] = []

    override var accessibilityTitle: String {
        DockWidgetText.string("dock_widget_strip_name")
    }

    /// One line per widget on screen, in screen order, read by VoiceOver.
    override var contentDescription: String {
        let now = self.now()
        return self.kinds.map { self.spokenDescription(of: $0, now: now) }.joined(separator: "\n")
    }

    /// The tooltip: a short line per widget on screen. The accessibility help stays a hint, so VoiceOver does
    /// not read the readings twice.
    var shortDescription: String {
        let now = self.now()
        return self.kinds.compactMap { self.shortDescription(of: $0, now: now) }.joined(separator: "\n")
    }

    override func refreshDescription() {
        super.refreshDescription()
        let summary = self.withAccessibilityNotice(self.shortDescription)
        self.toolTip = summary.isEmpty ? nil : summary
        self.setAccessibilityHelp(DockWidgetText.string("dock_widget_strip_click_for_details"))
    }

    /// Offers "Allow Accessibility…" while it is missing, like the notice glyph.
    override func accessibilityCustomActions() -> [NSAccessibilityCustomAction]? {
        let actions = self.accessibilityNoticeActions
        return actions.isEmpty ? super.accessibilityCustomActions() : actions
    }

    // Series colours for the network trend, validated together for dark surfaces. Identity is also
    // carried by the arrows, never by colour alone.
    static let downloadColor = NSColor(srgbRed: 0x33 / 255, green: 0x8C / 255, blue: 0xED / 255, alpha: 1)
    /// Violet, not orange: orange is a warning colour on this strip. It stays apart from the blue in lightness too.
    static let uploadColor = NSColor(srgbRed: 0xB5 / 255, green: 0x87 / 255, blue: 0xF5 / 255, alpha: 1)
    /// One hue for every gauge; orange and red are reserved for readings that need attention.
    private static let gaugeColor = downloadColor

    typealias GaugeFigure = (text: NSAttributedString, font: NSFont)

    struct WidgetLayout {
        let kind: DockWidgetKind
        let rect: CGRect
        let reading: GaugeReading?
        var figure: GaugeFigure?
    }

    override func drawContent(in content: CGRect) {
        for widget in self.layoutWidgets(in: content) {
            if let reading = widget.reading, let figure = widget.figure {
                self.drawGauge(reading, number: figure, in: widget.rect)
            } else {
                self.drawTextWidget(widget.kind, in: widget.rect)
            }
        }
    }

    /// Keep fitted figures only for this draw. A later ring can shrink the shared size, in which case
    /// only earlier, larger figures need fitting again. Missing readings never constrain the size.
    func layoutWidgets(in content: CGRect) -> [WidgetLayout] {
        let spacing = DockWidgetLayout.spacing(metrics: self.metrics)
        var widgets: [WidgetLayout] = []
        widgets.reserveCapacity(self.kinds.count)
        var offset: CGFloat = 0
        var size = 13.5 * self.metrics.scale
        for kind in self.kinds {
            let length = DockWidgetLayout.length(of: kind, metrics: self.metrics, edge: self.edge)
            let rect = self.edge.isHorizontal
                ? CGRect(x: content.minX + offset, y: content.minY, width: length, height: content.height)
                // Side Docks stack the widgets from the top.
                : CGRect(x: content.minX, y: content.maxY - offset - length, width: content.width, height: length)
            let reading = self.gaugeReading(kind)
            var widget = WidgetLayout(kind: kind, rect: rect, reading: reading)
            if let reading, reading.value != nil {
                let figure = self.gaugeFigure(reading, size: size, in: rect)
                widget.figure = figure
                size = min(size, figure.font.pointSize)
            }
            widgets.append(widget)
            offset += length + spacing
        }
        for index in widgets.indices {
            let widget = widgets[index]
            if let reading = widget.reading, widget.figure?.font.pointSize != size {
                widgets[index].figure = self.gaugeFigure(reading, size: size, in: widget.rect)
            }
        }
        return widgets
    }

    private func drawTextWidget(_ kind: DockWidgetKind, in rect: CGRect) {
        switch kind {
        case .network:
            self.drawNetwork(in: rect)
        case .battery:
            self.drawBattery(in: rect)
        case .calendar:
            self.drawCalendar(in: rect)
        case .clock:
            self.drawClock(in: rect)
        case .worldClock:
            self.drawWorldClock(in: rect)
        case .cpu, .memory, .gpu, .disk, .volume, .temperature:
            break
        }
    }

    // MARK: - Text widgets' shared lines

    /// Where the text widgets (battery, calendar, clocks) put their main value's baseline, so the values line up
    /// along the strip whatever else each widget stacks above or below.
    func primaryBaseline(in rect: CGRect) -> CGFloat {
        rect.midY - 2 * self.metrics.scale
    }

    /// Where their caption line (battery status, event time, date, place) sits.
    func captionBaseline(in rect: CGRect) -> CGFloat {
        rect.midY - 14 * self.metrics.scale
    }

    // MARK: - Gauge

    /// What one ring shows.
    struct GaugeReading {
        var value: String?
        var unit: String
        var fraction: Double?
        var level: DockUsageLevel
        var caption: String
        /// The caption in the level's colour: it names the reason for the ring's colour.
        var captionShowsLevel = false
        /// An SF Symbol drawn in place of the figure, for a state rather than a number (muted).
        var symbol: String?
        /// A tick on the ring, such as today's highest temperature.
        var marker: Double?
    }

    /// The ring for a gauge widget; nil for the others.
    func gaugeReading(_ kind: DockWidgetKind) -> GaugeReading? {
        let snapshot = self.snapshot
        func percent(_ value: Double?, level: DockUsageLevel, caption: String) -> GaugeReading {
            GaugeReading(
                value: value.map { "\(Int($0.rounded()))" },
                unit: "%",
                fraction: value.map { $0 / 100 },
                level: level,
                caption: caption)
        }
        switch kind {
        case .cpu:
            return percent(snapshot.cpuUsage, level: snapshot.cpuLevel, caption: "CPU")
        case .gpu:
            return percent(snapshot.gpuUsage, level: .normal, caption: "GPU")
        case .disk:
            return percent(
                snapshot.diskUsage,
                level: snapshot.diskLevel,
                caption: DockWidgetText.string("dock_widget_strip_disk"))
        case .memory:
            var reading = percent(
                snapshot.memoryUsage,
                level: snapshot.memoryLevel,
                caption: DockWidgetText.string("dock_widget_strip_mem"))
            // Memory pressure, not the share in use, can be what colours the ring: then the caption says so.
            if snapshot.memoryUsage != nil, snapshot.memoryPressure != .normal {
                reading.caption = DockWidgetText.string("dock_widget_strip_pressure")
                reading.captionShowsLevel = true
            }
            return reading
        case .volume:
            guard snapshot.isOutputMuted, snapshot.outputVolume != nil else {
                return percent(
                    snapshot.outputVolume.map { $0 * 100 },
                    level: .normal,
                    caption: DockWidgetText.string("dock_widget_strip_vol"))
            }
            return GaugeReading(
                value: nil,
                unit: "%",
                fraction: 0,
                level: .normal,
                caption: DockWidgetText.string("dock_widget_strip_muted"),
                symbol: "speaker.slash.fill")
        case .temperature:
            return GaugeReading(
                value: snapshot.temperature.map { "\(Int(self.temperatureUnit.value(fromCelsius: $0).rounded()))" },
                // °F and °C read so differently that the unit always goes with the number.
                unit: self.temperatureUnit.symbol,
                fraction: snapshot.temperature.map(SystemStatsSnapshot.temperatureFraction),
                level: snapshot.temperatureLevel,
                caption: DockWidgetText.string("dock_widget_strip_temp"),
                marker: TemperatureGaugeMarker.fraction(
                    overview: self.temperatureOverview,
                    now: self.now(),
                    calendar: Self.temperatureCalendar,
                    scale: self.metrics.scale))
        case .network, .battery, .calendar, .clock, .worldClock:
            return nil
        }
    }

    /// The ring's line width and the width a figure may take inside it.
    func gaugeMetrics(in rect: CGRect) -> (lineWidth: CGFloat, diameter: CGFloat, innerWidth: CGFloat) {
        let scale = self.metrics.scale
        let lineWidth = max(2.5, (4 * scale).rounded())
        let diameter = min(rect.width, rect.height) - lineWidth
        return (lineWidth, diameter, diameter - lineWidth - 5 * scale)
    }

    private func gaugeFigure(_ reading: GaugeReading, size: CGFloat, in rect: CGRect) -> GaugeFigure {
        self.valueText(
            reading.value,
            unit: reading.unit,
            color: Self.statusColor(for: reading.level, normal: .labelColor),
            preferredSize: size,
            fitting: self.gaugeMetrics(in: rect).innerWidth)
    }

    /// A ring that fills clockwise from the top, with the reading and its caption inside.
    private func drawGauge(_ reading: GaugeReading, number: GaugeFigure, in rect: CGRect) {
        let scale = self.metrics.scale
        let (lineWidth, diameter, innerWidth) = self.gaugeMetrics(in: rect)
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let radius = diameter / 2

        let track = NSBezierPath(ovalIn: CGRect(
            x: center.x - radius, y: center.y - radius, width: diameter, height: diameter))
        track.lineWidth = lineWidth
        NSColor.labelColor.withAlphaComponent(0.18).setStroke()
        track.stroke()

        if let fraction = reading.fraction, fraction > 0 {
            let arc = NSBezierPath()
            let sweep = 360 * CGFloat(min(1, fraction))
            arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - sweep, clockwise: true)
            arc.lineWidth = lineWidth
            arc.lineCapStyle = .round
            Self.statusColor(for: reading.level, normal: Self.gaugeColor).setStroke()
            arc.stroke()
        }

        if let marker = reading.marker {
            self.drawMarker(at: marker, center: center, radius: radius, lineWidth: lineWidth)
        }

        let caption = self.gaugeCaption(
            reading.caption,
            color: reading.captionShowsLevel
                ? Self.statusColor(for: reading.level, normal: .secondaryLabelColor)
                : .secondaryLabelColor,
            fitting: innerWidth - 2 * scale)
        let numberSize = number.text.size()
        let captionSize = caption.size()
        // The figure sits on the strip's shared baseline, level with the text widgets' values, and the caption under
        // it; the ring stays centred.
        let numberHeight = number.font.capHeight
        let gap = 2.5 * scale
        let numberBaseline = self.primaryBaseline(in: rect)
        if let symbol = reading.symbol {
            self.drawSymbol(
                symbol,
                pointSize: 11 * scale,
                color: .secondaryLabelColor,
                weight: .regular,
                centeredIn: CGRect(
                    x: center.x - innerWidth / 2,
                    y: numberBaseline,
                    width: innerWidth,
                    height: numberHeight))
        } else {
            number.text.draw(at: CGPoint(x: center.x - numberSize.width / 2, y: numberBaseline + number.font.descender))
        }
        caption.draw(at: CGPoint(
            x: center.x - captionSize.width / 2,
            y: numberBaseline - gap - captionSize.height * 0.9))
    }

    /// A ring's caption, shrunk a little when a longer word ("PRESSURE", or another language's) needs it.
    private func gaugeCaption(_ text: String, color: NSColor, fitting width: CGFloat) -> NSAttributedString {
        let scale = self.metrics.scale
        var size = 6.5 * scale
        while true {
            let caption = NSAttributedString(string: text, attributes: [
                .font: NSFont.systemFont(ofSize: size, weight: .semibold),
                .foregroundColor: color,
                .kern: 0.3 * scale * size / (6.5 * scale),
            ])
            if caption.size().width <= width || size <= 5 * scale {
                return caption
            }
            size -= 0.25
        }
    }

    /// A short radial tick across the ring at `fraction` of the way round. It takes the text colour, never the
    /// attention colours: a peak already reached needs nothing from the user.
    private func drawMarker(at fraction: Double, center: CGPoint, radius: CGFloat, lineWidth: CGFloat) {
        let angle = (90 - 360 * CGFloat(min(1, max(0, fraction)))) * .pi / 180
        let reach = lineWidth / 2 + 0.5
        func point(_ distance: CGFloat) -> CGPoint {
            CGPoint(x: center.x + distance * cos(angle), y: center.y + distance * sin(angle))
        }
        let tick = NSBezierPath()
        tick.move(to: point(radius - reach))
        tick.line(to: point(radius + reach))
        tick.lineWidth = max(1.25, 1.5 * self.metrics.scale)
        tick.lineCapStyle = .round
        NSColor.labelColor.withAlphaComponent(0.85).setStroke()
        tick.stroke()
    }

    // MARK: - Network

    /// Download over upload: an arrow, the current speed, and a small trend line for each.
    private func drawNetwork(in rect: CGRect) {
        let scale = self.metrics.scale
        let rowGap = 4 * scale
        let rowHeight = (rect.height - rowGap) / 2
        // Both trends share one scale so their heights can be compared. The floor keeps idle
        // chatter from being stretched into dramatic spikes.
        let peak = max(64 * 1024, (self.history.networkDown + self.history.networkUp).max() ?? 0)
        let rows: [(arrow: String, rate: Double?, series: [Double], color: NSColor)] = [
            ("↓", self.snapshot.networkDownRate, self.history.networkDown, Self.downloadColor),
            ("↑", self.snapshot.networkUpRate, self.history.networkUp, Self.uploadColor),
        ]
        for (index, row) in rows.enumerated() {
            let rowRect = CGRect(
                x: rect.minX,
                y: rect.maxY - CGFloat(index + 1) * rowHeight - CGFloat(index) * rowGap,
                width: rect.width,
                height: rowHeight)
            let trendHeight = max(5, (rowHeight * 0.36).rounded())
            let textArea = CGRect(
                x: rowRect.minX,
                y: rowRect.minY + trendHeight + 1 * scale,
                width: rowRect.width,
                height: rowRect.height - trendHeight - 1 * scale)

            let arrow = NSAttributedString(string: row.arrow, attributes: [
                .font: NSFont.systemFont(ofSize: 10.5 * scale, weight: .heavy),
                .foregroundColor: row.color,
            ])
            let arrowSize = arrow.size()
            arrow.draw(at: CGPoint(x: textArea.minX, y: textArea.midY - arrowSize.height / 2))

            let parts = row.rate.map(SystemStatsFormatting.rateParts)
            let unit = NSAttributedString(string: parts?.unit ?? "", attributes: [
                .font: NSFont.systemFont(ofSize: 6.5 * scale, weight: .semibold),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
            let unitSize = unit.size()
            let number = self.valueText(
                parts?.value,
                unit: "",
                color: .labelColor,
                preferredSize: 12.5 * scale,
                fitting: textArea.width - arrowSize.width - unitSize.width - 5 * scale)
            let baseline = textArea.midY - number.font.capHeight / 2
            unit.draw(at: CGPoint(x: textArea.maxX - unitSize.width, y: baseline - 1 * scale))
            number.text.draw(at: CGPoint(
                x: textArea.maxX - unitSize.width - 2 * scale - number.text.size().width,
                y: baseline + number.font.descender))

            self.drawTrend(
                row.series,
                peak: peak,
                color: row.color,
                in: CGRect(x: rowRect.minX, y: rowRect.minY, width: rowRect.width, height: trendHeight))
        }
    }

    private func drawTrend(_ series: [Double], peak: Double, color: NSColor, in rect: CGRect) {
        // A faint baseline keeps the row anchored before any data has arrived.
        NSColor.labelColor.withAlphaComponent(0.14).setFill()
        CGRect(x: rect.minX, y: rect.minY, width: rect.width, height: self.hairline).fill()
        guard series.count > 1, peak > 0 else { return }

        let step = rect.width / CGFloat(SystemStatsHistory.capacity - 1)
        // Newest reading sits at the right edge; older ones trail off to the left.
        let startX = rect.maxX - CGFloat(series.count - 1) * step
        let path = NSBezierPath()
        for (index, value) in series.enumerated() {
            let point = CGPoint(
                x: startX + CGFloat(index) * step,
                y: rect.minY + 1 + (rect.height - 2) * CGFloat(min(1, value / peak)))
            if index == 0 {
                path.move(to: point)
            } else {
                path.line(to: point)
            }
        }
        path.lineWidth = max(1, 1.5 * self.metrics.scale)
        path.lineJoinStyle = .round
        path.lineCapStyle = .round
        color.setStroke()
        path.stroke()
    }

    // MARK: - Battery

    private func drawBattery(in rect: CGRect) {
        guard let battery = self.snapshot.battery else { return }
        let scale = self.metrics.scale
        let level = battery.level
        let statusColor = Self.statusColor(for: level, normal: .systemGreen)

        let number = self.valueText(
            "\(Int(battery.percent.rounded()))",
            unit: "%",
            color: Self.statusColor(for: level, normal: .labelColor),
            preferredSize: 15 * scale,
            fitting: rect.width)
        let status = NSAttributedString(
            string: SystemStatsFormatting.batteryStatus(battery, style: .compact),
            attributes: [
                .font: NSFont.systemFont(ofSize: 7 * scale, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
        let numberSize = number.text.size()
        let statusSize = status.size()
        let bodySize = CGSize(width: 26 * scale, height: 11 * scale)
        let baseline = self.primaryBaseline(in: rect)

        // Battery glyph above the figure: an outlined body, a terminal nub, and a fill for the charge.
        let body = CGRect(
            x: rect.midX - bodySize.width / 2 - 1 * scale,
            y: baseline + number.font.capHeight + 3 * scale,
            width: bodySize.width,
            height: bodySize.height)
        let outline = NSBezierPath(roundedRect: body.insetBy(dx: 0.5, dy: 0.5), xRadius: 3 * scale, yRadius: 3 * scale)
        outline.lineWidth = 1
        NSColor.labelColor.withAlphaComponent(0.55).setStroke()
        outline.stroke()
        NSColor.labelColor.withAlphaComponent(0.55).setFill()
        NSBezierPath(
            roundedRect: CGRect(x: body.maxX + 1, y: body.midY - 2 * scale, width: 2 * scale, height: 4 * scale),
            xRadius: 1,
            yRadius: 1).fill()
        let inner = body.insetBy(dx: 2, dy: 2)
        var fill = inner
        fill.size.width = max(2, inner.width * CGFloat(battery.percent / 100))
        statusColor.setFill()
        NSBezierPath(roundedRect: fill, xRadius: 1.5 * scale, yRadius: 1.5 * scale).fill()
        if battery.isCharging {
            self.drawSymbol("bolt.fill", pointSize: 8 * scale, color: .labelColor, centeredIn: body)
        }

        number.text.draw(at: CGPoint(x: rect.midX - numberSize.width / 2, y: baseline + number.font.descender))
        self.drawCaptionLine(status, centeredIn: rect, width: statusSize.width)
    }

    /// Draws a widget's caption line centred on the shared caption baseline, cut short if it is wider than `rect`.
    private func drawCaptionLine(_ text: NSAttributedString, centeredIn rect: CGRect, width: CGFloat) {
        guard let font = text.attribute(.font, at: 0, effectiveRange: nil) as? NSFont else { return }
        let shown = min(rect.width, ceil(width))
        let height = ceil(text.size().height)
        let truncating = NSMutableAttributedString(attributedString: text)
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        truncating.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: text.length))
        truncating.draw(
            with: CGRect(
                x: rect.midX - shown / 2,
                y: self.captionBaseline(in: rect) - height + font.ascender,
                width: shown,
                height: height),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
    }

    private func drawSymbol(
        _ name: String,
        pointSize: CGFloat,
        color: NSColor,
        weight: NSFont.Weight = .bold,
        centeredIn rect: CGRect)
    {
        let configuration = NSImage.SymbolConfiguration(pointSize: pointSize, weight: weight)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
        else { return }
        image.draw(in: CGRect(
            x: rect.midX - image.size.width / 2,
            y: rect.midY - image.size.height / 2,
            width: image.size.width,
            height: image.size.height))
    }

    // MARK: - Calendar

    /// Today's date on the left; the event in progress or coming up next on the right.
    private func drawCalendar(in rect: CGRect) {
        guard self.edge.isHorizontal else {
            self.drawCalendarColumn(in: rect)
            return
        }
        let scale = self.metrics.scale
        let now = self.now()

        // Date block: weekday over the day of the month.
        let dateWidth = 30 * scale
        let weekday = NSAttributedString(
            string: self.formatters.weekday.string(from: now).uppercased(),
            attributes: [
                .font: NSFont.systemFont(ofSize: 7 * scale, weight: .bold),
                .foregroundColor: NSColor.systemRed,
                .kern: 0.4 * scale,
            ])
        let day = self.valueText(
            "\(self.formatters.calendar.component(.day, from: now))",
            unit: "",
            color: .labelColor,
            preferredSize: 21 * scale,
            fitting: dateWidth)
        let weekdaySize = weekday.size()
        let daySize = day.text.size()
        let gap = 3 * scale
        // The day sits on the strip's shared baseline, its weekday above it like the Calendar icon's.
        let dayBaseline = self.primaryBaseline(in: rect)
        let dateCenter = rect.minX + dateWidth / 2
        let weekdayFont = NSFont.systemFont(ofSize: 7 * scale, weight: .bold)
        weekday.draw(at: CGPoint(
            x: dateCenter - weekdaySize.width / 2,
            y: dayBaseline + day.font.capHeight + gap + weekdayFont.descender))
        day.text.draw(at: CGPoint(x: dateCenter - daySize.width / 2, y: dayBaseline + day.font.descender))

        // Divider between the date and the event.
        let dividerX = rect.minX + dateWidth + 5 * scale
        NSColor.labelColor.withAlphaComponent(0.14).setFill()
        CGRect(x: dividerX, y: rect.midY - rect.height * 0.36, width: self.hairline, height: rect.height * 0.72).fill()

        let textRect = CGRect(
            x: dividerX + 6 * scale,
            y: rect.minY,
            width: rect.maxX - dividerX - 6 * scale,
            height: rect.height)
        let lines = self.calendarLines(now: now)
        self.drawCalendarLines(lines, in: textRect)
    }

    /// A side Dock's calendar: the date block, and under it when today's next event starts (or, for one in progress,
    /// when it ends). The title is in the hover text; the column is too narrow for it.
    private func drawCalendarColumn(in rect: CGRect) {
        let scale = self.metrics.scale
        let now = self.now()
        let weekday = NSAttributedString(
            string: self.formatters.weekday.string(from: now).uppercased(),
            attributes: [
                .font: NSFont.systemFont(ofSize: 7 * scale, weight: .bold),
                .foregroundColor: NSColor.systemRed,
                .kern: 0.4 * scale,
            ])
        let day = self.valueText(
            "\(self.formatters.calendar.component(.day, from: now))",
            unit: "",
            color: .labelColor,
            preferredSize: 21 * scale,
            fitting: rect.width)
        let time = self.calendarColumnTime(now: now).map { text in
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingTail
            var size = 8 * scale
            var line: NSAttributedString
            // Shrink a long "Until" line a little before it is cut short.
            repeat {
                line = NSAttributedString(string: text, attributes: [
                    .font: NSFont.monospacedDigitSystemFont(ofSize: size, weight: .medium),
                    .foregroundColor: NSColor.secondaryLabelColor,
                    .paragraphStyle: paragraph,
                ])
                size -= 0.5
            } while line.size().width > rect.width && size >= 6.5 * scale
            return line
        }
        let weekdaySize = weekday.size()
        let daySize = day.text.size()
        let gap = 3 * scale
        let timeHeight = time.map { ceil($0.size().height) } ?? 0
        let blockHeight = weekdaySize.height * 0.8 + gap + day.font.capHeight
            + (time == nil ? 0 : gap + timeHeight * 0.8)
        let top = rect.midY + blockHeight / 2
        weekday.draw(at: CGPoint(x: rect.midX - weekdaySize.width / 2, y: top - weekdaySize.height * 0.9))
        let dayBaseline = top - weekdaySize.height * 0.8 - gap - day.font.capHeight
        day.text.draw(at: CGPoint(x: rect.midX - daySize.width / 2, y: dayBaseline + day.font.descender))
        if let time {
            time.draw(
                with: CGRect(
                    x: rect.minX,
                    y: dayBaseline - gap - timeHeight * 0.9,
                    width: rect.width,
                    height: timeHeight),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    /// The side Dock calendar's third line: today's next start time, "Until 8:00 PM" for an event in progress, or
    /// "All day". Nil without access, without an event, and for an event tomorrow, whose time alone would read as
    /// today's.
    private func calendarColumnTime(now: Date) -> String? {
        guard self.calendar.access == .granted, let event = self.calendar.nextEvent(now: now) else { return nil }
        if event.isAllDay || event.start <= now {
            return DockCalendarFormatting.timeRange(for: event, now: now, timeZone: self.formatters.calendar.timeZone)
        }
        guard self.formatters.calendar.isDate(event.start, inSameDayAs: now) else { return nil }
        return self.formatters.time.string(from: event.start)
    }

    private struct CalendarLines {
        var caption: String
        var title: String
        var detail: String
        /// Other events still ahead today, appended to `detail` (" · +2 more") only when the whole line still fits.
        var others = 0

        var detailSuffix: String {
            self.others > 0 ? " · " + DockWidgetText.format("dock_widget_strip_more", self.others) : ""
        }
    }

    private func calendarLines(now: Date) -> CalendarLines {
        func text(_ key: String) -> String {
            DockWidgetText.string(key)
        }
        let caption = text("dock_widget_strip_calendar")
        switch self.calendar.access {
        case .notDetermined:
            return CalendarLines(
                caption: caption,
                title: text("dock_widget_strip_allow_access"),
                detail: text("dock_widget_strip_click_to_allow"))
        case .denied:
            return CalendarLines(
                caption: caption,
                title: text("dock_widget_strip_no_access"),
                detail: text("dock_widget_strip_click_for_options"))
        case .unavailable:
            return CalendarLines(
                caption: caption,
                title: text("dock_widget_strip_not_available"),
                detail: text("dock_widget_strip_click_for_details"))
        case .granted:
            guard let event = self.calendar.nextEvent(now: now) else {
                // The widget looks through tomorrow; "TODAY" over "no more events" contradicted itself.
                return CalendarLines(
                    caption: caption,
                    title: text("dock_widget_strip_no_events"),
                    detail: text("dock_widget_strip_today_or_tomorrow"))
            }
            // The count of other events still ahead today, shown when there is room to say so. "more" keeps it
            // from reading as the world clock's "+1", which means the next day.
            let others = self.calendar.otherEventsTodayCount(
                besides: event,
                now: now,
                calendar: self.formatters.calendar)
            return CalendarLines(
                caption: DockCalendarFormatting.caption(for: event, now: now, calendar: self.formatters.calendar),
                title: event.title,
                detail: DockCalendarFormatting.timeRange(
                    for: event,
                    now: now,
                    timeZone: self.formatters.calendar.timeZone),
                others: others)
        }
    }

    /// The event's title on the strip's shared baseline, its time on the caption line under it, and the caption
    /// ("UP NEXT") above.
    private func drawCalendarLines(_ lines: CalendarLines, in rect: CGRect) {
        let scale = self.metrics.scale
        let truncating = NSMutableParagraphStyle()
        truncating.lineBreakMode = .byTruncatingTail
        let captionFont = NSFont.systemFont(ofSize: 6.5 * scale, weight: .semibold)
        let titleFont = NSFont.systemFont(ofSize: 10.5 * scale, weight: .semibold)
        let detailFont = NSFont.monospacedDigitSystemFont(ofSize: 8 * scale, weight: .medium)
        let caption = NSAttributedString(string: lines.caption, attributes: [
            .font: captionFont,
            .foregroundColor: NSColor.secondaryLabelColor,
            .kern: 0.4 * scale,
            .paragraphStyle: truncating,
        ])
        let title = NSAttributedString(string: lines.title, attributes: [
            .font: titleFont,
            .foregroundColor: NSColor.labelColor,
            .paragraphStyle: truncating,
        ])
        let detailAttributes: [NSAttributedString.Key: Any] = [
            .font: detailFont,
            .foregroundColor: NSColor.secondaryLabelColor,
            .paragraphStyle: truncating,
        ]
        let fullDetail = NSAttributedString(string: lines.detail + lines.detailSuffix, attributes: detailAttributes)
        let detail = fullDetail.size().width <= rect.width
            ? fullDetail
            : NSAttributedString(string: lines.detail, attributes: detailAttributes)
        let titleBaseline = self.primaryBaseline(in: rect)
        let rows: [(NSAttributedString, NSFont, CGFloat)] = [
            (caption, captionFont, titleBaseline + titleFont.capHeight + 3.5 * scale),
            (title, titleFont, titleBaseline),
            (detail, detailFont, self.captionBaseline(in: rect)),
        ]
        for (row, font, baseline) in rows {
            let height = ceil(row.size().height)
            // Drawing into a rect, not at a point, is what lets a long title truncate with an ellipsis.
            row.draw(
                with: CGRect(x: rect.minX, y: baseline - height + font.ascender, width: rect.width, height: height),
                options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        }
    }

    // MARK: - Clock

    /// Splits a localized short time such as "6:03 PM" into its digits and its day-period suffix.
    static func timeParts(_ text: String) -> (time: String, suffix: String) {
        let separators = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\u{202F}\u{00A0}"))
        let pieces = text.components(separatedBy: separators).filter { !$0.isEmpty }
        guard pieces.count > 1 else { return (text, "") }
        // The piece with digits is the time; whatever else there is ("PM", "a.m.") is the suffix.
        guard let timeIndex = pieces.firstIndex(where: { $0.contains(where: \.isNumber) }) else { return (text, "") }
        let suffix = pieces.enumerated().filter { $0.offset != timeIndex }.map(\.element).joined(separator: " ")
        return (pieces[timeIndex], suffix)
    }

    /// The clock's date line repeats the calendar widget's date, so it shows only without one.
    var clockShowsDate: Bool {
        !self.kinds.contains(.calendar)
    }

    /// The time over the date. Beside the calendar widget the date would only repeat it, so the time stands alone.
    private func drawClock(in rect: CGRect) {
        let scale = self.metrics.scale
        let now = self.now()
        let parts = Self.timeParts(self.formatters.time.string(from: now))
        let suffix = NSAttributedString(string: parts.suffix, attributes: [
            .font: NSFont.systemFont(ofSize: 7 * scale, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        let suffixWidth = parts.suffix.isEmpty ? 0 : suffix.size().width + 2 * scale
        let time = self.valueText(
            parts.time,
            unit: "",
            color: .labelColor,
            preferredSize: 20 * scale,
            fitting: rect.width - suffixWidth)
        let showsDate = self.clockShowsDate
        // Even alone it keeps the shared baseline, level with the world clock and the event title beside it.
        let baseline = self.primaryBaseline(in: rect)
        let timeSize = time.text.size()
        let startX = rect.midX - (timeSize.width + suffixWidth) / 2
        time.text.draw(at: CGPoint(x: startX, y: baseline + time.font.descender))
        if !parts.suffix.isEmpty {
            suffix.draw(at: CGPoint(x: startX + timeSize.width + 2 * scale, y: baseline - 1 * scale))
        }
        guard showsDate else { return }
        let date = NSAttributedString(string: self.formatters.date.string(from: now), attributes: [
            .font: NSFont.systemFont(ofSize: 8 * scale, weight: .medium),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        self.drawCaptionLine(date, centeredIn: rect, width: date.size().width)
    }

    // MARK: - World clock

    /// The time in the chosen zone, with its place name and a day marker when the date differs.
    private func drawWorldClock(in rect: CGRect) {
        let scale = self.metrics.scale
        let now = self.now()
        let zone = self.worldClockTimeZone
        let formatter = self.formatters.worldTime
        formatter.timeZone = zone
        let parts = Self.timeParts(formatter.string(from: now))
        let suffix = NSAttributedString(string: parts.suffix, attributes: [
            .font: NSFont.systemFont(ofSize: 7 * scale, weight: .semibold),
            .foregroundColor: NSColor.secondaryLabelColor,
        ])
        let suffixWidth = parts.suffix.isEmpty ? 0 : suffix.size().width + 2 * scale
        let time = self.valueText(
            parts.time,
            unit: "",
            color: .labelColor,
            preferredSize: 20 * scale,
            fitting: rect.width - suffixWidth)

        // Place name, then the day marker in a stronger colour so "+1" is not mistaken for part of the name.
        let label = NSMutableAttributedString(
            string: DockWorldClock.placeLabel(for: zone.identifier),
            attributes: [
                .font: NSFont.systemFont(ofSize: 8 * scale, weight: .medium),
                .foregroundColor: NSColor.secondaryLabelColor,
            ])
        let offset = DockWorldClock.dayOffset(of: zone, relativeTo: self.formatters.calendar.timeZone, at: now)
        let marker = DockWorldClock.dayMarker(forOffset: offset).map { marker in
            NSAttributedString(string: marker, attributes: [
                .font: NSFont.monospacedDigitSystemFont(ofSize: 8 * scale, weight: .bold),
                .foregroundColor: NSColor.labelColor,
            ])
        }
        let markerGap = 3 * scale
        let markerWidth = marker.map { ceil($0.size().width) + markerGap } ?? 0
        let labelSize = label.size()
        // A long place name truncates; the marker always stays whole.
        let labelWidth = min(ceil(labelSize.width), max(0, rect.width - markerWidth))

        let timeSize = time.text.size()
        let baseline = self.primaryBaseline(in: rect)
        let startX = rect.midX - (timeSize.width + suffixWidth) / 2
        time.text.draw(at: CGPoint(x: startX, y: baseline + time.font.descender))
        if !parts.suffix.isEmpty {
            suffix.draw(at: CGPoint(x: startX + timeSize.width + 2 * scale, y: baseline - 1 * scale))
        }

        let labelFont = NSFont.systemFont(ofSize: 8 * scale, weight: .medium)
        let lineY = self.captionBaseline(in: rect) - ceil(labelSize.height) + labelFont.ascender
        let lineStartX = rect.midX - (labelWidth + markerWidth) / 2
        let truncating = NSMutableParagraphStyle()
        truncating.lineBreakMode = .byTruncatingTail
        label.addAttribute(.paragraphStyle, value: truncating, range: NSRange(location: 0, length: label.length))
        label.draw(
            with: CGRect(x: lineStartX, y: lineY, width: labelWidth, height: ceil(labelSize.height)),
            options: [.usesLineFragmentOrigin, .truncatesLastVisibleLine])
        marker?.draw(at: CGPoint(x: lineStartX + labelWidth + markerGap, y: lineY))
    }

    /// "Tokyo: 9:05 AM, tomorrow", for the tooltip and VoiceOver.
    private func worldClockDescription(now: Date) -> String {
        let zone = self.worldClockTimeZone
        let formatter = self.formatters.worldTime
        formatter.timeZone = zone
        var text = "\(DockWorldClock.placeLabel(for: zone.identifier)): \(formatter.string(from: now))"
        let offset = DockWorldClock.dayOffset(of: zone, relativeTo: self.formatters.calendar.timeZone, at: now)
        if let day = DockWorldClock.dayDescription(forOffset: offset) {
            text += ", \(day)"
        }
        return text
    }

    // MARK: - Descriptions

    private func spokenDescription(of kind: DockWidgetKind, now: Date) -> String {
        let snapshot = self.snapshot
        func text(_ key: String) -> String {
            DockWidgetText.string(key)
        }
        func percent(_ value: Double?) -> String {
            value.map { "\(Int($0.rounded()))%" } ?? text("dock_widget_strip_measuring")
        }
        let unavailable = text("dock_widget_strip_unavailable")
        switch kind {
        case .cpu:
            return DockWidgetText.format("dock_widget_strip_cpu_line", percent(snapshot.cpuUsage))
        case .memory:
            guard let usage = snapshot.memoryUsage else {
                return DockWidgetText.format("dock_widget_strip_memory_line", unavailable)
            }
            let pressure = switch snapshot.memoryPressure {
            case .normal: text("dock_widget_strip_pressure_normal")
            case .warning: text("dock_widget_strip_pressure_elevated")
            case .critical: text("dock_widget_strip_pressure_critical")
            }
            return DockWidgetText.format("dock_widget_strip_memory_spoken", "\(Int(usage.rounded()))%", pressure)
        case .gpu:
            return DockWidgetText.format("dock_widget_strip_gpu_line", percent(snapshot.gpuUsage))
        case .temperature:
            let reading = snapshot.temperature.map {
                DockWidgetText.format(
                    "dock_widget_strip_hottest",
                    SystemStatsFormatting.temperature($0, unit: self.temperatureUnit))
            }
            return self.temperatureDescription(reading, now: now)
        case .network:
            return DockWidgetText.format(
                "dock_widget_strip_network_line",
                SystemStatsFormatting.networkDescription(snapshot) ?? text("dock_widget_strip_measuring"))
        case .battery:
            guard let battery = snapshot.battery else {
                return DockWidgetText.format("dock_widget_strip_battery_line", unavailable)
            }
            return DockWidgetText.format(
                "dock_widget_strip_battery_spoken",
                "\(Int(battery.percent.rounded()))%",
                SystemStatsFormatting.batteryStatus(battery))
        case .calendar:
            let lines = self.calendarLines(now: now)
            let caption = lines.caption.prefix(1) + lines.caption.dropFirst().lowercased()
            let more = lines.others > 0
                ? ", " + DockWidgetText.format("dock_widget_strip_more_today", lines.others)
                : ""
            let date = self.formatters.date.string(from: now)
            return DockWidgetText.format(
                "dock_widget_strip_calendar_spoken",
                date,
                String(caption),
                lines.title,
                lines.detail) + more
        case .clock:
            return DockWidgetText.format(
                "dock_widget_strip_time_spoken",
                self.formatters.time.string(from: now),
                self.formatters.date.string(from: now))
        case .disk:
            guard let usage = snapshot.diskUsage, let total = snapshot.diskTotalBytes,
                  let available = snapshot.diskAvailableBytes
            else { return DockWidgetText.format("dock_widget_strip_disk_line", unavailable) }
            return DockWidgetText.format(
                "dock_widget_strip_disk_spoken",
                "\(Int(usage.rounded()))%",
                SystemStatsFormatting.diskSize(available),
                SystemStatsFormatting.diskSize(total))
        case .volume:
            guard let volume = snapshot.outputVolume else {
                return DockWidgetText.format("dock_widget_strip_volume_line", unavailable)
            }
            return snapshot.isOutputMuted
                ? text("dock_widget_strip_volume_muted")
                : DockWidgetText.format("dock_widget_strip_volume_line", "\(Int((volume * 100).rounded()))%")
        case .worldClock:
            return self.worldClockDescription(now: now)
        }
    }

    /// The tooltip line for a widget; nil for a clock, whose face already says everything.
    private func shortDescription(of kind: DockWidgetKind, now: Date) -> String? {
        let snapshot = self.snapshot
        let unavailable = DockWidgetText.string("dock_widget_strip_unavailable")
        switch kind {
        case .cpu, .gpu, .volume, .battery, .network, .worldClock:
            return self.spokenDescription(of: kind, now: now)
        case .memory:
            return DockWidgetText.format(
                "dock_widget_strip_memory_line",
                snapshot.memoryUsage.map { "\(Int($0.rounded()))%" } ?? unavailable)
        case .temperature:
            let reading = snapshot.temperature.map {
                SystemStatsFormatting.temperature($0, unit: self.temperatureUnit)
            }
            return self.temperatureDescription(reading, now: now)
        case .disk:
            return snapshot.diskAvailableBytes.map {
                DockWidgetText.format("dock_widget_strip_disk_free", SystemStatsFormatting.diskSize($0))
            } ?? DockWidgetText.format("dock_widget_strip_disk_line", unavailable)
        case .calendar:
            let lines = self.calendarLines(now: now)
            return "\(lines.title), \(lines.detail)"
        case .clock:
            return nil
        }
    }

    /// The recorder's calendar: it follows a time zone change even when no clock widget is rebuilding formatters.
    private static var temperatureCalendar: Calendar {
        .autoupdatingCurrent
    }

    /// "Temperature: 64°C, peak today 98°C at 2:05 PM", without the peak while there is none to report.
    private func temperatureDescription(_ reading: String?, now: Date) -> String {
        let formatting = TemperatureFormatting(unit: self.temperatureUnit, calendar: Self.temperatureCalendar)
        let peak = formatting.hoverPeak(self.temperatureOverview, now: now)
        let line = DockWidgetText.format(
            "dock_widget_strip_temperature_line",
            reading ?? DockWidgetText.string("dock_widget_strip_unavailable"))
        return ([line] + [peak].compactMap(\.self)).joined(separator: ", ")
    }

    // MARK: - Time

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        self.updateMinuteTimer()
    }

    private var showsTime: Bool {
        self.kinds.contains { [.calendar, .clock, .worldClock].contains($0) }
    }

    /// Runs while a clock or the calendar is on the strip and the view is in a window.
    private func updateMinuteTimer() {
        let needsTimer = self.showsTime && self.window != nil
        guard needsTimer != (self.minuteTimer != nil) else { return }
        self.minuteTimer?.invalidate()
        self.minuteTimer = nil
        for observer in self.timeObservers {
            NotificationCenter.default.removeObserver(observer)
        }
        self.timeObservers = []
        guard needsTimer else { return }
        self.scheduleMinuteTimer()
        let names: [Notification.Name] = [
            .NSSystemTimeZoneDidChange, .NSSystemClockDidChange, NSLocale.currentLocaleDidChangeNotification,
        ]
        self.timeObservers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.timeSettingsDidChange(name)
                }
            }
        }
    }

    private func scheduleMinuteTimer() {
        self.minuteTimer?.invalidate()
        let now = Date()
        let nextMinute = (now.timeIntervalSinceReferenceDate / 60).rounded(.down) * 60 + 60
        let timer = Timer(
            fire: Date(timeIntervalSinceReferenceDate: nextMinute + 0.05),
            interval: 60,
            repeats: true)
        { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refreshDescription()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.minuteTimer = timer
    }

    private func timeSettingsDidChange(_ name: Notification.Name) {
        if name == .NSSystemTimeZoneDidChange {
            NSTimeZone.resetSystemTimeZone()
        }
        self.formatters = LocalFormatters()
        // A clock set forwards or back moves the next minute boundary.
        self.scheduleMinuteTimer()
        self.refreshDescription()
    }
}

/// The widget strip's formatters, made for the zone and locale current when they were built.
@MainActor
private struct LocalFormatters {
    let calendar: Calendar
    let weekday: DateFormatter
    let time: DateFormatter
    let date: DateFormatter
    /// Short time in whatever zone it is given.
    let worldTime: DateFormatter

    init() {
        let zone = TimeZone.current
        let locale = Locale.current
        var calendar = Calendar.current
        calendar.timeZone = zone
        self.calendar = calendar
        func formatter(_ configure: (DateFormatter) -> Void) -> DateFormatter {
            let formatter = DateFormatter()
            formatter.locale = locale
            formatter.timeZone = zone
            configure(formatter)
            return formatter
        }
        self.weekday = formatter { $0.setLocalizedDateFormatFromTemplate("EEE") }
        self.time = formatter {
            $0.dateStyle = .none
            $0.timeStyle = .short
        }
        self.date = formatter { $0.setLocalizedDateFormatFromTemplate("EEEMMMd") }
        self.worldTime = formatter {
            $0.dateStyle = .none
            $0.timeStyle = .short
        }
    }
}
