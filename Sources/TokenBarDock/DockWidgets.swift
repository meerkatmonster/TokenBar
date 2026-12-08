import CoreGraphics
import Foundation

/// The widgets the Dock's widget strip can show.
public enum DockWidgetKind: String, CaseIterable, Codable, Sendable {
    case cpu
    case memory
    case gpu
    case temperature
    case network
    case battery
    case calendar
    case clock
    case disk
    case volume
    case worldClock

    /// Priority order for a fresh install: the first entries are kept longest when space runs out.
    public static let defaultOrder: [DockWidgetKind] = [
        .cpu, .memory, .temperature, .network, .battery, .calendar, .clock, .gpu, .disk, .volume, .worldClock,
    ]

    /// Widgets that stay off until the user turns them on, for new installs and upgrades alike.
    /// The world clock needs a zone chosen first; nobody should get a UTC clock they did not ask for.
    public static let hiddenByDefault: Set<DockWidgetKind> = [.worldClock]

    /// Widgets a fresh install starts without, while installs from before that keep them. The temperature comes
    /// from an undocumented macOS interface, so reading it is the user's choice.
    public static let offOnFreshInstall: Set<DockWidgetKind> = [.temperature]

    public var title: String {
        switch self {
        case .cpu: "CPU"
        case .memory: "Memory"
        case .gpu: "GPU"
        case .temperature: "Temperature"
        case .network: "Network"
        case .battery: "Battery"
        case .calendar: "Calendar"
        case .clock: "Clock"
        case .disk: "Disk"
        case .volume: "Volume"
        case .worldClock: "World Clock"
        }
    }

    /// One-line description for the Settings list.
    public var summary: String {
        switch self {
        case .cpu: "Processor use across all cores"
        case .memory: "Memory in use, colored by memory pressure"
        case .gpu: "Graphics processor use"
        case .temperature: "Hottest chip sensor (uses an undocumented macOS interface)"
        case .network: "Download and upload speed with a recent trend"
        case .battery: "Charge, charging state, and time remaining"
        case .calendar: "Today's date and your next event"
        case .clock: "Time and date"
        case .disk: "Startup disk space in use"
        case .volume: "Output volume"
        case .worldClock: "Time in another time zone"
        }
    }

    /// SF Symbol shown next to the widget in Settings.
    public var symbolName: String {
        switch self {
        case .cpu: "cpu"
        case .memory: "memorychip"
        case .gpu: "square.stack.3d.up"
        case .temperature: "thermometer.medium"
        case .network: "arrow.up.arrow.down"
        case .battery: "battery.75percent"
        case .calendar: "calendar"
        case .clock: "clock"
        case .disk: "internaldrive"
        case .volume: "speaker.wave.2"
        case .worldClock: "globe"
        }
    }

    /// Short caption drawn inside gauge widgets.
    var gaugeLabel: String {
        switch self {
        case .cpu: "CPU"
        case .memory: "MEM"
        case .gpu: "GPU"
        case .temperature: "TEMP"
        case .disk: "DISK"
        case .volume: "VOL"
        case .network: "NET"
        case .battery: "BATT"
        case .calendar, .clock, .worldClock: ""
        }
    }

    /// Length along the Dock at the reference Dock size on `edge`. Gauges are compact; text widgets need more.
    func referenceLength(edge: DockEdge) -> CGFloat {
        // A side Dock's column is only the Dock's thickness wide, so the calendar shows its date block alone.
        if self == .calendar, !edge.isHorizontal { return 64 }
        return self.referenceLength
    }

    /// Length along a bottom Dock at the reference Dock size.
    var referenceLength: CGFloat {
        switch self {
        case .cpu, .memory, .gpu, .temperature, .disk, .volume: 46
        case .network: 84
        case .battery: 58
        case .calendar: 132
        case .clock: 68
        // A little wider than the clock: place names such as "Los Angeles" need the room.
        case .worldClock: 76
        }
    }

    /// Whether this Mac can supply the widget's data at all. A desktop Mac has no battery to show.
    func isAvailable(in snapshot: SystemStatsSnapshot) -> Bool {
        switch self {
        case .battery: snapshot.battery != nil
        default: true
        }
    }
}

/// Decides which widgets fit beside the Dock.
///
/// Widgets are listed in priority order. When the Dock grows and space gets tight, widgets are
/// dropped from the end of the list first, so the ones the user ranked highest stay longest.
public enum DockWidgetLayout {
    /// Space between neighbouring widgets at the reference Dock size.
    static let referenceSpacing: CGFloat = 10
    /// Padding at each end of the strip, added to the Dock bar padding.
    static let referenceEndInset: CGFloat = 2

    public static func length(of kind: DockWidgetKind, metrics: DockPanelMetrics, edge: DockEdge = .bottom)
        -> CGFloat
    {
        (kind.referenceLength(edge: edge) * metrics.scale).rounded()
    }

    /// Total strip length for a set of widgets, including spacing and end padding.
    public static func length(for kinds: [DockWidgetKind], metrics: DockPanelMetrics, edge: DockEdge = .bottom)
        -> CGFloat
    {
        guard !kinds.isEmpty else { return 0 }
        let widgets = kinds.reduce(0) { $0 + self.length(of: $1, metrics: metrics, edge: edge) }
        let spacing = CGFloat(kinds.count - 1) * self.spacing(metrics: metrics)
        return widgets + spacing + self.endInset(metrics: metrics) * 2
    }

    /// The widgets that fit in `availableLength`, keeping priority order.
    public static func visible(
        _ kinds: [DockWidgetKind],
        availableLength: CGFloat,
        metrics: DockPanelMetrics,
        edge: DockEdge = .bottom)
        -> [DockWidgetKind]
    {
        var visible = kinds
        while !visible.isEmpty, self.length(for: visible, metrics: metrics, edge: edge) > availableLength {
            visible.removeLast()
        }
        return visible
    }

    static func spacing(metrics: DockPanelMetrics) -> CGFloat {
        (self.referenceSpacing * metrics.scale).rounded()
    }

    static func endInset(metrics: DockPanelMetrics) -> CGFloat {
        metrics.barPadding + self.referenceEndInset * metrics.scale
    }
}
