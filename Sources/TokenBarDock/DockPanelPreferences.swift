import AppKit

/// The user's Dock panel choices, persisted in user defaults.
public struct DockPanelPreferences: Equatable, Sendable {
    public var showsUsagePanel: Bool
    /// The widget strip at the Dock's other end.
    public var showsSystemStatsPanel: Bool
    /// Every widget, in priority order. The first entries are kept longest when the Dock is crowded.
    public var widgetOrder: [DockWidgetKind]
    /// Widgets the user has switched off.
    public var hiddenWidgets: Set<DockWidgetKind>
    /// Preferred width of the usage panel, in Dock icons.
    public var usageWidthInTiles: Int
    /// Where the usage panel parks. The system stats panel takes the Dock's other end.
    public var usagePlacement: DockPanelPlacement
    public var style: DockPanelStyle
    public var showsOverFullScreenApps: Bool
    public var shrinksWhenCrowded: Bool
    /// Follow the Dock's icon size exactly, even when the Dock is set very small.
    public var matchesDockSize: Bool
    /// The zone the world clock widget follows, as a `TimeZone` identifier.
    public var worldClockTimeZoneIdentifier: String
    /// Sample memory and disk use for the "Is this Mac enough?" advice. Turning it off keeps the stored history.
    public var recordsCapacityHistory: Bool
    /// Keep each day's peak temperature from the temperature widget's readings. Turning it off keeps what is stored.
    public var recordsTemperatureHistory: Bool

    public init(
        showsUsagePanel: Bool = true,
        showsSystemStatsPanel: Bool = true,
        usageWidthInTiles: Int = 2,
        usagePlacement: DockPanelPlacement = .dockTrailing,
        style: DockPanelStyle = .glass,
        showsOverFullScreenApps: Bool = false,
        shrinksWhenCrowded: Bool = true,
        matchesDockSize: Bool = false,
        widgetOrder: [DockWidgetKind] = DockWidgetKind.defaultOrder,
        hiddenWidgets: Set<DockWidgetKind> = DockWidgetKind.hiddenByDefault.union(DockWidgetKind.offOnFreshInstall),
        worldClockTimeZoneIdentifier: String = DockWorldClock.defaultTimeZoneIdentifier,
        recordsCapacityHistory: Bool = true,
        recordsTemperatureHistory: Bool = true)
    {
        self.showsUsagePanel = showsUsagePanel
        self.showsSystemStatsPanel = showsSystemStatsPanel
        self.usageWidthInTiles = usageWidthInTiles
        self.usagePlacement = usagePlacement
        self.style = style
        self.showsOverFullScreenApps = showsOverFullScreenApps
        self.shrinksWhenCrowded = shrinksWhenCrowded
        self.matchesDockSize = matchesDockSize
        self.widgetOrder = Self.completeOrder(widgetOrder)
        self.hiddenWidgets = hiddenWidgets
        self.worldClockTimeZoneIdentifier = worldClockTimeZoneIdentifier
        self.recordsCapacityHistory = recordsCapacityHistory
        self.recordsTemperatureHistory = recordsTemperatureHistory
    }

    /// The switched-on widgets in priority order.
    public var enabledWidgets: [DockWidgetKind] {
        self.widgetOrder.filter { !self.hiddenWidgets.contains($0) }
    }

    /// Whether the CPU temperature is read and shown: the temperature widget's switch.
    public var showsTemperature: Bool {
        get { !self.hiddenWidgets.contains(.temperature) }
        set {
            if newValue {
                self.hiddenWidgets.remove(.temperature)
            } else {
                self.hiddenWidgets.insert(.temperature)
            }
        }
    }

    /// Removes duplicates and appends any widget missing from a stored order, so a widget introduced
    /// in a later version appears instead of vanishing. It joins at the lowest priority: the user's
    /// own ranking is never reshuffled on their behalf.
    static func completeOrder(_ order: [DockWidgetKind]) -> [DockWidgetKind] {
        var seen = Set<DockWidgetKind>()
        let unique = order.filter { seen.insert($0).inserted }
        return unique + DockWidgetKind.defaultOrder.filter { !seen.contains($0) }
    }

