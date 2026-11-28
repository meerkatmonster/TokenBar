import CoreGraphics

/// Where the panel parks along the Dock's screen edge.
///
/// "Leading" is the left end of a bottom Dock and the top end of a side Dock; "trailing" is the other end.
public enum DockPanelPlacement: Equatable, Sendable {
    /// Hugs the Dock's leading end. Falls back to the screen corner when the Dock's frame is unknown.
    case dockLeading
    /// Hugs the Dock's trailing end. Falls back to the screen corner when the Dock's frame is unknown.
    case dockTrailing
    /// A fixed spot along the edge: 0 is the leading corner, 1 the trailing corner.
    case free(fraction: Double)
}

extension DockPanelPlacement {
    private static let leadingRawValue = "leading"
    private static let trailingRawValue = "trailing"
    private static let freePrefix = "free:"

    /// Stable string form for persisting the placement in user defaults.
    public var storageValue: String {
        switch self {
        case .dockLeading: Self.leadingRawValue
        case .dockTrailing: Self.trailingRawValue
        case let .free(fraction): "\(Self.freePrefix)\(fraction)"
        }
    }

    public init?(storageValue: String) {
        switch storageValue {
        case Self.leadingRawValue:
            self = .dockLeading
        case Self.trailingRawValue:
            self = .dockTrailing
        default:
            guard storageValue.hasPrefix(Self.freePrefix),
                  let fraction = Double(storageValue.dropFirst(Self.freePrefix.count)),
                  fraction.isFinite
            else { return nil }
            self = .free(fraction: min(1, max(0, fraction)))
        }
    }
}

/// Pure frame math for the panel, kept free of AppKit so it is easy to test.
public enum DockPanelPlacementResolver {
    /// Space between the Dock's end and the panel.
    public static let dockGap: CGFloat = 8
    /// Space kept between the panel and the screen's corners.
    public static let screenMargin: CGFloat = 8
    /// Gap between the screen edge and the panel when the Dock's real frame is unknown.
    public static let fallbackEdgeMargin: CGFloat = 5
    /// A drag that ends this close to a Dock end snaps the panel onto it.
    public static let snapDistance: CGFloat = 28

    /// The widest panel, up to `requested` icons, that fits beside the Dock without covering it.
    ///
    /// A long Dock leaves little room at its ends, so a wide panel narrows (down to a compact
    /// one-icon readout) rather than sit on top of Dock icons. Free placements keep the requested
    /// width. When the Dock's frame is unknown its length is too, so the panel takes the minimum:
    /// the screen corner is the one spot a long Dock is least likely to reach.
    public static func fittingTiles(
        requested: Int,
        minimum: Int = 1,
        placement: DockPanelPlacement,
        allowsAlternateEnd: Bool = true,
        geometry: DockGeometry)
        -> Int
    {
        // Never longer than the edge itself (on a side Dock, the span between the menu bar and the
        // screen's bottom), whatever the placement or shrink setting.
        var fitsEdge = max(1, requested)
        while fitsEdge > 1, geometry.metrics.length(tiles: fitsEdge) > self.maximumLength(geometry: geometry) {
            fitsEdge -= 1
        }
        let requested = min(requested, fitsEdge)
        let minimum = min(minimum, requested)
        guard requested > minimum else { return requested }
        if case .free = placement { return requested }
        guard geometry.dockBarFrame != nil else { return minimum }

        for tiles in stride(from: requested, through: minimum, by: -1) {
            let size = geometry.metrics.size(tiles: tiles, edge: geometry.preferences.edge)
            let resolved = self.resolve(
                placement: placement,
                size: size,
                allowsAlternateEnd: allowsAlternateEnd,
                obstacles: [],
                geometry: geometry)
            if !resolved.isRaised {
                return tiles
            }
        }
        return minimum
    }

