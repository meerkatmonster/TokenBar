import AppKit
import TokenBarDock

// MARK: - Seams

/// The part of the usage panel the agents controller needs: somewhere to open its menus.
@MainActor
protocol TokenBarAgentsPanel: AnyObject {
    @discardableResult
    func popUp(menu: NSMenu) -> DockMenuPopUpResult
}

extension DockPanelController: TokenBarAgentsPanel {}

/// Opens Orca, or what an agent row points at.
@MainActor
protocol TokenBarOrcaOpening: AnyObject {
    var isOrcaInstalled: Bool { get }
    func openAgent(_ agent: OrcaAgent)
    func openOrca()
}

extension OrcaActions: TokenBarOrcaOpening {
    func openAgent(_ agent: OrcaAgent) {
        self.open(agent)
    }
}

/// The Orca choices from Settings → Dock that the controller reads.
struct TokenBarAgentsSettings: Equatable {
    var showsAgents: Bool
    var includesEnded: Bool
}

// MARK: - Controller

/// Runs Orca agent activity and Pause All Agents for the usage panel: owns the feed and the pause engine, turns their
/// output into the panel's AGENTS summary, opens the Agents and pause menus, and makes sure agents are never left
/// frozen without the panel or a prompt saying so.
@MainActor
final class TokenBarAgentsController {
    private let feed: OrcaAgentFeeding
    private let engine: AgentPausing
    private let orca: TokenBarOrcaOpening
    private weak var panel: TokenBarAgentsPanel?
    private let settings: @MainActor () -> TokenBarAgentsSettings
    private let setShowsAgents: @MainActor (Bool) -> Void
    private let openSettings: @MainActor () -> Void
    /// The panel needs a new snapshot: counts, pause state, or the settings changed.
    private let onChange: @MainActor () -> Void
    private let now: @MainActor () -> Date
    /// Asks the user what to do about paused agents before a deliberate quit.
    private let askBeforeQuit: @MainActor (AgentPauseState) -> AgentQuitPrompt.Choice
    /// Quits the app again once the quit prompt's choice has been carried out.
    private let terminate: @MainActor () -> Void
    /// Tells VoiceOver users once that an untimed pause has run long.
    private let announce: @MainActor (String) -> Void

    private(set) var snapshot: OrcaAgentsSnapshot?
    private(set) var peak: OrcaAgentsPeak = .none
    private(set) var pauseState: AgentPauseState = .running
    private(set) var isFeedRunning = false
    private var isStarted = false
    /// Set once the user has answered the quit prompt, so the second pass through the quit path goes straight on.
    private var quitConfirmed = false
    private var isQuitting = false
    private var isPreparingPauseMenu = false
    private var reminderAnnounced = false
    private var pauseTimer: Timer?
    /// The Agents menu while it is open, so newer readings can reach it.
    private var agentsMenu: NSMenu?
    private var agentsMenuContent: AgentsMenuContent?

    /// Seconds between republishing a paused state, so the panel's elapsed time and reminder stay current.
    static let pausedTick: TimeInterval = 30
    /// How long a quit waits for agents to resume before quitting anyway. The crash helper still covers them.
    static let resumeBeforeQuitTimeout: TimeInterval = 10

    init(
        feed: OrcaAgentFeeding,
        engine: AgentPausing,
        orca: TokenBarOrcaOpening,
        panel: TokenBarAgentsPanel?,
        settings: @escaping @MainActor () -> TokenBarAgentsSettings,
        setShowsAgents: @escaping @MainActor (Bool) -> Void,
        openSettings: @escaping @MainActor () -> Void,
        onChange: @escaping @MainActor () -> Void,
        now: @escaping @MainActor () -> Date = Date.init,
        askBeforeQuit: @escaping @MainActor (AgentPauseState) -> AgentQuitPrompt.Choice = TokenBarAgentsController
            .runQuitAlert,
        terminate: @escaping @MainActor () -> Void = { NSApp.terminate(nil) },
        announce: @escaping @MainActor (String) -> Void = TokenBarAgentsController.postAnnouncement)
    {
        self.feed = feed
        self.engine = engine
        self.orca = orca
        self.panel = panel
        self.settings = settings
        self.setShowsAgents = setShowsAgents
        self.openSettings = openSettings
        self.onChange = onChange
        self.now = now
        self.askBeforeQuit = askBeforeQuit
        self.terminate = terminate
        self.announce = announce
    }

    // MARK: - Lifecycle

    /// Starts the feed when the setting allows it, and restores a pause that outlived the last run (a relaunch after
    /// a quit that kept agents paused, or a crash).
    func start() {
        guard !self.isStarted else { return }
        self.isStarted = true
        self.settingsChanged()
        Task { @MainActor [weak self] in
            guard let self else { return }
            let restored = await self.engine.currentState()
            // A pause or resume the user started meanwhile is newer than what the journal said.
            guard self.isStarted, self.pauseState == .running else { return }
            self.setPauseState(restored)
        }
    }

