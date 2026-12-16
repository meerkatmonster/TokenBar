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
    /// Pauses widget sampling while the displays sleep, the screen is locked, or the session is switched away.
    private let activity = SystemActivityMonitor()
    /// The widget menu while it is open, so late readings and calendar changes can reach it.
    private var widgetsMenu: NSMenu?
    /// Whether the calendar widget was on at the last preferences pass; nil before the first.
    private var calendarWasEnabled: Bool?
    /// Records memory and disk history for upgrade advice, whether or not any panel is showing, unless the user
    /// has switched recording off. Save failures and permission repairs go to the app log.
    private let capacityRecorder = CapacityRecorder(trace: TokenBarDockCoordinator.logCapacityEvent)
    /// Keeps each day's peak temperature from the readings the widgets already take, unless the user has switched
    /// recording off.
    private let temperatureRecorder = TemperatureRecorder(trace: TokenBarDockCoordinator.logTemperatureEvent)
    private var widgetVisibilityTimer: Timer?
    /// Orca agent activity and Pause All Agents, shown in the usage panel's AGENTS section.
    private lazy var agents = self.makeAgentsController()
    private var usageRefreshScheduled = false
    private var isStarted = false
    /// Whether Token Bar may use Accessibility to follow the Dock, and when to ask for it.
    private let accessibility: DockAccessibilityMonitor
    /// Off unless set: records each step of a panel click to `~/Library/Logs/Best Dock Energy/dock-click-trace.log`.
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
        self.accessibility = DockAccessibilityMonitor(defaults: defaults)
        let preferences = dockSettings.preferences
        self.usagePanel = DockPanelController(content: .usage, configuration: preferences.usageConfiguration)
        self.statsPanel = DockPanelController(content: .widgets, configuration: preferences.widgetConfiguration)
    }

    func start() {
        guard !self.isStarted else { return }
        self.isStarted = true
        self.installClickTrace()
        // Lets the panels read the Dock through a helper when the Dock refuses this process.
        TokenBarDockReaderHelper.enable()
        // The Orca agents UI lives in TokenBarDock; its words come from the app's string tables.
        DockAgentsText.install(lookup: { L($0) }, locale: { codexBarLocalizedResourceLocale() })

        self.usagePanel.onClick = { [weak self] in
            // Read now, while the click is still the app's current event: it says which provider's row was hit.
            self?.presentUsageMenu(clickedRow: DockUsageClick.providerID(for: NSApp.currentEvent))
        }
        self.usagePanel.onPlacementChanged = { [weak self] placement in
            self?.update { $0.usagePlacement = placement }
        }
        self.usagePanel.menuProvider = { [weak self] in
            self?.makeContextMenu(for: .usage)
        }

        self.statsPanel.onClick = { [weak self] in
            self?.presentWidgetsMenu()
        }
        self.statsPanel.menuProvider = { [weak self] in
            self?.makeContextMenu(for: .widgets)
        }
        self.statsMonitor.onUpdate = { [weak self] snapshot in
            guard let self else { return }
            self.statsPanel.systemStatsHistory = self.statsMonitor.history
            self.recordTemperature(snapshot)
            self.statsPanel.systemStats = snapshot
            self.updateWidgetSampling()
        }

        self.calendarMonitor.onUpdate = { [weak self] snapshot in
            guard let self else { return }
            self.statsPanel.calendar = snapshot
            if let menu = self.widgetsMenu {
                SystemStatsMenu.update(
                    menu,
                    calendar: self.menuShowsCalendar ? snapshot : nil,
                    requestAccess: { [weak self] in
                        self?.requestCalendarAccess()
                    })
            }
        }
        self.activity.onChange = { [weak self] _ in
            guard let self else { return }
            self.trackWidgetVisibility(self.showsWidgets && self.activity.isActive)
            self.updateWidgetSampling()
        }

        self.capacityRecorder.onUpdate = { [weak self] in
            self?.publishCapacityAdvice()
        }
        self.dockSettings.clearCapacityHistoryHandler = { [weak self] in
            self?.capacityRecorder.clear() ?? false
        }
        self.dockSettings.clearTemperatureHistoryHandler = { [weak self] in
            self?.clearTemperatureHistory() ?? false
        }
        // `pkill`, `kill` and tools restarting the app send SIGTERM, which skips `applicationWillTerminate` and so
        // `stop()`; without this, readings since the last periodic save were lost.
        CapacityRecorder.saveOnTerminationSignal()
        // `observePreferences` starts the recorder when the preference allows it, then publishes the advice.

        self.usagePanel.onAgentsClick = { [weak self] target in self?.agents.handleClick(target) }
        self.usagePanel.onAgentsHover = { [weak self] in self?.agents.pointerEnteredSection() }
        self.agents.start()

        self.refreshUsage()
        self.observePreferences()
        self.followAccessibility()
    }

    func stop() {
        self.isStarted = false
        self.usageRefreshScheduled = false
        DockClickTrace.sink = nil
        self.activity.onChange = nil
        self.trackWidgetVisibility(false)
        self.statsMonitor.stop()
        self.calendarMonitor.stop()
        self.dockSettings.clearCapacityHistoryHandler = nil
        self.dockSettings.clearTemperatureHistoryHandler = nil
        self.temperatureRecorder.stop()
        self.dockSettings.recheckAccessibilityHandler = nil
        self.dockSettings.needsAccessibility = false
        self.accessibility.stop()
        self.capacityRecorder.stop()
        self.agents.stop()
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
            _ = self.dockSettings.showsOrcaAgents
            _ = self.dockSettings.includesEndedOrcaAgents
            _ = self.dockSettings.highlightsOrcaAttention
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                guard let self, self.isStarted else { return }
                self.observePreferences()
            }
        }
        self.applyPreferences()
    }

    /// Reads only what the widgets on screen need, and nothing while nobody can see them: the panel is hidden,
    /// kept off a full-screen Space, or the displays sleep or are locked. The widget menu takes its own readings
    /// when it opens.
    private func updateWidgetSampling() {
        let visible = self.statsPanel.isVisible ? self.statsPanel.visibleWidgetKinds : []
        if self.dockSettings.visibleWidgets != visible {
            self.dockSettings.visibleWidgets = visible
        }

        let isSeen = self.statsPanel.isVisible && self.activity.isActive && !self.statsPanel.isOccluded
        let sources = isSeen
            ? SystemStatsSources.needed(enabled: self.statsPanel.configuration.widgetKinds, visible: visible)
            : []
        self.statsMonitor.sources = sources
        if sources.isEmpty {
            self.statsMonitor.stop()
        } else {
            self.statsMonitor.start()
        }
        // The temperature widget is off screen, or nobody can see it: what comes next starts a new run.
        if !sources.contains(.temperature) {
            self.temperatureRecorder.markGap()
        }
        self.updateCalendarMonitor(reads: isSeen && visible.contains(.calendar))
    }

    private var showsWidgets: Bool {
        self.preferences.showsSystemStatsPanel && !self.statsPanel.configuration.widgetKinds.isEmpty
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
        self.usagePanel.highlightsAttention = self.dockSettings.highlightsOrcaAttention
        self.statsPanel.configuration = self.preferences.widgetConfiguration
        self.statsMonitor.readsTemperature = self.preferences.showsTemperature

        if self.preferences.showsUsagePanel {
            self.usagePanel.show()
        } else {
            self.usagePanel.hide()
        }

        if self.showsWidgets {
            self.statsPanel.show()
        } else {
            self.statsPanel.hide()
        }
        self.accessibility.panelsShowing = self.usagePanel.isVisible || self.statsPanel.isVisible
        self.trackWidgetVisibility(self.showsWidgets && self.activity.isActive)
        self.updateWidgetSampling()
        self.askForCalendarAccessWhenTurnedOn()
        self.updateCapacityRecording()
        self.updateTemperatureRecording()
        self.agents.settingsChanged()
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

    // MARK: - Temperature history

    /// Turning recording off writes what is unsaved and keeps the stored days; only "Clear History…" removes them.
    private func updateTemperatureRecording() {
        if self.preferences.recordsTemperatureHistory {
            self.temperatureRecorder.start()
        } else if self.temperatureRecorder.isRecording {
            self.temperatureRecorder.stop()
        }
        self.publishTemperatureHistory()
    }

    /// Records a reading the monitor took. It reads the temperature only while the widget can be seen.
    private func recordTemperature(_ snapshot: SystemStatsSnapshot) {
        guard snapshot.sampledSources.contains(.temperature) else { return }
        self.temperatureRecorder.record(snapshot.temperature, uptime: snapshot.uptime)
        self.publishTemperatureHistory()
    }

    private func publishTemperatureHistory() {
        self.statsPanel.temperatureOverview = self.temperatureRecorder.overview
        let days = self.temperatureRecorder.history.days.count
        if self.dockSettings.temperatureDaysStored != days {
            self.dockSettings.temperatureDaysStored = days
        }
    }

    private func clearTemperatureHistory() -> Bool {
        let cleared = self.temperatureRecorder.clear()
        self.publishTemperatureHistory()
        return cleared
    }

    /// The calendar is read only while its widget is on screen.
    private func updateCalendarMonitor(reads: Bool) {
        guard reads else {
            self.calendarMonitor.stop()
            return
        }
        guard !self.calendarMonitor.isRunning else { return }
        self.calendarMonitor.start()
        self.statsPanel.calendar = self.calendarMonitor.snapshot
    }

    /// Asks for calendar access when the user turns the calendar widget on. A fresh install has it on by default,
    /// so launching never asks: the widget offers "Allow access" and the widget menu asks when chosen.
    private func askForCalendarAccessWhenTurnedOn() {
        let isEnabled = self.preferences.showsSystemStatsPanel && self.preferences.enabledWidgets.contains(.calendar)
        defer { self.calendarWasEnabled = isEnabled }
        guard isEnabled, self.calendarWasEnabled == false else { return }
        self.calendarMonitor.requestAccess()
    }

    private var menuShowsCalendar: Bool {
        self.statsPanel.isVisible && self.statsPanel.visibleWidgetKinds.contains(.calendar)
    }

    private func requestCalendarAccess() {
        self.calendarMonitor.requestAccess()
    }

    private static func logTemperatureEvent(_ event: TemperatureRecorderEvent) {
        let logger = CodexBarLog.logger("token-bar-temperature")
        if event.isFailure {
            logger.error(event.description)
        } else {
            logger.info(event.description)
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

    /// The Orca feed's state each time it changes: status, complete or partial, held over, source and error. It
    /// never carries names, IDs, the token or any text, so it is safe to log.
    private static func logOrcaFeed(_ state: OrcaAgentMonitor.FeedState) {
        let logger = CodexBarLog.logger("token-bar-orca-feed")
        if state.failure != nil || state.gap != nil || state.isHeldOver {
            logger.warning(state.description)
        } else {
            logger.info(state.description)
        }
    }

    private func publishCapacityAdvice() {
        let advice = self.capacityRecorder.advice
        if self.dockSettings.capacityAdvice != advice {
            self.dockSettings.capacityAdvice = advice
        }
    }

    /// Opens the widget menu with what is known, then fills in a full reading and the busiest processes as they
    /// arrive, all off the main thread.
    private func presentWidgetsMenu() {
        let menu = SystemStatsMenu.make(
            snapshot: self.statsMonitor.snapshot,
            calendar: self.menuShowsCalendar ? self.calendarMonitor.snapshot : nil,
            requestCalendarAccess: { [weak self] in
                self?.requestCalendarAccess()
            },
            advice: self.capacityRecorder.advice,
            showCapacityDetails: { [weak self] in
                self?.openSettings()
            },
            temperature: self.temperatureRecorder.overview,
            showsTemperature: self.preferences.showsTemperature)
        self.widgetsMenu = menu
        defer { self.widgetsMenu = nil }
        self.statsMonitor.sampleForMenu { [weak self, weak menu] snapshot in
            guard let self, let menu, self.widgetsMenu === menu else { return }
            // The menu reads every sensor; it counts only while the strip is showing the temperature too, so the
            // menu never shows a reading hotter than the peak below it for a widget that is on screen.
            if self.statsMonitor.sources.contains(.temperature) {
                self.recordTemperature(snapshot)
            }
            SystemStatsMenu.update(
                menu,
                snapshot: snapshot,
                temperature: self.temperatureRecorder.overview,
                showsTemperature: self.preferences.showsTemperature)
        }
        self.statsPanel.popUp(menu: menu)
    }

    /// The setting is read on every step, so `defaults write … tokenBarDockClickTracing -bool true`
    /// takes effect on the next click without a relaunch.
    private func installClickTrace() {
        DockClickTrace.sink = { [weak self] message in
            guard let self, self.defaults.bool(forKey: Self.clickTracingKey) else { return }
            self.clickTraceLog.append(message())
        }
    }

    /// Following the Dock's ends as it grows and shrinks needs Accessibility access; without it the panels park in
    /// the screen corners. Asks once per signature, and says so in the panels, their menus and Settings meanwhile.
    private func followAccessibility() {
        self.accessibility.onChange = { [weak self] isTrusted in
            self?.applyAccessibility(isTrusted: isTrusted)
        }
        self.dockSettings.recheckAccessibilityHandler = { [weak self] in
            self?.accessibility.check()
        }
        // A Dock reading that disappears can mean the permission was just taken away.
        self.usagePanel.onDockChanged = { [weak self] in self?.accessibility.check() }
        self.statsPanel.onDockChanged = { [weak self] in self?.accessibility.check() }
        self.accessibility.start()
    }

    private func applyAccessibility(isTrusted: Bool) {
        self.usagePanel.needsAccessibility = !isTrusted
        self.statsPanel.needsAccessibility = !isTrusted
        self.dockSettings.needsAccessibility = !isTrusted
        // Read the Dock now rather than at the next poll, so the panels snap to it.
        if isTrusted, self.usagePanel.isVisible || self.statsPanel.isVisible {
            DockGeometryMonitor.shared.refresh()
        }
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
        let rows = self.store.enabledProvidersForDisplay().compactMap { instanceID -> TokenBarUsageRow? in
            // Only first-party providers have window metadata in this panel.
            guard let provider = instanceID.firstPartyProvider else { return nil }
            let snapshot = self.store.menuBarSnapshot(for: instanceID)
            let descriptor = ProviderDescriptorRegistry.descriptor(for: provider)
            let metadata = self.store.metadata(for: provider)
            let labels = snapshot.map { descriptor.presentation.rateWindowLabels(metadata: metadata, snapshot: $0) }
            let color = descriptor.branding.color
            return TokenBarUsageRow(
                id: instanceID.rawValue,
                name: metadata.displayName,
                tint: NSColor(srgbRed: color.red, green: color.green, blue: color.blue, alpha: 1),
                icon: ProviderBrandIcon.image(for: provider),
                snapshot: snapshot,
                isStale: self.store.isStale(provider: provider),
                sessionLabel: labels?.primary ?? metadata.sessionLabel,
                weeklyLabel: labels?.secondary ?? metadata.weeklyLabel)
        }
        return TokenBarUsageRow.panelSnapshot(
            rows,
            showsUsed: self.settings.usageBarsShowUsed,
            agents: self.agents.summary)
    }

    /// Opens CodexBar's full usage menu above the panel, exactly as the menu bar icon would.
    private func presentUsageMenu(clickedRow: String?) {
        DockClickTrace.log(
            "presentUsageMenu statusController=\(self.statusController == nil ? "nil" : "set") "
                + "row=\(clickedRow ?? "none")")
        let clicked = clickedRow.flatMap(UsageProvider.init(rawValue:))
        // The usage menu can be rebuilt in place while it is open (a refresh landing, for one). Should
        // that close a menu shown here with nothing from the user to explain it, show it again, once.
        for attempt in 0...Self.usageMenuReopenLimit {
            guard self.isStarted, let result = self.popUpUsageMenu(for: clicked) else { return }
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
    private func popUpUsageMenu(for clicked: UsageProvider?) -> (popUp: DockMenuPopUpResult, cancelledByApp: Bool)? {
        guard let statusController = self.statusController,
              let menu = statusController.menuForDockPanel(for: clicked)
        else {
            DockClickTrace.log("presentUsageMenu no menu; nothing shown")
            return nil
        }
        // Never pop up an empty menu: it is measured as a 16 x 10 sliver and placed far from the panel.
        // The menu bar icon fills the menu through its own open callbacks, so fall back to it.
        guard menu.numberOfItems > 0 else {
            let opened = statusController.openMenuBarMenuForDockPanel(for: clicked)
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

    // MARK: - Orca agents

    /// `CapacityRecorder.saveOnTerminationSignal()` in `start()` also saves the agent peak record on SIGTERM.
    private func makeAgentsController() -> TokenBarAgentsController {
        // One engine for the app's life. It names each agent in the pause menu by matching the agent's working
        // directory to the feed's latest workspace folders.
        let workspaces = OrcaWorkspaceDirectory()
        let engine = AgentPauseEngine(workspaceName: { workspaces.name(forWorkingDirectory: $0) })
        return TokenBarAgentsController(
            feed: OrcaAgentMonitor(recorder: AgentActivityRecorder(), trace: TokenBarDockCoordinator.logOrcaFeed),
            engine: engine,
            workspaces: workspaces,
            // The engine refuses to pause without its crash helper, which only a packaged app carries.
            canPause: AgentPauseEngine.bundledHelperURL() != nil,
            orca: OrcaActions(),
            panel: self.usagePanel,
            settings: { [dockSettings] in
                TokenBarAgentsSettings(
                    showsAgents: dockSettings.showsOrcaAgents,
                    includesEnded: dockSettings.includesEndedOrcaAgents)
            },
            setShowsAgents: { [dockSettings] in dockSettings.showsOrcaAgents = $0 },
            openSettings: { [weak self] in self?.openSettings() },
            onChange: { [weak self] in self?.scheduleUsageRefresh() })
    }

    /// The app's quit path asks here first: nil lets the quit go on.
    func terminationReply() -> NSApplication.TerminateReply? {
        self.agents.terminationReply()
    }

    // MARK: - Menus

    private func makeContextMenu(for content: DockPanelContent) -> NSMenu {
        self.accessibility.check()
        let accessibilityItems = DockAccessibilityNotice
            .menuItems(needsAccessibility: !self.accessibility.isTrusted) { DockAccessibilityNotice.openSettings() }
        return TokenBarDockContextMenu.make(
            for: content,
            preferences: self.preferences,
            dockEdge: DockPreferences.current().edge,
            // The widget strip's menu offers only what must never be out of reach: resuming paused agents.
            items: (leading: accessibilityItems, agents: self.agents.contextMenuItems(resumeOnly: content == .widgets)),
            actions: TokenBarDockContextMenu.Actions(
                refreshNow: { [weak self] in self?.statusController?.refreshNow() },
                change: { [weak self] change in self?.update(change) },
                openSettings: { [weak self] in self?.openSettings() },
                quit: { [weak self] in self?.statusController?.quit() }))
    }
}

/// One provider's figures as the store holds them, and how they become a row of the usage panel. Apart from the
/// coordinator so the mapping can be tested without a store.
@MainActor
struct TokenBarUsageRow {
    let id: String
    let name: String
    let tint: NSColor
    let icon: NSImage?
    let snapshot: UsageSnapshot?
    let isStale: Bool
    /// The provider's own names for its two windows, such as "Session" or "Balance".
    let sessionLabel: String
    let weeklyLabel: String

    /// The whole panel. A half is titled with the window name most rows share, else "Short" or "Long"; a row whose
    /// window is called something else is named in the hover text.
    static func panelSnapshot(
        _ rows: [TokenBarUsageRow],
        showsUsed: Bool,
        agents: DockAgentsSummary?) -> DockPanelSnapshot
    {
        let sessionTitle = self.sharedWindowTitle(rows.map(\.sessionLabel), fallback: L("dock_window_short"))
        let weeklyTitle = self.sharedWindowTitle(rows.map(\.weeklyLabel), fallback: L("dock_window_long"))
        return DockPanelSnapshot(
            providers: rows.map { $0.usage(sessionTitle: sessionTitle, weeklyTitle: weeklyTitle) },
            showsUsed: showsUsed,
            sessionTitle: sessionTitle,
            weeklyTitle: weeklyTitle,
            agents: agents)
    }

    /// The name more than half of the rows use, else `fallback`.
    static func sharedWindowTitle(_ labels: [String], fallback: String) -> String {
        let counts = Dictionary(labels.map { ($0, 1) }, uniquingKeysWith: +)
        return counts.first { $0.value * 2 > labels.count }?.key ?? fallback
    }

    private func usage(sessionTitle: String, weeklyTitle: String) -> DockProviderUsage {
        let session = Self.window(from: self.snapshot?.primary)
        var weekly = Self.window(from: self.snapshot?.secondary)
        var weeklyModel: String?
        // With neither regular window (Claude can leave out its all-models week), the most constrained
        // model-scoped week stands in, as in upstream's menu bar metric, and the hover text names the model.
        // Upstream's order: a measured Sonnet/Opus week first, then the most constrained scoped week.
        if session == nil, weekly == nil, let modelWeek = Self.window(from: self.snapshot?.tertiary) {
            weekly = modelWeek
            weeklyModel = UsageProvider(rawValue: self.id).flatMap { ProviderDefaults.metadata[$0]?.opusLabel }
        } else if session == nil, weekly == nil, let scoped = self.snapshot?.claudeScopedWeeklyWindow {
            weekly = Self.window(from: scoped.window)
            weeklyModel = AccountMenuLayoutPlanner.shortLabel(forWindowTitle: scoped.title)
        }
        return DockProviderUsage(
            id: self.id,
            name: self.name,
            tint: self.tint,
            icon: self.icon,
            session: session,
            weekly: weekly,
            isStale: self.isStale,
            updatedAt: self.snapshot?.updatedAt,
            sessionName: self.sessionLabel,
            weeklyName: self.weeklyLabel,
            sessionSpokenName: self.sessionLabel == sessionTitle ? nil : self.sessionLabel,
            weeklySpokenName: self.weeklyLabel == weeklyTitle ? nil : self.weeklyLabel,
            weeklySpokenModel: weeklyModel)
    }

    private static func window(from rateWindow: RateWindow?) -> DockUsageWindow? {
        guard let measured = rateWindow?.measured else { return nil }
        return DockUsageWindow(percentLeft: measured.remainingPercent, resetsAt: measured.resetsAt)
    }
}

/// The panels' right-click menus: only what a right-click is for. Size, style, crowding and full-screen behaviour
/// are in Settings → Dock, whose words these menus share.
@MainActor
enum TokenBarDockContextMenu {
    struct Actions {
        var refreshNow: @MainActor () -> Void
        var change: @MainActor ((inout DockPanelPreferences) -> Void) -> Void
        var openSettings: @MainActor () -> Void
        var quit: @MainActor () -> Void
    }

    /// - Parameter items: `leading` are shown first (the Accessibility request while Token Bar is not trusted);
    ///   `agents` are the Orca agents items this panel offers.
    static func make(
        for content: DockPanelContent,
        preferences: DockPanelPreferences,
        dockEdge: DockEdge,
        items: (leading: [NSMenuItem], agents: [NSMenuItem]),
        actions: Actions) -> NSMenu
    {
        let menu = NSMenu()
        // Each item says for itself whether it can be chosen; automatic enabling would turn Pause back on.
        menu.autoenablesItems = false
        items.leading.forEach(menu.addItem)
        switch content {
        case .usage:
            menu.addItem(DockMenuItem(title: L("dock_menu_refresh_now"), handler: actions.refreshNow))
            menu.addItem(self.widthItem(preferences: preferences, actions: actions))
            menu.addItem(self.sideItem(preferences: preferences, dockEdge: dockEdge, actions: actions))
        case .widgets:
            menu.addItem(self.widgetsItem(preferences: preferences, actions: actions))
            menu.addItem(DockMenuItem(title: L("dock_menu_hide_widgets")) {
                actions.change { $0.showsSystemStatsPanel = false }
            })
        }
        if !items.agents.isEmpty {
            menu.addItem(.separator())
            items.agents.forEach(menu.addItem)
        }
        menu.addItem(.separator())
        menu.addItem(DockMenuItem(title: L("dock_menu_settings"), handler: actions.openSettings))
        menu.addItem(DockMenuItem(title: L("dock_menu_quit"), handler: actions.quit))
        return menu
    }

    private static func submenu(_ title: String, items: [NSMenuItem]) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        item.submenu = NSMenu(title: title)
        items.forEach { item.submenu?.addItem($0) }
        return item
    }

    private static func widthItem(preferences: DockPanelPreferences, actions: Actions) -> NSMenuItem {
        self.submenu(L("dock_usage_width"), items: DockPanelConfiguration.widthRange.map { tiles in
            DockMenuItem(title: L("dock_usage_width_tiles", tiles), isOn: preferences.usageWidthInTiles == tiles) {
                actions.change { $0.usageWidthInTiles = tiles }
            }
        })
    }

    /// Neither side is ticked while the panel sits where it was dragged to.
    private static func sideItem(
        preferences: DockPanelPreferences,
        dockEdge: DockEdge,
        actions: Actions) -> NSMenuItem
    {
        self.submenu(L("dock_usage_side"), items: [DockPanelPlacement.dockTrailing, .dockLeading].map { placement in
            DockMenuItem(
                title: TokenBarDockSideTitle.title(for: placement, dockEdge: dockEdge),
                isOn: preferences.usagePlacement == placement)
            {
                actions.change { $0.usagePlacement = placement }
            }
        })
    }

    private static func widgetsItem(preferences: DockPanelPreferences, actions: Actions) -> NSMenuItem {
        var items: [NSMenuItem] = preferences.widgetOrder.map { kind in
            let isOn = !preferences.hiddenWidgets.contains(kind)
            return DockMenuItem(title: kind.localizedTitle, isOn: isOn) {
                actions.change { preferences in
                    if isOn {
                        preferences.hiddenWidgets.insert(kind)
                    } else {
                        preferences.hiddenWidgets.remove(kind)
                    }
                }
            }
        }
        items.append(.separator())
        items.append(DockMenuItem(title: L("dock_menu_reorder_widgets"), handler: actions.openSettings))
        return self.submenu(L("dock_section_widgets"), items: items)
    }
}