    /// Room along the Dock's edge between one end of the Dock and the screen corner, for a panel that
    /// hugs that end. Nil when the Dock's frame is unknown or the placement is free.
    public static func availableLength(placement: DockPanelPlacement, geometry: DockGeometry) -> CGFloat? {
        guard let bar = geometry.dockBarFrame else { return nil }
        let isHorizontal = geometry.preferences.edge.isHorizontal
        let range = self.axisRange(size: .zero, geometry: geometry)
        let beforeDock = (isHorizontal ? bar.minX : bar.minY) - self.dockGap - range.lowerBound
        let afterDock = range.upperBound - ((isHorizontal ? bar.maxX : bar.maxY) + self.dockGap)
        switch placement {
        // Leading is low x on a bottom Dock, but high y (the top) on a side Dock.
        case .dockLeading: return max(0, isHorizontal ? beforeDock : afterDock)
        case .dockTrailing: return max(0, isHorizontal ? afterDock : beforeDock)
        case .free: return nil
        }
    }

    /// The longest a panel may be: the screen's width for a bottom Dock, and for a side Dock the
    /// usable height between the menu bar and the bottom of the screen, less the corner margins.
    public static func maximumLength(geometry: DockGeometry) -> CGFloat {
        let span = geometry.preferences.edge.isHorizontal ? geometry.screenFrame.width : geometry.visibleFrame.height
        return max(0, span - 2 * self.screenMargin)
    }

    /// Room for the widget strip, which drops its lowest-ranked widgets to fit: beside the Dock for the
    /// Dock-end placements, the whole edge for a free one.
    public static func availableWidgetLength(placement: DockPanelPlacement, geometry: DockGeometry) -> CGFloat {
        if case .free = placement {
            return self.maximumLength(geometry: geometry)
        }
        // Without the Dock's frame its length is unknown; budget for a short strip in the corner.
        let fallback = min(geometry.metrics.length(tiles: 3), self.maximumLength(geometry: geometry))
        return self.availableLength(placement: placement, geometry: geometry) ?? fallback
    }

    /// The panel's frame for a placement.
    ///
    /// - Parameter allowsAlternateEnd: When the preferred end of the Dock has no room, the panel may
    ///   move to the other end. Turn this off when another panel already lives there.
    /// - Parameter avoiding: Frames of other panels. A freely placed panel keeps clear of them as well
    ///   as the Dock; panels hugging the Dock's ends ignore them.
    public static func frame(
        tiles: Int,
        placement: DockPanelPlacement,
        allowsAlternateEnd: Bool = true,
        avoiding obstacles: [CGRect] = [],
        geometry: DockGeometry)
        -> CGRect
    {
        self.frame(
            length: geometry.metrics.length(tiles: tiles),
            placement: placement,
            allowsAlternateEnd: allowsAlternateEnd,
            avoiding: obstacles,
            geometry: geometry)
    }

    /// The frame for a panel of an arbitrary length along the Dock, such as the widget strip.
    public static func frame(
        length: CGFloat,
        placement: DockPanelPlacement,
        allowsAlternateEnd: Bool = true,
        avoiding obstacles: [CGRect] = [],
        geometry: DockGeometry)
        -> CGRect
    {
        let size = self.size(length: length, geometry: geometry)
        let resolved = self.resolve(
            placement: placement,
            size: size,
            allowsAlternateEnd: allowsAlternateEnd,
            obstacles: obstacles,
            geometry: geometry)
        return self.frame(axisOrigin: resolved.axisOrigin, isRaised: resolved.isRaised, size: size, geometry: geometry)
    }

    /// Converts a dragged frame back into a placement, snapping to the Dock's ends when close.
    public static func placement(forDraggedFrame frame: CGRect, tiles: Int, geometry: DockGeometry)
        -> DockPanelPlacement
    {
        self.placement(forDraggedFrame: frame, length: geometry.metrics.length(tiles: tiles), geometry: geometry)
    }

    public static func placement(forDraggedFrame frame: CGRect, length: CGFloat, geometry: DockGeometry)
        -> DockPanelPlacement
    {
        let edge = geometry.preferences.edge
        let size = self.size(length: length, geometry: geometry)
        let range = self.axisRange(size: size, geometry: geometry)
        let origin = edge.isHorizontal ? frame.minX : frame.minY

        for candidate in [DockPanelPlacement.dockLeading, .dockTrailing] {
            guard let snapped = self.dockEndOrigin(for: candidate, size: size, geometry: geometry),
                  range.contains(snapped),
                  abs(snapped - origin) <= self.snapDistance
            else { continue }
            return candidate
        }

        let span = range.upperBound - range.lowerBound
        guard span > 0 else { return .free(fraction: 0) }
        let progress = Double((min(range.upperBound, max(range.lowerBound, origin)) - range.lowerBound) / span)
        // Side Docks run top to bottom, but AppKit's y axis runs bottom to top.
        return .free(fraction: edge.isHorizontal ? progress : 1 - progress)
    }