    private enum Key {
        static let showsUsagePanel = "tokenBarDockShowsUsagePanel"
        static let showsSystemStatsPanel = "tokenBarDockShowsSystemStatsPanel"
        static let usageWidthInTiles = "tokenBarDockUsageWidthInTiles"
        static let usagePlacement = "tokenBarDockUsagePlacement"
        static let style = "tokenBarDockStyle"
        static let showsOverFullScreenApps = "tokenBarDockShowsOverFullScreenApps"
        static let shrinksWhenCrowded = "tokenBarDockShrinksWhenCrowded"
        static let matchesDockSize = "tokenBarDockMatchesDockSize"
        static let widgetOrder = "tokenBarDockWidgetOrder"
        static let hiddenWidgets = "tokenBarDockHiddenWidgets"
        static let worldClockTimeZone = "tokenBarDockWorldClockTimeZone"
        static let recordsCapacityHistory = "tokenBarDockRecordsCapacityHistory"
        static let recordsTemperatureHistory = "tokenBarDockRecordsTemperatureHistory"
    }

    public static func load(from defaults: UserDefaults = .standard) -> DockPanelPreferences {
        var preferences = DockPanelPreferences()
        func bool(_ key: String, default fallback: Bool) -> Bool {
            defaults.object(forKey: key) == nil ? fallback : defaults.bool(forKey: key)
        }
        preferences.showsUsagePanel = bool(Key.showsUsagePanel, default: preferences.showsUsagePanel)
        preferences.showsSystemStatsPanel = bool(
            Key.showsSystemStatsPanel,
            default: preferences.showsSystemStatsPanel)
        preferences.showsOverFullScreenApps = bool(
            Key.showsOverFullScreenApps,
            default: preferences.showsOverFullScreenApps)
        preferences.shrinksWhenCrowded = bool(Key.shrinksWhenCrowded, default: preferences.shrinksWhenCrowded)
        preferences.matchesDockSize = bool(Key.matchesDockSize, default: preferences.matchesDockSize)
        preferences.recordsCapacityHistory = bool(
            Key.recordsCapacityHistory,
            default: preferences.recordsCapacityHistory)
        preferences.recordsTemperatureHistory = bool(
            Key.recordsTemperatureHistory,
            default: preferences.recordsTemperatureHistory)
        if defaults.object(forKey: Key.usageWidthInTiles) != nil {
            let range = DockPanelConfiguration.widthRange
            preferences.usageWidthInTiles = min(
                range.upperBound,
                max(range.lowerBound, defaults.integer(forKey: Key.usageWidthInTiles)))
        }
        if let stored = defaults.string(forKey: Key.usagePlacement),
           let placement = DockPanelPlacement(storageValue: stored)
        {
            preferences.usagePlacement = placement
        }
        if let stored = defaults.string(forKey: Key.style), let style = DockPanelStyle(rawValue: stored) {
            preferences.style = style
        }
        // An install that never saved its widget choices has been showing the ones now off for fresh installs.
        if defaults.object(forKey: Key.widgetOrder) == nil, defaults.object(forKey: Key.hiddenWidgets) == nil,
           self.ranBefore(defaults)
        {
            preferences.hiddenWidgets.subtract(DockWidgetKind.offOnFreshInstall)
        }
        // Widgets the stored order already knew about. The rest are new since that order was saved.
        var storedKinds = Set<DockWidgetKind>()
        if let stored = defaults.stringArray(forKey: Key.widgetOrder) {
            let kinds = stored.compactMap(DockWidgetKind.init(rawValue:))
            storedKinds = Set(kinds)
            preferences.widgetOrder = Self.completeOrder(kinds)
        }
        if let stored = defaults.stringArray(forKey: Key.hiddenWidgets) {
            preferences.hiddenWidgets = Set(stored.compactMap(DockWidgetKind.init(rawValue:)))
        }
        // A stored hidden list predates any widget it does not mention. Off-by-default widgets the
        // user has never seen stay off until they turn them on.
        preferences.hiddenWidgets.formUnion(DockWidgetKind.hiddenByDefault.subtracting(storedKinds))
        if let stored = defaults.string(forKey: Key.worldClockTimeZone), DockWorldClock.isValid(stored) {
            preferences.worldClockTimeZoneIdentifier = stored
        }
        return preferences
    }