    /// Stops polling. Never resumes agents: the quit prompt or the crash helper decides that.
    func stop() {
        self.isStarted = false
        self.stopFeed()
        self.pauseTimer?.invalidate()
        self.pauseTimer = nil
    }

    /// Applies Settings → Dock. The feed also runs while agents are paused, so the panel can say so even with the
    /// section switched off.
    func settingsChanged() {
        guard self.isStarted else { return }
        if self.settings().showsAgents || self.pauseState != .running {
            self.startFeed()
        } else {
            self.stopFeed()
            self.snapshot = nil
        }
        self.onChange()
    }

    private func startFeed() {
        guard !self.isFeedRunning else { return }
        self.isFeedRunning = true
        self.feed.start { [weak self] snapshot, peak in
            self?.receive(snapshot, peak: peak)
        }
    }

    private func stopFeed() {
        guard self.isFeedRunning else { return }
        self.isFeedRunning = false
        self.feed.stop()
    }

    func receive(_ snapshot: OrcaAgentsSnapshot, peak: OrcaAgentsPeak) {
        guard self.isFeedRunning else { return }
        self.snapshot = snapshot
        self.peak = peak
        self.refreshOpenAgentsMenu()
        self.onChange()
    }

    // MARK: - Panel

    /// What the AGENTS section draws, or nil to hide it: the setting is off, or Orca is not installed. A pause that
    /// may still hold agents always shows, whatever the setting says.
    var summary: DockAgentsSummary? {
        let pauseMatters = self.pauseState != .running
        let settings = self.settings()
        guard settings.showsAgents || pauseMatters else { return nil }
        let snapshot = self.snapshot ?? .unavailable(.unreachable, at: self.now())
        guard snapshot.status != .notInstalled || pauseMatters else { return nil }
        // Before the first reading there is nothing to draw yet; the first one arrives within a poll.
        guard self.snapshot != nil || pauseMatters else { return nil }
        let attention = settings.includesEnded ? snapshot.attention : snapshot.attention.filter(\.state.needsUser)
        return DockAgentsSummary(
            status: snapshot.status,
            activeCount: snapshot.activeCount,
            peakToday: self.peak.count,
            peakAt: self.peak.at,
            attention: attention,
            pause: self.pauseState,
            takenAt: snapshot.takenAt)
    }

    /// Routes a click on the AGENTS section (`DockPanelController.onAgentsClick`).
    func handleClick(_ target: DockAgentsHitTarget) {
        switch target {
        case .agents: self.presentAgentsMenu()
        case .pauseButton: self.presentPauseMenu()
        case .resumeButton: self.resumeAll()
        }
    }

    // MARK: - Agents menu

    func presentAgentsMenu() {
        // Ask for a fresh reading; it reaches the menu while open if anything changed.
        if self.isFeedRunning {
            self.feed.refreshNow()
        }
        let content = self.currentMenuContent
        let menu = OrcaAgentsMenu.make(
            snapshot: content.snapshot,
            peak: content.peak,
            pause: content.pause,
            includesEnded: content.includesEnded,
            now: self.now(),
            actions: self.agentsMenuActions)
        self.agentsMenu = menu
        self.agentsMenuContent = content
        defer {
            self.agentsMenu = nil
            self.agentsMenuContent = nil
        }
        self.panel?.popUp(menu: menu)
    }