    /// Clamps a dragged frame so it stays on the Dock's edge and inside the screen.
    public static func constrainedDragFrame(_ frame: CGRect, tiles: Int, geometry: DockGeometry) -> CGRect {
        self.constrainedDragFrame(frame, length: geometry.metrics.length(tiles: tiles), geometry: geometry)
    }

    public static func constrainedDragFrame(_ frame: CGRect, length: CGFloat, geometry: DockGeometry) -> CGRect {
        let edge = geometry.preferences.edge
        let size = self.size(length: length, geometry: geometry)
        let range = self.axisRange(size: size, geometry: geometry)
        let origin = edge.isHorizontal ? frame.minX : frame.minY
        let clamped = min(range.upperBound, max(range.lowerBound, origin))
        return self.frame(axisOrigin: clamped, isRaised: false, size: size, geometry: geometry)
    }

    // MARK: - Axis math

    private static func size(length: CGFloat, geometry: DockGeometry) -> CGSize {
        let length = min(length, self.maximumLength(geometry: geometry))
        let thickness = geometry.metrics.thickness
        return geometry.preferences.edge.isHorizontal
            ? CGSize(width: length, height: thickness)
            : CGSize(width: thickness, height: length)
    }

    private struct Resolved {
        var axisOrigin: CGFloat
        /// No room at either end of the Dock: the panel sits just beyond the Dock bar instead of on it.
        var isRaised: Bool
    }

    /// Allowed origins along the Dock's axis (x for a bottom Dock, y for a side Dock).
    private static func axisRange(size: CGSize, geometry: DockGeometry) -> ClosedRange<CGFloat> {
        let lower: CGFloat
        let upper: CGFloat
        if geometry.preferences.edge.isHorizontal {
            lower = geometry.screenFrame.minX + self.screenMargin
            upper = geometry.screenFrame.maxX - self.screenMargin - size.width
        } else {
            // Stay clear of the menu bar on side Docks.
            lower = geometry.visibleFrame.minY + self.screenMargin
            upper = geometry.visibleFrame.maxY - self.screenMargin - size.height
        }
        return lower...max(lower, upper)
    }

    /// Origin along the axis that parks a panel just outside one end of the Dock bar.
    private static func dockEndOrigin(for placement: DockPanelPlacement, size: CGSize, geometry: DockGeometry)
        -> CGFloat?
    {
        guard let bar = geometry.dockBarFrame else { return nil }
        let isHorizontal = geometry.preferences.edge.isHorizontal
        let length = isHorizontal ? size.width : size.height
        let before = (isHorizontal ? bar.minX : bar.minY) - self.dockGap - length
        let after = (isHorizontal ? bar.maxX : bar.maxY) + self.dockGap
        switch placement {
        // Leading is low x on a bottom Dock, but high y (the top) on a side Dock.
        case .dockLeading: return isHorizontal ? before : after
        case .dockTrailing: return isHorizontal ? after : before
        case .free: return nil
        }
    }

    private static func resolve(
        placement: DockPanelPlacement,
        size: CGSize,
        allowsAlternateEnd: Bool,
        obstacles: [CGRect],
        geometry: DockGeometry)
        -> Resolved
    {
        let isHorizontal = geometry.preferences.edge.isHorizontal
        let range = self.axisRange(size: size, geometry: geometry)

        let alternate: DockPanelPlacement
        let corner: CGFloat
        switch placement {
        case let .free(fraction):
            let clamped = CGFloat(min(1, max(0, fraction.isFinite ? fraction : 0)))
            let progress = isHorizontal ? clamped : 1 - clamped
            let chosen = range.lowerBound + progress * (range.upperBound - range.lowerBound)
            return self.clearSpot(near: chosen, size: size, range: range, obstacles: obstacles, geometry: geometry)
        case .dockLeading:
            alternate = .dockTrailing
            corner = isHorizontal ? range.lowerBound : range.upperBound
        case .dockTrailing:
            alternate = .dockLeading
            corner = isHorizontal ? range.upperBound : range.lowerBound
        }

        // Without the Dock's frame there is nothing to hug or avoid: park in the corner.
        guard let preferred = self.dockEndOrigin(for: placement, size: size, geometry: geometry) else {
            return Resolved(axisOrigin: corner, isRaised: false)
        }
        if range.contains(preferred) {
            return Resolved(axisOrigin: preferred, isRaised: false)
        }
        if allowsAlternateEnd,
           let other = self.dockEndOrigin(for: alternate, size: size, geometry: geometry),
           range.contains(other)
        {
            return Resolved(axisOrigin: other, isRaised: false)
        }
        return Resolved(axisOrigin: corner, isRaised: true)
    }

