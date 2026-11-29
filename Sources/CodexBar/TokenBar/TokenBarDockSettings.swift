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

    /// Deletes the recorded capacity history and returns whether all of it is gone. Set by the coordinator that
    /// owns the recorder.
    @ObservationIgnored var clearCapacityHistoryHandler: (@MainActor () -> Bool)?

    @ObservationIgnored private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.preferences = DockPanelPreferences.load(from: defaults)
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