    /// Everything the Agents menu shows, so an open menu is rebuilt only when some of it changed.
    struct AgentsMenuContent: Equatable {
        var snapshot: OrcaAgentsSnapshot
        var peak: OrcaAgentsPeak
        var pause: AgentPauseState
        var includesEnded: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            // The reading's time alone changes on every poll; ignore it unless the menu shows it.
            lhs.snapshot.status == rhs.snapshot.status && lhs.snapshot.agents == rhs.snapshot.agents
                && (lhs.snapshot.status != .unreachable || lhs.snapshot.takenAt == rhs.snapshot.takenAt)
                && lhs.peak == rhs.peak && lhs.pause == rhs.pause && lhs.includesEnded == rhs.includesEnded
        }
    }

    private var currentMenuContent: AgentsMenuContent {
        AgentsMenuContent(
            snapshot: self.snapshot ?? .unavailable(self.orca.isOrcaInstalled ? .notRunning : .notInstalled,
                                                    at: self.now()),
            peak: self.peak,
            pause: self.pauseState,
            includesEnded: self.settings().includesEnded)
    }

    private func refreshOpenAgentsMenu() {
        guard let menu = self.agentsMenu else { return }
        let content = self.currentMenuContent
        guard content != self.agentsMenuContent else { return }
        self.agentsMenuContent = content
        OrcaAgentsMenu.update(
            menu,
            snapshot: content.snapshot,
            peak: content.peak,
            pause: content.pause,
            includesEnded: content.includesEnded,
            now: self.now(),
            actions: self.agentsMenuActions)
    }

    private var agentsMenuActions: OrcaAgentsMenuActions {
        OrcaAgentsMenuActions(
            open: { [weak self] agent in
                self?.orca.openAgent(agent)
            },
            pauseAll: { [weak self] in
                // Opens after the Agents menu has closed.
                Task { @MainActor [weak self] in
                    self?.presentPauseMenu()
                }
            },
            resumeAll: { [weak self] in
                self?.resumeAll()
            },
            openOrca: { [weak self] in
                self?.orca.openOrca()
            },
            openSettings: { [weak self] in
                self?.openSettings()
            })
    }

    // MARK: - Pause menu

    /// Opens the pause menu with a fresh plan, which lists what would be frozen. While paused it offers Resume.
    func presentPauseMenu() {
        guard !self.isPreparingPauseMenu else { return }
        self.isPreparingPauseMenu = true
        Task { @MainActor [weak self] in
            guard let self else { return }
            let plan: AgentPausePlan = self.pauseState == .running
                ? await self.engine.plan()
                : AgentPausePlan(targets: [], takenAt: self.now())
            self.isPreparingPauseMenu = false
            guard self.isStarted else { return }
            self.popUpPauseMenu(plan: plan)
        }
    }

    func popUpPauseMenu(plan: AgentPausePlan) {
        let menu = AgentPauseMenu.make(
            state: self.pauseState,
            plan: plan,
            now: self.now(),
            actions: AgentPauseMenuActions(
                pause: { [weak self] duration in
                    self?.pause(plan, duration: duration)
                },
                resume: { [weak self] in
                    self?.resumeAll()
                }))
        self.panel?.popUp(menu: menu)
    }

    // MARK: - Pausing

    func pause(_ plan: AgentPausePlan, duration: AgentPauseDuration) {
        guard self.pauseState == .running, !plan.targets.isEmpty else { return }
        self.setPauseState(.pausing)
        let engine = self.engine
        Task { @MainActor [weak self] in
            let state: AgentPauseState
            do {
                state = try await engine.pause(plan, duration: duration)
            } catch {
                // The engine knows what, if anything, it froze before failing.
                let current = await engine.currentState()
                state = current == .running ? .failed(message: "Agents could not be paused") : current
            }
            self?.setPauseState(state)
        }
    }

    /// Resumes everything the pause journal holds. Available whenever a pause may hold agents, Orca running or not.
    func resumeAll() {
        switch self.pauseState {
        case .running, .resuming: return
        case .paused, .pausing, .failed: break
        }
        self.setPauseState(.resuming)
        let engine = self.engine
        Task { @MainActor [weak self] in
            let state = await engine.resume()
            self?.setPauseState(state)
        }
    }

    private func setPauseState(_ state: AgentPauseState) {
        let wasPaused = self.pauseState.isPaused
        self.pauseState = state
        if !state.isPaused || !wasPaused {
            self.reminderAnnounced = false
        }
        self.updatePauseTimer()
        self.refreshOpenAgentsMenu()
        // Starts or stops the feed, which runs while paused, and publishes the new state.
        self.settingsChanged()
    }

    private func updatePauseTimer() {
        guard self.isStarted, self.pauseState.isPaused else {
            self.pauseTimer?.invalidate()
            self.pauseTimer = nil
            return
        }
        guard self.pauseTimer == nil else { return }
        let timer = Timer(timeInterval: Self.pausedTick, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.tick()
            }
        }
        timer.tolerance = 5
        RunLoop.main.add(timer, forMode: .common)
        self.pauseTimer = timer
    }

    /// While paused: republishes so the elapsed time stays current, announces the reminder once, and makes sure a
    /// timed pause past its end really resumed.
    func tick() {
        guard case let .paused(since, resumesAt, _) = self.pauseState else { return }
        let now = self.now()
        if AgentPauseReminder.isDue(self.pauseState, now: now), !self.reminderAnnounced {
            self.reminderAnnounced = true
            self.announce(AgentPauseReminder.text(since: since, now: now))
        }
        if let resumesAt, now >= resumesAt {
            // The engine's own deadline normally ends the pause first; this catches a missed one.
            self.resumeAll()
            return
        }
        self.onChange()
    }

    // MARK: - Context menu

    /// Items for the panels' right-click menu: the section toggle, Pause or Resume, and Open Orca. Resume stays
    /// whenever a pause may hold agents, even when Orca is gone or the section is off.
    func contextMenuItems() -> [NSMenuItem] {
        let installed = self.orca.isOrcaInstalled
        var items: [NSMenuItem] = []
        if installed {
            let showsAgents = self.settings().showsAgents
            items.append(DockMenuItem(title: "Show Orca Agents", isOn: showsAgents) { [weak self] in
                self?.setShowsAgents(!showsAgents)
            })
        }
        switch self.pauseState {
        case .running:
            if installed {
                items.append(DockMenuItem(title: "Pause All Agents…") { [weak self] in
                    // Opens after the context menu has closed.
                    Task { @MainActor [weak self] in
                        self?.presentPauseMenu()
                    }
                })
            }
        case .paused, .pausing, .failed:
            items.append(DockMenuItem(title: "Resume All Agents") { [weak self] in
                self?.resumeAll()
            })
        case .resuming:
            let item = NSMenuItem(title: "Resuming Agents…", action: nil, keyEquivalent: "")
            item.isEnabled = false
            items.append(item)
        }
        if installed {
            items.append(DockMenuItem(title: "Open Orca") { [weak self] in
                self?.orca.openOrca()
            })
        }
        return items
    }

    // MARK: - Quitting

    /// Called from the app's `applicationShouldTerminate`. Nil lets the quit go on; otherwise the reply to give.
    ///
    /// While a pause may hold agents, asks first. "Resume and Quit" resumes, then quits again; "Keep Paused and
    /// Quit" tells the engine the quit is deliberate, so its crash helper leaves the agents paused.
    func terminationReply() -> NSApplication.TerminateReply? {
        guard !self.quitConfirmed, AgentQuitPrompt.isNeeded(for: self.pauseState) else { return nil }
        switch self.askBeforeQuit(self.pauseState) {
        case .cancel:
            return .terminateCancel
        case .resumeAndQuit:
            self.quitConfirmed = true
            self.finishQuit(after: { engine in _ = await engine.resume() })
            return .terminateCancel
        case .keepPausedAndQuit:
            self.quitConfirmed = true
            guard let handler = self.engine as? AgentPauseQuitHandling else { return nil }
            self.finishQuit(after: { _ in await handler.keepPausedAfterQuit() })
            return .terminateCancel
        }
    }

    /// Runs `work`, then quits; quits anyway if it takes longer than `resumeBeforeQuitTimeout`.
    private func finishQuit(after work: @escaping @Sendable (AgentPausing) async -> Void) {
        let engine = self.engine
        Task { @MainActor [weak self] in
            await work(engine)
            self?.quitOnce()
        }
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(Self.resumeBeforeQuitTimeout))
            self?.quitOnce()
        }
    }

    private func quitOnce() {
        guard !self.isQuitting else { return }
        self.isQuitting = true
        self.terminate()
    }

    static func runQuitAlert(_ state: AgentPauseState) -> AgentQuitPrompt.Choice {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L("dock_agents_quit_title")
        alert.informativeText = L("dock_agents_quit_message")
        alert.addButton(withTitle: L("dock_agents_quit_resume"))
        alert.addButton(withTitle: L("dock_agents_quit_keep"))
        let cancel = alert.addButton(withTitle: L("dock_agents_quit_cancel"))
        cancel.keyEquivalent = "\u{1b}"
        NSApp.activate()
        return AgentQuitPrompt.choice(for: alert.runModal())
    }

    static func postAnnouncement(_ text: String) {
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
    }
}

