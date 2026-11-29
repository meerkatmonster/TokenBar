import AppKit
import CodexBarCore
import Observation
import TokenBarDock

/// Runs Token Bar's Dock panels: feeds them live usage and system stats, and routes their clicks.
///
/// Everything Dock-specific lives in the `TokenBarDock` module; this is the only place that knows
/// about both the panels and CodexBar's stores.
@MainActor
final class TokenBarDockCoordinator {
    private let store: UsageStore
    private let settings: SettingsStore
    private weak var statusController: StatusItemController?
    private let defaults: UserDefaults
    private let dockSettings: TokenBarDockSettings
    private let openSettings: @MainActor () -> Void

    private var preferences: DockPanelPreferences {
        self.dockSettings.preferences
    }

    private let usagePanel: DockPanelController
    /// The widget strip at the Dock's other end.
    private let statsPanel: DockPanelController
    private let statsMonitor = SystemStatsMonitor()
    private let calendarMonitor = DockCalendarMonitor()
    /// Records memory and disk history for upgrade advice, whether or not any panel is showing, unless the user
    /// has switched recording off. Save failures and permission repairs go to the app log.
    private let capacityRecorder = CapacityRecorder(trace: TokenBarDockCoordinator.logCapacityEvent)
    private var widgetVisibilityTimer: Timer?
    private var usageRefreshScheduled = false
    private var isStarted = false

    private static let hasRequestedAccessibilityKey = "tokenBarDockHasRequestedAccessibility"
    /// Off unless set: records each step of a panel click to `~/Library/Logs/Token Bar/dock-click-trace.log`.
    private static let clickTracingKey = "tokenBarDockClickTracing"
    private lazy var clickTraceLog = DockTraceLog()

    init(
        store: UsageStore,
        settings: SettingsStore,
        statusController: StatusItemController,
        defaults: UserDefaults = .standard,
        dockSettings: TokenBarDockSettings = .shared,
        openSettings: @escaping @MainActor () -> Void)
    {
        self.store = store
        self.settings = settings
        self.statusController = statusController
        self.defaults = defaults
        self.dockSettings = dockSettings
        self.openSettings = openSettings
        let preferences = dockSettings.preferences
        self.usagePanel = DockPanelController(content: .usage, configuration: preferences.usageConfiguration)
        self.statsPanel = DockPanelController(content: .widgets, configuration: preferences.widgetConfiguration)
    }

    func start() {
        guard !self.isStarted else { return }
        self.isStarted = true
        self.installClickTrace()

        self.usagePanel.onClick = { [weak self] in
            self?.presentUsageMenu()
        }
        self.usagePanel.onPlacementChanged = { [weak self] placement in
            self?.update { $0.usagePlacement = placement }
        }
        self.usagePanel.menuProvider = { [weak self] in
            self?.makeContextMenu()
        }

        self.statsPanel.onClick = { [weak self] in
            guard let self else { return }
            self.statsPanel.popUp(menu: self.makeWidgetsMenu())
        }
        self.statsPanel.menuProvider = { [weak self] in
            self?.makeContextMenu()
        }
        self.statsMonitor.onUpdate = { [weak self] snapshot in
            guard let self else { return }
            self.statsPanel.systemStatsHistory = self.statsMonitor.history
            self.statsPanel.systemStats = snapshot
            self.updateWidgetSampling()
        }

        self.calendarMonitor.onUpdate = { [weak self] snapshot in
            self?.statsPanel.calendar = snapshot
        }

        self.capacityRecorder.onUpdate = { [weak self] in
            self?.publishCapacityAdvice()
        }
        self.dockSettings.clearCapacityHistoryHandler = { [weak self] in
            self?.capacityRecorder.clear()
        }
        // `pkill`, `kill` and tools restarting the app send SIGTERM, which skips `applicationWillTerminate` and so
        // `stop()`; without this, readings since the last periodic save were lost.
        CapacityRecorder.saveOnTerminationSignal()
        // `observePreferences` starts the recorder when the preference allows it, then publishes the advice.

        self.refreshUsage()
        self.observePreferences()
        self.requestDockTrackingAccessOnce()
    }