    /// The free spot nearest `origin` that covers neither the Dock nor another panel on the Dock's
    /// row. When the edge has no such spot the panel is raised just beyond the Dock bar, as the
    /// Dock-end placements are, keeping the user's position along the edge.
    private static func clearSpot(
        near origin: CGFloat,
        size: CGSize,
        range: ClosedRange<CGFloat>,
        obstacles: [CGRect],
        geometry: DockGeometry)
        -> Resolved
    {
        let isHorizontal = geometry.preferences.edge.isHorizontal
        let length = isHorizontal ? size.width : size.height
        // The cross-axis band the panel occupies when sitting on the Dock's row.
        let row = self.frame(axisOrigin: origin, isRaised: false, size: size, geometry: geometry)
        func crossRange(_ rect: CGRect) -> (CGFloat, CGFloat) {
            isHorizontal ? (rect.minY, rect.maxY) : (rect.minX, rect.maxX)
        }
        let rowBand = crossRange(row)

        var blockers: [CGRect] = []
        if let bar = geometry.dockBarFrame { blockers.append(bar) }
        blockers += obstacles.filter { obstacle in
            let band = crossRange(obstacle)
            return band.0 < rowBand.1 - 0.5 && band.1 > rowBand.0 + 0.5
        }
        // Origins that would put the panel within `dockGap` of a blocker, as open intervals.
        let blocked = blockers.map { blocker -> (lower: CGFloat, upper: CGFloat) in
            let start = isHorizontal ? blocker.minX : blocker.minY
            let end = isHorizontal ? blocker.maxX : blocker.maxY
            return (start - self.dockGap - length, end + self.dockGap)
        }
        func isClear(_ candidate: CGFloat) -> Bool {
            guard candidate >= range.lowerBound - 0.5, candidate <= range.upperBound + 0.5 else { return false }
            return !blocked.contains { candidate > $0.lower + 0.5 && candidate < $0.upper - 0.5 }
        }

        if isClear(origin) {
            return Resolved(axisOrigin: origin, isRaised: false)
        }
        let candidates = blocked.flatMap { [$0.lower, $0.upper] }.filter(isClear)
        if let nearest = candidates.min(by: { abs($0 - origin) < abs($1 - origin) }) {
            return Resolved(axisOrigin: min(range.upperBound, max(range.lowerBound, nearest)), isRaised: false)
        }
        // Raising clears the Dock bar; without its frame there is nothing to rise above.
        return Resolved(axisOrigin: origin, isRaised: geometry.dockBarFrame != nil)
    }

    private static func frame(axisOrigin: CGFloat, isRaised: Bool, size: CGSize, geometry: DockGeometry) -> CGRect {
        let screen = geometry.screenFrame
        let bar = geometry.dockBarFrame
        switch geometry.preferences.edge {
        case .bottom:
            var y = bar?.minY ?? (screen.minY + self.fallbackEdgeMargin)
            if isRaised, let bar { y = bar.maxY + self.dockGap }
            return CGRect(x: axisOrigin, y: y, width: size.width, height: size.height)
        case .left:
            var x = bar?.minX ?? (screen.minX + self.fallbackEdgeMargin)
            if isRaised, let bar { x = bar.maxX + self.dockGap }
            return CGRect(x: x, y: axisOrigin, width: size.width, height: size.height)
        case .right:
            var x = bar.map { $0.maxX - size.width } ?? (screen.maxX - self.fallbackEdgeMargin - size.width)
            if isRaised, let bar { x = bar.minX - self.dockGap - size.width }
            return CGRect(x: x, y: axisOrigin, width: size.width, height: size.height)
        }
    }
}
