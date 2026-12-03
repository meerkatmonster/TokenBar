import AppKit

/// Which provider's row a click on the usage panel hit, so the host can open that provider's menu.
public enum DockUsageClick {
    /// How long after it happened a click still counts as the one being answered.
    private static let freshness: TimeInterval = 1

    /// The provider under the click `event`. Nil for anything but a fresh left click on a provider's row, such as a
    /// click on a header or a press from VoiceOver.
    @MainActor
    public static func providerID(for event: NSEvent?) -> String? {
        guard let event, event.type == .leftMouseUp,
              ProcessInfo.processInfo.systemUptime - event.timestamp < self.freshness,
              let root = event.window?.contentView,
              let view = self.usageView(under: root.hitTest(event.locationInWindow))
        else { return nil }
        return view.providerID(at: view.convert(event.locationInWindow, from: nil))
    }

    @MainActor
    private static func usageView(under view: NSView?) -> DockUsageContentView? {
        guard let view else { return nil }
        return view as? DockUsageContentView ?? self.usageView(under: view.superview)
    }
}

extension DockUsageContentView {
    /// The provider whose row is at `point` (view coordinates), in either half. Nil on a header, the AGENTS section,
    /// or anywhere else that is no provider's row.
    ///
    /// A half is divided where its rows meet, so a click in the space around a row still finds it. This follows the
    /// arrangement `drawHalf` and the one-icon grid draw: ``DockPanelRowLayout`` columns, at most two rows each.
    func providerID(at point: CGPoint) -> String? {
        let providers = self.snapshot.providers
        guard !providers.isEmpty, self.agentsHitTarget(at: point) == nil, let layout = self.sectionLayout else {
            return nil
        }
        let scale = self.metrics.scale
        let headerHeight = DockUsageSectionLayout.headerHeight(metrics: self.metrics)

        if self.isCompact {
            let content = layout.usage
            let count = min(providers.count, DockPanelRowLayout.rowsPerFullColumn)
            let rowsTop = content.maxY - headerHeight - 2 * scale
            guard content.contains(point), point.y <= rowsTop, rowsTop > content.minY else { return nil }
            let row = Int((rowsTop - point.y) / ((rowsTop - content.minY) / CGFloat(count)))
            return providers[min(row, count - 1)].id
        }

        guard var rows = [layout.session, layout.weekly].compactMap(\.self).first(where: { $0.contains(point) }) else {
            return nil
        }
        if self.metrics.tileSize >= DockUsageSectionLayout.headerMinimumTileSize || layout.badge != nil {
            rows.size.height -= headerHeight + 3 * scale
        }
        guard point.y <= rows.maxY else { return nil }
        let arrangement = DockPanelRowLayout(providerCount: providers.count, availableWidth: rows.width, scale: scale)
        guard arrangement.visibleCount > 0 else { return nil }
        let column = Int((point.x - rows.minX + arrangement.columnGap / 2)
            / (arrangement.columnWidth + arrangement.columnGap))
        let row = arrangement.rowsPerColumn > 1 && point.y < rows.midY ? 1 : 0
        let index = max(0, column) * arrangement.rowsPerColumn + row
        return index < arrangement.visibleCount ? providers[index].id : nil
    }
}
