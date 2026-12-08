import Foundation
import Observation
import TokenBarDock

/// The Dock panel choices shared by the Settings pane, the panels' context menu, and the coordinator
/// that applies them. Every change is saved straight to user defaults.
@MainActor
@Observable
final class TokenBarDockSettings {
    static let shared = TokenBarDockSettings()

    var preferences: DockPanelPreferences {
        didSet {
            guard self.preferences != oldValue else { return }
            self.preferences.save(to: self.defaults)
        }
    }

    /// Widgets on screen right now. Enabled widgets missing from this list are waiting for room.
    var visibleWidgets: [DockWidgetKind] = []

    /// Upgrade advice from recorded memory and disk history. Nil until the recorder has started.
    var capacityAdvice: CapacityAdvice?

    /// Token Bar is not trusted for Accessibility, so the panels cannot follow the Dock. Set by the coordinator.
    var needsAccessibility = false

    /// Asks the system again whether Token Bar is trusted. Set by the coordinator.
    @ObservationIgnored var recheckAccessibilityHandler: (@MainActor () -> Void)?

    /// Deletes the recorded capacity history and returns whether all of it is gone. Set by the coordinator that
    /// owns the recorder.
    @ObservationIgnored var clearCapacityHistoryHandler: (@MainActor () -> Bool)?

    /// Days of temperature history stored. Nil until the coordinator has published it.
    var temperatureDaysStored: Int?

    /// Deletes the recorded temperature history and returns whether all of it is gone. Set by the coordinator.
    @ObservationIgnored var clearTemperatureHistoryHandler: (@MainActor () -> Bool)?

    /// The usage panel's AGENTS section and the Agents menu. On by default when Orca is installed; saved only once
    /// the user changes it, so installing Orca later turns it on.
    var showsOrcaAgents: Bool {
        didSet {
            guard self.showsOrcaAgents != oldValue else { return }
            self.defaults.set(self.showsOrcaAgents, forKey: Self.showsOrcaAgentsKey)
        }
    }

    /// Lists agents whose last run failed or stopped, until the user has looked at them in Orca.
    var includesEndedOrcaAgents: Bool {
        didSet {
            guard self.includesEndedOrcaAgents != oldValue else { return }
            self.defaults.set(self.includesEndedOrcaAgents, forKey: Self.includesEndedOrcaAgentsKey)
        }
    }

    /// Changes the usage panel's colour while Orca agents need the user. On by default.
    var highlightsOrcaAttention: Bool {
        didSet {
            guard self.highlightsOrcaAttention != oldValue else { return }
            self.defaults.set(self.highlightsOrcaAttention, forKey: Self.highlightsOrcaAttentionKey)
        }
    }

    @ObservationIgnored private let defaults: UserDefaults

    static let showsOrcaAgentsKey = "tokenBarDockShowsOrcaAgents"
    static let includesEndedOrcaAgentsKey = "tokenBarDockIncludesEndedOrcaAgents"
    static let highlightsOrcaAttentionKey = "tokenBarDockHighlightsOrcaAttention"

    init(defaults: UserDefaults = .standard, isOrcaInstalled: () -> Bool = { OrcaActions.isInstalled }) {
        self.defaults = defaults
        // Settles a fresh install's widgets before the panels leave any trace that would make it look older.
        DockPanelPreferences.recordWidgetChoices(in: defaults)
        self.preferences = DockPanelPreferences.load(from: defaults)
        self.showsOrcaAgents = defaults.object(forKey: Self.showsOrcaAgentsKey) == nil
            ? isOrcaInstalled()
            : defaults.bool(forKey: Self.showsOrcaAgentsKey)
        self.includesEndedOrcaAgents = defaults.object(forKey: Self.includesEndedOrcaAgentsKey) == nil
            || defaults.bool(forKey: Self.includesEndedOrcaAgentsKey)
        self.highlightsOrcaAttention = defaults.object(forKey: Self.highlightsOrcaAttentionKey) == nil
            || defaults.bool(forKey: Self.highlightsOrcaAttentionKey)
    }

    /// Whether the clear action has anything to act on: a recorder to clear.
    var canClearCapacityHistory: Bool {
        self.clearCapacityHistoryHandler != nil
    }

    /// False when some of the history could not be deleted and was kept, or there is no recorder to clear.
    @discardableResult
    func clearCapacityHistory() -> Bool {
        self.clearCapacityHistoryHandler?() ?? false
    }

    /// Whether the clear action has anything to act on: a recorder to clear.
    var canClearTemperatureHistory: Bool {
        self.clearTemperatureHistoryHandler != nil
    }

    /// False when some of the history could not be deleted and was kept, or there is no recorder to clear.
    @discardableResult
    func clearTemperatureHistory() -> Bool {
        self.clearTemperatureHistoryHandler?() ?? false
    }

    func isEnabled(_ kind: DockWidgetKind) -> Bool {
        !self.preferences.hiddenWidgets.contains(kind)
    }

    func setEnabled(_ enabled: Bool, for kind: DockWidgetKind) {
        if enabled {
            self.preferences.hiddenWidgets.remove(kind)
        } else {
            self.preferences.hiddenWidgets.insert(kind)
        }
    }

    /// The world clock's zone. Identifiers this system cannot resolve are ignored.
    var worldClockTimeZoneIdentifier: String {
        get { self.preferences.worldClockTimeZoneIdentifier }
        set {
            guard DockWorldClock.isValid(newValue) else { return }
            self.preferences.worldClockTimeZoneIdentifier = newValue
        }
    }

    /// Moves a widget one step up (higher priority) or down the list.
    func move(_ kind: DockWidgetKind, by offset: Int) {
        var order = self.preferences.widgetOrder
        guard let index = order.firstIndex(of: kind) else { return }
        let target = index + offset
        guard order.indices.contains(target) else { return }
        order.swapAt(index, target)
        self.preferences.widgetOrder = order
    }

    func moveWidgets(fromOffsets source: IndexSet, toOffset destination: Int) {
        var order = self.preferences.widgetOrder
        let moving = source.map { order[$0] }
        // Count the removed rows that sat above the drop point before removing anything.
        let adjusted = destination - source.count(where: { $0 < destination })
        order.removeAll { moving.contains($0) }
        order.insert(contentsOf: moving, at: min(max(0, adjusted), order.count))
        self.preferences.widgetOrder = order
    }
}