// MARK: - Placeholders until the real feed and engine are merged

/// Stands in for the Orca feed until it is merged: reports Orca as not installed, so the AGENTS section stays
/// hidden. Integrator: replace with the real `OrcaAgentFeeding` in `TokenBarDockCoordinator.makeAgentsController`.
@MainActor
final class PlaceholderOrcaAgentFeed: OrcaAgentFeeding {
    private var onUpdate: (@MainActor (OrcaAgentsSnapshot, OrcaAgentsPeak) -> Void)?

    func start(onUpdate: @escaping @MainActor (OrcaAgentsSnapshot, OrcaAgentsPeak) -> Void) {
        self.onUpdate = onUpdate
        self.refreshNow()
    }

    func stop() {
        self.onUpdate = nil
    }

    func refreshNow() {
        self.onUpdate?(.unavailable(.notInstalled), .none)
    }
}

/// Stands in for the pause engine until it is merged: nothing to pause, never paused. Integrator: replace with the
/// real `AgentPausing` in `TokenBarDockCoordinator.makeAgentsController`.
final class PlaceholderAgentPauseEngine: AgentPausing {
    struct Unavailable: Error {}

    func plan() async -> AgentPausePlan {
        AgentPausePlan(targets: [], takenAt: Date())
    }

    func pause(_ plan: AgentPausePlan, duration: AgentPauseDuration) async throws -> AgentPauseState {
        throw Unavailable()
    }

    func resume() async -> AgentPauseState {
        .running
    }

    func currentState() async -> AgentPauseState {
        .running
    }
}