    /// Every earlier launch of the panels recorded Accessibility trust; the first builds, only when they asked for
    /// it, which a first launch did.
    private static func ranBefore(_ defaults: UserDefaults) -> Bool {
        defaults.object(forKey: DockAccessibilityRecord.hasAskedKey) != nil
    }

    /// Writes down the widgets this install starts with, once. Call it before the panels first run: after that,
    /// a fresh install and an older one look alike.
    public static func recordWidgetChoices(in defaults: UserDefaults = .standard) {
        guard defaults.object(forKey: Key.widgetOrder) == nil else { return }
        let preferences = self.load(from: defaults)
        defaults.set(preferences.widgetOrder.map(\.rawValue), forKey: Key.widgetOrder)
        defaults.set(preferences.hiddenWidgets.map(\.rawValue).sorted(), forKey: Key.hiddenWidgets)
    }

    public func save(to defaults: UserDefaults = .standard) {
        defaults.set(self.showsUsagePanel, forKey: Key.showsUsagePanel)
        defaults.set(self.showsSystemStatsPanel, forKey: Key.showsSystemStatsPanel)
        defaults.set(self.usageWidthInTiles, forKey: Key.usageWidthInTiles)
        defaults.set(self.usagePlacement.storageValue, forKey: Key.usagePlacement)
        defaults.set(self.style.rawValue, forKey: Key.style)
        defaults.set(self.showsOverFullScreenApps, forKey: Key.showsOverFullScreenApps)
        defaults.set(self.shrinksWhenCrowded, forKey: Key.shrinksWhenCrowded)
        defaults.set(self.matchesDockSize, forKey: Key.matchesDockSize)
        defaults.set(self.widgetOrder.map(\.rawValue), forKey: Key.widgetOrder)
        defaults.set(self.hiddenWidgets.map(\.rawValue).sorted(), forKey: Key.hiddenWidgets)
        defaults.set(self.worldClockTimeZoneIdentifier, forKey: Key.worldClockTimeZone)
        defaults.set(self.recordsCapacityHistory, forKey: Key.recordsCapacityHistory)
        defaults.set(self.recordsTemperatureHistory, forKey: Key.recordsTemperatureHistory)
    }

    /// The end of the Dock opposite the usage panel.
    public var systemStatsPlacement: DockPanelPlacement {
        self.usagePlacement == .dockLeading ? .dockTrailing : .dockLeading
    }

    private var minimumTileSize: CGFloat {
        self.matchesDockSize ? 0 : DockPanelConfiguration.readableTileSize
    }

    public var usageConfiguration: DockPanelConfiguration {
        DockPanelConfiguration(
            widthInTiles: self.usageWidthInTiles,
            placement: self.usagePlacement,
            style: self.style,
            showsOverFullScreenApps: self.showsOverFullScreenApps,
            // With both panels up, each keeps to its own end of the Dock.
            allowsAlternateEnd: !self.showsSystemStatsPanel,
            shrinksWhenCrowded: self.shrinksWhenCrowded,
            minimumTileSize: self.minimumTileSize)
    }

    public var widgetConfiguration: DockPanelConfiguration {
        DockPanelConfiguration(
            placement: self.systemStatsPlacement,
            style: self.style,
            showsOverFullScreenApps: self.showsOverFullScreenApps,
            // The strip never jumps ends: it drops widgets instead.
            allowsAlternateEnd: false,
            shrinksWhenCrowded: self.shrinksWhenCrowded,
            minimumTileSize: self.minimumTileSize,
            widgetKinds: self.enabledWidgets,
            worldClockTimeZoneIdentifier: self.worldClockTimeZoneIdentifier)
    }
}

/// A menu item that runs a closure, for menus built in code.
@MainActor
public final class DockMenuItem: NSMenuItem {
    private let handler: @MainActor () -> Void

    public init(title: String, isOn: Bool = false, handler: @escaping @MainActor () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(self.runHandler), keyEquivalent: "")
        self.target = self
        self.state = isOn ? .on : .off
    }

    @available(*, unavailable)
    public required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func runHandler() {
        self.handler()
    }
}