    func stop() {
        self.isStarted = false
        self.usageRefreshScheduled = false
        DockClickTrace.sink = nil
        self.trackWidgetVisibility(false)
        self.statsMonitor.stop()
        self.calendarMonitor.stop()
        self.dockSettings.clearCapacityHistoryHandler = nil
        self.capacityRecorder.stop()
        self.usagePanel.hide()
        self.statsPanel.hide()
    }

    // MARK: - Preferences

    /// Changes made here, in Settings, or from the context menu all land in the shared settings
    /// object; observing it applies them in one place.
    private func update(_ change: (inout DockPanelPreferences) -> Void) {
        var updated = self.preferences
        change(&updated)
        self.dockSettings.preferences = updated
    }

    private func observePreferences() {
        withObservationTracking {
            _ = self.dockSettings.preferences
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.observePreferences()
            }
        }
        self.applyPreferences()
    }

    private func updateWidgetSampling() {
        let visible = self.statsPanel.isVisible ? self.statsPanel.visibleWidgetKinds : []
        if self.dockSettings.visibleWidgets != visible {
            self.dockSettings.visibleWidgets = visible
        }

        if !visible.isEmpty || self.needsInitialBatterySample(visible: visible) {
            self.statsMonitor.start()
        } else {
            self.statsMonitor.stop()
        }
    }

    /// The panel cannot lay out a battery widget until the first reading identifies a battery, so it is missing
    /// from `visible` until then. The strip drops widgets from the end of the priority list, so the battery is in
    /// line for a place only when every enabled widget ranked above it made it onto the strip; the panel's own
    /// layout, including any cap on its length, has already decided that.
    private func needsInitialBatterySample(visible: [DockWidgetKind]) -> Bool {
        guard self.statsPanel.isVisible, self.statsMonitor.snapshot.uptime == 0 else { return false }
        let kinds = self.statsPanel.configuration.widgetKinds
        guard let rank = kinds.firstIndex(of: .battery) else { return false }
        return kinds[..<rank].allSatisfy(visible.contains)
    }

    /// Checks the panel's cached layout even while sensor sampling is paused, so it can resume when the Dock shrinks.
    private func trackWidgetVisibility(_ enabled: Bool) {
        guard enabled != (self.widgetVisibilityTimer != nil) else { return }
        self.widgetVisibilityTimer?.invalidate()
        self.widgetVisibilityTimer = nil
        guard enabled else { return }
        let timer = Timer(timeInterval: 2, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.updateWidgetSampling()
            }
        }
        timer.tolerance = 0.5
        RunLoop.main.add(timer, forMode: .common)
        self.widgetVisibilityTimer = timer
    }

    private func applyPreferences() {
        self.usagePanel.configuration = self.preferences.usageConfiguration
        self.statsPanel.configuration = self.preferences.widgetConfiguration

        if self.preferences.showsUsagePanel {
            self.usagePanel.show()
        } else {
            self.usagePanel.hide()
        }

        let showsWidgets = self.preferences.showsSystemStatsPanel && !self.statsPanel.configuration.widgetKinds.isEmpty
        if showsWidgets {
            self.statsPanel.show()
        } else {
            self.statsPanel.hide()
        }
        self.trackWidgetVisibility(showsWidgets)
        self.updateCalendarMonitor()
        self.updateWidgetSampling()
        self.updateCapacityRecording()
    }

    /// Turning recording off stops sampling and keeps the stored history; only "Clear History…" removes it.
    private func updateCapacityRecording() {
        if self.preferences.recordsCapacityHistory {
            self.capacityRecorder.start()
        } else if self.capacityRecorder.isRecording {
            self.capacityRecorder.stop()
        }
        self.publishCapacityAdvice()
    }

    /// The calendar is only read while its widget is switched on. Turning it on is what asks for
    /// calendar access the first time.
    private func updateCalendarMonitor() {
        let wantsCalendar = self.preferences.showsSystemStatsPanel
            && self.preferences.enabledWidgets.contains(.calendar)
        guard wantsCalendar else {
            self.calendarMonitor.stop()
            return
        }
        self.calendarMonitor.start()
        self.statsPanel.calendar = self.calendarMonitor.snapshot
        if self.calendarMonitor.snapshot.access == .notDetermined {
            self.calendarMonitor.requestAccess()
        }
    }

    private static func logCapacityEvent(_ event: CapacityRecorderEvent) {
        let logger = CodexBarLog.logger("token-bar-capacity")
        if event.isFailure {
            logger.error(event.description)
        } else {
            logger.info(event.description)
        }
    }

    private func publishCapacityAdvice() {
        let advice = self.capacityRecorder.advice
        if self.dockSettings.capacityAdvice != advice {
            self.dockSettings.capacityAdvice = advice
        }
    }

    private func makeWidgetsMenu() -> NSMenu {
        let showsCalendar = self.preferences.enabledWidgets.contains(.calendar)
        return SystemStatsMenu.make(
            snapshot: self.statsMonitor.snapshot,
            calendar: showsCalendar ? self.calendarMonitor.snapshot : nil,
            requestCalendarAccess: { [weak self] in
                self?.calendarMonitor.requestAccess()
            },
            advice: self.capacityRecorder.advice,
            showCapacityDetails: { [weak self] in
                self?.openSettings()
            })
    }

    /// The setting is read on every step, so `defaults write … tokenBarDockClickTracing -bool true`
    /// takes effect on the next click without a relaunch.
    private func installClickTrace() {
        DockClickTrace.sink = { [weak self] message in
            guard let self, self.defaults.bool(forKey: Self.clickTracingKey) else { return }
            self.clickTraceLog.append(message())
        }
    }

    /// Following the Dock's ends as it grows and shrinks needs Accessibility access. Ask once;
    /// without it the panels park in the screen corners.
    private func requestDockTrackingAccessOnce() {
        guard !DockAccessibility.isTrusted, !self.defaults.bool(forKey: Self.hasRequestedAccessibilityKey) else {
            return
        }
        self.defaults.set(true, forKey: Self.hasRequestedAccessibilityKey)
        DockAccessibility.requestAccess()
    }

    // MARK: - Usage

    private func refreshUsage() {
        self.usageRefreshScheduled = false
        let snapshot = withObservationTracking {
            // The tokens cover store and settings changes the snapshot does not read directly.
            _ = self.store.menuObservationToken
            _ = self.store.iconObservationToken
            _ = self.settings.menuObservationToken
            return self.makeUsageSnapshot()
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleUsageRefresh()
            }
        }
        self.usagePanel.snapshot = snapshot
    }

    /// Coalesces bursts of store changes (a refresh touches many properties) into one redraw.
    private func scheduleUsageRefresh() {
        guard self.isStarted, !self.usageRefreshScheduled else { return }
        self.usageRefreshScheduled = true
        Task { @MainActor [weak self] in
            await Task.yield()
            // Stopped during the yield: drawing now would also re-arm observation for a stopped panel.
            guard let self, self.isStarted else { return }
            self.refreshUsage()
        }
    }

    private func makeUsageSnapshot() -> DockPanelSnapshot {
        typealias LabeledRow = (usage: DockProviderUsage, primaryLabel: String, secondaryLabel: String)
        let rows = self.store.enabledProvidersForDisplay().compactMap { instanceID -> LabeledRow? in
            // Only first-party providers have window metadata in this panel.
            guard let provider = instanceID.firstPartyProvider else { return nil }
            let snapshot = self.store.menuBarSnapshot(for: instanceID)
            let descriptor = ProviderDescriptorRegistry.descriptor(for: provider)
            let metadata = self.store.metadata(for: provider)
            let labels = snapshot.map { descriptor.presentation.rateWindowLabels(metadata: metadata, snapshot: $0) }
            let color = descriptor.branding.color
            let usage = DockProviderUsage(
                id: instanceID.rawValue,
                name: metadata.displayName,
                tint: NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1),
                icon: ProviderBrandIcon.image(for: provider),
                session: Self.window(from: snapshot?.primary),
                weekly: Self.window(from: snapshot?.secondary),
                isStale: self.store.isStale(provider: provider))
            return (usage, labels?.primary ?? metadata.sessionLabel, labels?.secondary ?? metadata.weeklyLabel)
        }
        return DockPanelSnapshot(
            providers: rows.map(\.usage),
            showsUsed: self.settings.usageBarsShowUsed,
            sessionTitle: Self.sharedWindowTitle(rows.map(\.primaryLabel), fallback: "Primary"),
            weeklyTitle: Self.sharedWindowTitle(rows.map(\.secondaryLabel), fallback: "Secondary"))
    }

    private static func sharedWindowTitle(_ labels: [String], fallback: String) -> String {
        guard let first = labels.first, labels.allSatisfy({ $0 == first }) else { return fallback }
        return first
    }

    private static func window(from rateWindow: RateWindow?) -> DockUsageWindow? {
        guard let measured = rateWindow?.measured else { return nil }
        return DockUsageWindow(percentLeft: measured.remainingPercent, resetsAt: measured.resetsAt)
    }

    /// Opens CodexBar's full usage menu above the panel, exactly as the menu bar icon would.
    private func presentUsageMenu() {
        DockClickTrace.log("presentUsageMenu statusController=\(self.statusController == nil ? "nil" : "set")")
        // The usage menu can be rebuilt in place while it is open (a refresh landing, for one). Should
        // that close a menu shown here with nothing from the user to explain it, show it again, once.
        for attempt in 0...Self.usageMenuReopenLimit {
            guard self.isStarted, let result = self.popUpUsageMenu() else { return }
            let reopen = attempt < Self.usageMenuReopenLimit
                && result.popUp.closedByRebuild(trackingCancelledByApp: result.cancelledByApp)
            DockClickTrace.log(
                "presentUsageMenu closed attempt=\(attempt) cancelledByApp=\(result.cancelledByApp) "
                    + "reopen=\(reopen)")
            guard reopen else { return }
        }
    }

    private static let usageMenuReopenLimit = 1

    /// Shows the usage menu above the panel until it closes. Nil when there was nothing to show.
    private func popUpUsageMenu() -> (popUp: DockMenuPopUpResult, cancelledByApp: Bool)? {
        guard let statusController = self.statusController,
              let menu = statusController.menuForDockPanel()
        else {
            DockClickTrace.log("presentUsageMenu no menu; nothing shown")
            return nil
        }
        // Never pop up an empty menu: it is measured as a 16 x 10 sliver and placed far from the panel.
        // The menu bar icon fills the menu through its own open callbacks, so fall back to it.
        guard menu.numberOfItems > 0 else {
            let opened = statusController.openMenuBarMenuForDockPanel()
            DockClickTrace.log("presentUsageMenu empty menu; menuBarFallback=\(opened ? "opened" : "unavailable")")
            return nil
        }
        var cancelledByApp = false
        statusController.observeDockPanelMenuCancellation(menu) {
            cancelledByApp = true
            DockClickTrace.log("popUp.cancelTracking callers=\(DockClickTrace.callers())")
        }
        let result = self.usagePanel.popUp(menu: menu)
        statusController.observeDockPanelMenuCancellation(menu, nil)
        return (result, cancelledByApp)
    }

    // MARK: - Menus

    private func makeContextMenu() -> NSMenu {
        let menu = NSMenu()
        let preferences = self.preferences

        menu.addItem(DockMenuItem(title: "Refresh Now") { [weak self] in
            self?.statusController?.refreshNow()
        })
        menu.addItem(DockMenuItem(title: "Settings…") { [weak self] in
            self?.openSettings()
        })
        menu.addItem(.separator())

        menu.addItem(DockMenuItem(title: "Show Widgets", isOn: preferences.showsSystemStatsPanel) { [weak self] in
            self?.update { $0.showsSystemStatsPanel.toggle() }
        })
        let widgets = NSMenuItem(title: "Widgets", action: nil, keyEquivalent: "")
        widgets.submenu = NSMenu()
        for kind in preferences.widgetOrder {
            widgets.submenu?.addItem(DockMenuItem(
                title: kind.title,
                isOn: !preferences.hiddenWidgets.contains(kind))
            { [weak self] in
                self?.dockSettings.setEnabled(preferences.hiddenWidgets.contains(kind), for: kind)
            })
        }
        widgets.submenu?.addItem(.separator())
        widgets.submenu?.addItem(DockMenuItem(title: "Reorder in Settings…") { [weak self] in
            self?.openSettings()
        })
        menu.addItem(widgets)
        menu.addItem(DockMenuItem(
            title: "Show Over Full-Screen Apps",
            isOn: preferences.showsOverFullScreenApps)
        { [weak self] in
            self?.update { $0.showsOverFullScreenApps.toggle() }
        })

        let width = NSMenuItem(title: "Usage Width", action: nil, keyEquivalent: "")
        width.submenu = NSMenu()
        for tiles in DockPanelConfiguration.widthRange {
            width.submenu?.addItem(DockMenuItem(
                title: "\(tiles) Dock Icons",
                isOn: preferences.usageWidthInTiles == tiles)
            { [weak self] in
                self?.update { $0.usageWidthInTiles = tiles }
            })
        }
        menu.addItem(width)

        let side = NSMenuItem(title: "Usage Side", action: nil, keyEquivalent: "")
        side.submenu = NSMenu()
        side.submenu?.addItem(DockMenuItem(
            title: "After the Dock",
            isOn: preferences.usagePlacement == .dockTrailing)
        { [weak self] in
            self?.update { $0.usagePlacement = .dockTrailing }
        })
        side.submenu?.addItem(DockMenuItem(
            title: "Before the Dock",
            isOn: preferences.usagePlacement == .dockLeading)
        { [weak self] in
            self?.update { $0.usagePlacement = .dockLeading }
        })
        menu.addItem(side)

        let crowded = NSMenuItem(title: "When the Dock Is Crowded", action: nil, keyEquivalent: "")
        crowded.submenu = NSMenu()
        crowded.submenu?.addItem(DockMenuItem(title: "Shrink to Fit", isOn: preferences.shrinksWhenCrowded) { [weak self] in
            self?.update { $0.shrinksWhenCrowded = true }
        })
        crowded.submenu?.addItem(DockMenuItem(
            title: "Keep Size and Float Above the Dock",
            isOn: !preferences.shrinksWhenCrowded)
        { [weak self] in
            self?.update { $0.shrinksWhenCrowded = false }
        })
        menu.addItem(crowded)

        let size = NSMenuItem(title: "Size", action: nil, keyEquivalent: "")
        size.submenu = NSMenu()
        size.submenu?.addItem(DockMenuItem(title: "Readable", isOn: !preferences.matchesDockSize) { [weak self] in
            self?.update { $0.matchesDockSize = false }
        })
        size.submenu?.addItem(DockMenuItem(title: "Match Dock Size", isOn: preferences.matchesDockSize) { [weak self] in
            self?.update { $0.matchesDockSize = true }
        })
        menu.addItem(size)

        let style = NSMenuItem(title: "Style", action: nil, keyEquivalent: "")
        style.submenu = NSMenu()
        for option in DockPanelStyle.allCases {
            let title = switch option {
            case .glass: "Glass"
            case .dark: "Solid Dark"
            }
            style.submenu?.addItem(DockMenuItem(title: title, isOn: preferences.style == option) { [weak self] in
                self?.update { $0.style = option }
            })
        }
        menu.addItem(style)

        if !DockAccessibility.isTrusted {
            menu.addItem(.separator())
            menu.addItem(DockMenuItem(title: "Allow Following the Dock…") {
                DockAccessibility.requestAccess()
            })
        }

        menu.addItem(.separator())
        menu.addItem(DockMenuItem(title: "Quit Token Bar") { [weak self] in
            self?.statusController?.quit()
        })
        return menu
    }
}
