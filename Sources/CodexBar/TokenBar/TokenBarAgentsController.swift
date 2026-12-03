import AppKit
import os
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
    var isOrcaRunning: Bool { get }
    func openAgent(_ agent: OrcaAgent)
    func openOrca()
}

extension OrcaActions: TokenBarOrcaOpening {
    var isOrcaRunning: Bool {
        NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier)
            .contains { !$0.isTerminated }
    }

    func openAgent(_ agent: OrcaAgent) {
        self.open(agent)
    }
}

/// A pause engine that reports the state changes it makes on its own: a timed pause ending at its deadline, or a
/// resume after the crash helper or `--resume-now` cleared the journal.
protocol AgentPauseStateReporting: AgentPausing {
    /// `observer` is called off the main thread, in order, on every change.
    func setStateObserver(_ observer: (@Sendable (AgentPauseState) -> Void)?) async
}

extension AgentPauseEngine: AgentPauseStateReporting {}

/// "Keep Paused and Quit" reaches the engine's `keepPausedForQuit()` through this.
extension AgentPauseEngine: AgentPauseQuitHandling {}

/// A feed that says what stands behind each snapshot: whether the list is complete and whether it is held over.
@MainActor
protocol OrcaAgentReadingProviding: AnyObject {
    var reading: OrcaAgentMonitor.Reading { get }
}

extension OrcaAgentMonitor: OrcaAgentReadingProviding {}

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
    /// The latest snapshot's workspace folders, which the engine reads to name the agents in a pause plan.
    private let workspaces: OrcaWorkspaceDirectory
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
    /// Asks whether to quit anyway after the quit prompt's choice could not be carried out. True quits.
    private let askAfterQuitProblem: @MainActor (QuitProblem) -> Bool
    /// Runs work after menus close: the run loop in the app, a task in tests.
    private let scheduleAfterMenus: @MainActor (@escaping @MainActor () -> Void) -> Void

    private(set) var snapshot: OrcaAgentsSnapshot?
    /// What stands behind `snapshot`, for feeds that say.
    private(set) var reading: OrcaAgentMonitor.Reading = .none
    /// False in a build without the crash helper, where the engine refuses to pause; the pause menu says why.
    private let canPause: Bool
    /// Says why a pause was refused before anything was frozen.
    private let showPauseError: @MainActor (String) -> Void
    private(set) var peak: OrcaAgentsPeak = .none
    private(set) var pauseState: AgentPauseState = .running
    private(set) var isFeedRunning = false
    private var isStarted = false
    /// A deliberate quit while a pause may hold agents, from the prompt to the real quit.
    private var quit: QuitStage = .none
    /// Counts pause and resume requests; a result arriving after a newer request, or after `stop()`, is dropped.
    private var generation = 0
    /// A pause or resume this controller started is still running. Its result, not the engine's own reports, sets
    /// the state until it ends.
    private var operationInFlight = false
    private var reminderAnnounced = false
    private var pauseTimer: Timer?
    /// Delivers the engine's own state changes in order; finished by `stop()`.
    private var engineStates: AsyncStream<AgentPauseState>.Continuation?
    private var engineStatesTask: Task<Void, Never>?
    /// The last measured plan. The pause menu opens with it at once and acts on the newest one.
    private(set) var plan: AgentPausePlan?
    private var planTask: Task<Void, Never>?
    /// The pause menu while it is open, so a newer plan can fill it in.
    private var pauseMenu: NSMenu?
    private var pauseMenuShowsPlan: AgentPausePlan?
    /// Clears `pauseMenu` when AppKit closes the menu.
    private var pauseMenuObserver: MenuCloseObserver?
    /// The Agents menu while it is open, so newer readings can reach it.
    private var agentsMenu: NSMenu?
    private var agentsMenuContent: AgentsMenuContent?

    /// Seconds between republishing a paused state, so the panel's elapsed time and reminder stay current.
    static let pausedTick: TimeInterval = 30
    /// How long a quit waits for agents to resume before quitting anyway. The crash helper still covers them.
    var resumeBeforeQuitTimeout: TimeInterval = 10
    /// A measured plan younger than this opens the pause menu without measuring again. Measuring takes over a second
    /// (code-signature checks plus a CPU sample), so the menu never waits for it.
    static let planFreshness: TimeInterval = 5
    /// A plan younger than this is not measured again just because the pointer passed over the section.
    static let hoverPrefetchInterval: TimeInterval = 20

    init(
        feed: OrcaAgentFeeding,
        engine: AgentPausing,
        workspaces: OrcaWorkspaceDirectory = OrcaWorkspaceDirectory(),
        canPause: Bool = true,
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
        announce: @escaping @MainActor (String) -> Void = TokenBarAgentsController.postAnnouncement,
        askAfterQuitProblem: @escaping @MainActor (QuitProblem) -> Bool = TokenBarAgentsController.runQuitProblemAlert,
        scheduleAfterMenus: @escaping @MainActor (@escaping @MainActor () -> Void) -> Void = TokenBarAgentsController
            .performOnRunLoop,
        showPauseError: @escaping @MainActor (String) -> Void = TokenBarAgentsController.runPauseErrorAlert)
    {
        self.feed = feed
        self.engine = engine
        self.workspaces = workspaces
        self.canPause = canPause
        self.showPauseError = showPauseError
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
        self.askAfterQuitProblem = askAfterQuitProblem
        self.scheduleAfterMenus = scheduleAfterMenus
    }

    // MARK: - Lifecycle

    /// Starts the feed when the setting allows it, listens for the engine's own state changes, and restores a pause
    /// that outlived the last run (a relaunch after a quit that kept agents paused, or a crash).
    func start() {
        guard !self.isStarted else { return }
        self.isStarted = true
        self.settingsChanged()
        let (states, continuation) = AsyncStream.makeStream(of: AgentPauseState.self)
        self.engineStates = continuation
        self.engineStatesTask = Task { @MainActor [weak self] in
            for await state in states {
                self?.engineReported(state)
            }
        }
        let engine = self.engine
        Task { @MainActor [weak self] in
            if let reporting = engine as? AgentPauseStateReporting {
                await reporting.setStateObserver { continuation.yield($0) }
            }
            let restored = await engine.currentState()
            // A pause or resume the user started meanwhile is newer than what the journal said.
            guard let self, self.isStarted, self.pauseState == .running else { return }
            self.setPauseState(restored)
        }
    }

    /// Stops polling. Never resumes agents: the quit prompt or the crash helper decides that.
    func stop() {
        self.isStarted = false
        self.generation += 1
        self.operationInFlight = false
        self.stopFeed()
        self.pauseTimer?.invalidate()
        self.pauseTimer = nil
        self.planTask?.cancel()
        self.planTask = nil
        self.engineStates?.finish()
        self.engineStates = nil
        self.engineStatesTask = nil
        if let reporting = self.engine as? AgentPauseStateReporting {
            Task { await reporting.setStateObserver(nil) }
        }
    }

    /// A state change the engine made by itself, such as a timed pause ending. The controller sets the in-between
    /// states (pausing, resuming) itself, so only settled states are taken from here.
    func engineReported(_ state: AgentPauseState) {
        guard self.isStarted, !self.operationInFlight else { return }
        switch state {
        case .pausing, .resuming: return
        case .running, .paused, .failed: break
        }
        guard DockAgentsText.localized(state) != self.pauseState else { return }
        self.setPauseState(state)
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
        let orcaWasRunning = self.snapshot.map { Self.isOrcaRunning($0.status) } ?? false
        self.snapshot = snapshot
        self.peak = peak
        self.reading = (self.feed as? OrcaAgentReadingProviding)?.reading ?? .none
        self.workspaces.update(from: snapshot)
        self.refreshOpenAgentsMenu()
        self.onChange()
        if orcaWasRunning, !Self.isOrcaRunning(snapshot.status) {
            self.orcaQuit()
        }
    }

    private static func isOrcaRunning(_ status: OrcaFeedStatus) -> Bool {
        status != .notRunning && status != .notInstalled
    }

    /// Orca quit while agents were frozen. Quitting Orca ends its agents, but a frozen process cannot act on the
    /// signal that ends it until it is resumed, so it would hold its memory, frozen, for nothing. Resuming exactly the
    /// journal lets each one finish quitting; processes that already ended are skipped.
    private func orcaQuit() {
        switch self.pauseState {
        case .paused, .failed: self.resumeAll()
        case .running, .pausing, .resuming: break
        }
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
            takenAt: snapshot.takenAt,
            gap: self.reading.gap,
            // Orca stopped answering long enough ago that its last list was dropped: the count is unknown.
            isCountKnown: !(snapshot.status == .unreachable && snapshot.agents.isEmpty && !self.reading.isHeldOver
                && self.reading.source == nil),
            isHeldOver: self.reading.isHeldOver,
            isSlow: self.reading.isSlow)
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
        // The Agents menu leads to Pause All Agents…; measure now so that menu opens filled in.
        self.prefetchPlan(maximumAge: Self.planFreshness)
        let content = self.currentMenuContent
        let menu = OrcaAgentsMenu.make(
            snapshot: content.snapshot,
            peak: content.peak,
            pause: content.pause,
            freshness: content.freshness,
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
        var freshness: OrcaAgentsMenuFreshness
        var includesEnded: Bool

        static func == (lhs: Self, rhs: Self) -> Bool {
            // The reading's time alone changes on every poll; ignore it unless the menu shows it.
            lhs.snapshot.status == rhs.snapshot.status && lhs.snapshot.agents == rhs.snapshot.agents
                && (lhs.snapshot.status != .unreachable || lhs.snapshot.takenAt == rhs.snapshot.takenAt)
                && lhs.peak == rhs.peak && lhs.pause == rhs.pause && lhs.includesEnded == rhs.includesEnded
                && lhs.freshness == rhs.freshness
        }
    }

    private var currentMenuContent: AgentsMenuContent {
        AgentsMenuContent(
            snapshot: self.snapshot ?? .unavailable(self.orca.isOrcaInstalled ? .notRunning : .notInstalled,
                                                    at: self.now()),
            peak: self.peak,
            pause: self.pauseState,
            freshness: OrcaAgentsMenuFreshness(
                gap: self.reading.gap,
                isHeldOver: self.reading.isHeldOver,
                isSlow: self.reading.isSlow),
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
            freshness: content.freshness,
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
                self?.afterMenusClose { [weak self] in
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

    /// The pointer reached the AGENTS section: measure the plan ahead of a click on the pause glyph.
    func pointerEnteredSection() {
        self.prefetchPlan(maximumAge: Self.hoverPrefetchInterval)
    }

    /// Opens the pause menu at once. While running it shows the last plan, or "Checking agents…" before the first
    /// one, and measures a fresh plan that fills the open menu in. While paused it offers Resume.
    func presentPauseMenu() {
        guard self.isStarted, self.pauseMenu == nil else { return }
        var plan: AgentPausePlan?
        if self.pauseState == .running {
            plan = self.plan
            self.prefetchPlan(maximumAge: Self.planFreshness)
        }
        let menu = AgentPauseMenu.make(
            state: self.pauseState,
            plan: plan,
            now: self.now(),
            unavailableReason: self.canPause ? nil : DockAgentsText.string("dock_agents_pause_no_helper"),
            actions: self.pauseMenuActions)
        self.pauseMenu = menu
        self.pauseMenuShowsPlan = plan
        let observer = MenuCloseObserver { [weak self, weak menu] in
            guard let self, self.pauseMenu === menu else { return }
            self.pauseMenuClosed()
        }
        menu.delegate = observer
        self.pauseMenuObserver = observer
        // Blocks while the menu tracks; a plan that arrives meanwhile fills it in through `refreshOpenPauseMenu`.
        let result = self.panel?.popUp(menu: menu)
        if result?.shown != true, self.pauseMenu === menu {
            self.pauseMenuClosed()
        }
    }

    private func pauseMenuClosed() {
        self.pauseMenu = nil
        self.pauseMenuShowsPlan = nil
        self.pauseMenuObserver = nil
    }

    /// Measures a new plan unless one younger than `maximumAge` exists or one is being measured. Never blocks: the
    /// engine works off the main thread.
    func prefetchPlan(maximumAge: TimeInterval) {
        guard self.isStarted, self.pauseState == .running, self.planTask == nil else { return }
        if let plan = self.plan, self.now().timeIntervalSince(plan.takenAt) < maximumAge { return }
        let engine = self.engine
        self.planTask = Task { @MainActor [weak self] in
            let plan = await engine.plan()
            guard let self, !Task.isCancelled else { return }
            self.planTask = nil
            self.plan = plan
            self.refreshOpenPauseMenu()
        }
    }

    /// Fills the open pause menu in with the newest plan when what it would show changed. Figures that only moved a
    /// little do not rebuild it under the pointer.
    private func refreshOpenPauseMenu() {
        guard let menu = self.pauseMenu else { return }
        let plan = self.pauseState == .running ? self.plan : nil
        if let plan, let shown = self.pauseMenuShowsPlan, shown.targets.map(\.id) == plan.targets.map(\.id),
           shown.midTurnCount == plan.midTurnCount
        {
            return
        }
        AgentPauseMenu.update(
            menu,
            state: self.pauseState,
            plan: plan,
            now: self.now(),
            unavailableReason: self.canPause ? nil : DockAgentsText.string("dock_agents_pause_no_helper"),
            actions: self.pauseMenuActions)
        self.pauseMenuShowsPlan = plan
    }

    private var pauseMenuActions: AgentPauseMenuActions {
        AgentPauseMenuActions(
            pause: { [weak self] duration in
                // The newest plan, which may have arrived after the menu opened.
                guard let self, let plan = self.plan else { return }
                self.pause(plan, duration: duration)
            },
            resume: { [weak self] in
                self?.resumeAll()
            })
    }

    // MARK: - Pausing

    func pause(_ plan: AgentPausePlan, duration: AgentPauseDuration) {
        guard self.pauseState == .running, !plan.targets.isEmpty else { return }
        let generation = self.beginOperation(.pausing)
        let engine = self.engine
        Task { @MainActor [weak self] in
            let state: AgentPauseState
            do {
                state = try await engine.pause(plan, duration: duration)
            } catch {
                // The engine knows what, if anything, it froze before failing.
                let current = await engine.currentState()
                guard current == .running else {
                    self?.finishOperation(generation, state: current)
                    return
                }
                // Nothing is frozen: stay running, and say why.
                guard let self, self.finishOperation(generation, state: .running) else { return }
                self.showPauseError(Self.pauseFailedMessage(error))
                return
            }
            self?.finishOperation(generation, state: state)
        }
    }

    /// Resumes everything the pause journal holds. Available whenever a pause may hold agents, Orca running or not.
    /// Safe to repeat: a second request while one runs does nothing.
    func resumeAll() {
        switch self.pauseState {
        case .running, .resuming: return
        case .paused, .pausing, .failed: break
        }
        let generation = self.beginOperation(.resuming)
        let engine = self.engine
        Task { @MainActor [weak self] in
            let state = await engine.resume()
            self?.finishOperation(generation, state: state)
        }
    }

    private func beginOperation(_ state: AgentPauseState) -> Int {
        self.generation += 1
        self.operationInFlight = true
        self.setPauseState(state)
        return self.generation
    }

    /// Applies an operation's result, unless a newer request or `stop()` came after it. True when applied.
    @discardableResult
    private func finishOperation(_ generation: Int, state: AgentPauseState) -> Bool {
        guard self.isStarted, generation == self.generation else { return false }
        self.operationInFlight = false
        self.setPauseState(state)
        return true
    }

    /// Why a pause was refused, in the app's language; never names agents or workspaces.
    private static func pauseFailedMessage(_ error: any Error) -> String {
        (error as? AgentPauseError).map(DockAgentsText.message(for:))
            ?? DockAgentsText.string("dock_agents_pause_failed")
    }

    private func setPauseState(_ state: AgentPauseState) {
        let state = DockAgentsText.localized(state)
        let wasPaused = self.pauseState.isPaused
        self.pauseState = state
        if !state.isPaused || !wasPaused {
            self.reminderAnnounced = false
        }
        if state != .running {
            // What was measured before a pause says nothing about what runs after it.
            self.plan = nil
            self.planTask?.cancel()
            self.planTask = nil
        }
        self.updatePauseTimer()
        self.refreshOpenAgentsMenu()
        self.refreshOpenPauseMenu()
        // Starts or stops the feed, which runs while paused, and publishes the new state.
        self.settingsChanged()
    }

    private func updatePauseTimer() {
        let needsTick = switch self.pauseState {
        case .paused, .failed: true
        case .running, .pausing, .resuming: false
        }
        guard self.isStarted, needsTick else {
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
    /// timed pause past its end really resumed. While paused or after a failure, it also asks the engine for the
    /// truth, since the crash helper or `--resume-now` can resume agents behind the app's back.
    func tick() {
        if case let .paused(since, resumesAt, _) = self.pauseState {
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
        self.reconcileWithEngine()
    }

    /// Runs `action` once AppKit has left every menu's tracking loop, from the run loop rather than from a Swift task:
    /// a menu opened inside a task would block other main-actor work (such as a plan arriving) while it tracks.
    private func afterMenusClose(_ action: @escaping @MainActor () -> Void) {
        self.scheduleAfterMenus(action)
    }

    /// Takes the engine's current state when no request of the controller's own is running.
    func reconcileWithEngine() {
        guard !self.operationInFlight else { return }
        let engine = self.engine
        let generation = self.generation
        Task { @MainActor [weak self] in
            let state = await engine.currentState()
            guard let self, generation == self.generation else { return }
            self.engineReported(state)
        }
    }

    // MARK: - Context menu

    /// Whether there is anything to check a pause against, by the Agents menu's rule: not while Orca is closed or
    /// unreadable. Without a reading (the section is off, or the first one is still due), whether Orca is running.
    private var canCheckPause: Bool {
        guard let status = self.snapshot?.status else { return self.orca.isOrcaRunning }
        return status == .ready || status == .unreachable
    }

    /// Items for the panels' right-click menu: the section toggle, Pause or Resume, and Open Orca. Resume stays
    /// whenever a pause may hold agents, even when Orca is gone or the section is off. Pause is disabled while Orca
    /// is not running; the menu must not enable its items automatically.
    ///
    /// `resumeOnly` is the widget strip's menu: nothing while agents run, and otherwise only Resume, so a pause can
    /// be ended from whichever panel is showing.
    func contextMenuItems(resumeOnly: Bool = false) -> [NSMenuItem] {
        let installed = self.orca.isOrcaInstalled && !resumeOnly
        var items: [NSMenuItem] = []
        if installed {
            let showsAgents = self.settings().showsAgents
            items.append(DockMenuItem(title: DockAgentsText.string("dock_agents_menu_show_agents"), isOn: showsAgents)
            { [weak self] in
                self?.setShowsAgents(!showsAgents)
            })
        }
        switch self.pauseState {
        case .running:
            if installed {
                let pause = DockMenuItem(title: DockAgentsText.string("dock_agents_menu_pause_all")) { [weak self] in
                    // Opens after the context menu has closed.
                    self?.afterMenusClose { [weak self] in
                        self?.presentPauseMenu()
                    }
                }
                pause.isEnabled = self.canCheckPause
                items.append(pause)
            }
        case .paused, .pausing, .failed:
            items.append(DockMenuItem(title: DockAgentsText.string("dock_agents_menu_resume_all")) { [weak self] in
                self?.resumeAll()
            })
        case .resuming:
            let item = NSMenuItem(
                title: DockAgentsText.string("dock_agents_menu_resuming"),
                action: nil,
                keyEquivalent: "")
            item.isEnabled = false
            items.append(item)
        }
        if installed {
            items.append(DockMenuItem(title: DockAgentsText.string("dock_agents_menu_open_orca")) { [weak self] in
                self?.orca.openOrca()
            })
        }
        return items
    }

    // MARK: - Quitting

    enum QuitStage {
        case none
        /// The user's choice is being carried out; another quit request waits for it.
        case working
        /// Done: the next pass through the quit path goes straight on.
        case approved
    }

    /// Why the quit prompt's choice could not be carried out.
    enum QuitProblem: Equatable {
        /// Some agents did not resume, or resuming took too long. Quitting leaves them to the crash helper.
        case resumeIncomplete
        /// Token Bar could not record that the agents should stay paused, so the crash helper would resume them.
        case keepPausedNotSaved
    }

    /// Called from the app's `applicationShouldTerminate`. Nil lets the quit go on; otherwise the reply to give.
    ///
    /// While a pause may hold agents, asks first. "Resume and Quit" resumes, then quits again; "Keep Paused and
    /// Quit" tells the engine the quit is deliberate, so its crash helper leaves the agents paused. If either cannot
    /// be carried out, the user decides whether to quit anyway; a quit never goes ahead silently on a failure. While
    /// a resume is still running, the quit waits for it and then asks if anything stayed frozen.
    func terminationReply() -> NSApplication.TerminateReply? {
        switch self.quit {
        case .approved: return nil
        case .working: return .terminateCancel
        case .none: break
        }
        if self.pauseState == .resuming {
            self.quit = .working
            self.waitForSettledPause { [weak self] in
                self?.quit = .none
                self?.terminate()
            }
            return .terminateCancel
        }
        guard AgentQuitPrompt.isNeeded(for: self.pauseState) else { return nil }
        switch self.askBeforeQuit(self.pauseState) {
        case .cancel:
            return .terminateCancel
        case .resumeAndQuit:
            self.quit = .working
            self.resumeThenQuit()
            return .terminateCancel
        case .keepPausedAndQuit:
            self.quit = .working
            self.keepPausedThenQuit()
            return .terminateCancel
        }
    }

    private func resumeThenQuit() {
        let generation = self.beginOperation(.resuming)
        let engine = self.engine
        Task { @MainActor [weak self] in
            guard let self else { return }
            let state = await Self.value(within: self.resumeBeforeQuitTimeout) { await engine.resume() }
            if let state {
                self.finishOperation(generation, state: state)
            }
            if state == .running {
                self.approveQuit()
            } else {
                // Partial or too slow: the journal still holds what is frozen. Say so before going on.
                self.quitHitProblem(.resumeIncomplete)
            }
        }
    }

    private func keepPausedThenQuit() {
        guard let handler = self.engine as? AgentPauseQuitHandling else {
            self.quitHitProblem(.keepPausedNotSaved)
            return
        }
        Task { @MainActor [weak self] in
            guard let self else { return }
            let saved = await Self.value(within: self.resumeBeforeQuitTimeout) { await handler.keepPausedForQuit() }
            if saved == true {
                self.approveQuit()
            } else {
                self.quitHitProblem(.keepPausedNotSaved)
            }
        }
    }

    private func quitHitProblem(_ problem: QuitProblem) {
        if self.askAfterQuitProblem(problem) {
            self.approveQuit()
        } else {
            self.quit = .none
            // Show whatever the engine now knows, for example a partial resume.
            self.reconcileWithEngine()
        }
    }

    private func approveQuit() {
        self.quit = .approved
        self.terminate()
    }

    /// Runs `done` once the pause state is no longer resuming (or pausing), checking every few hundred milliseconds.
    private func waitForSettledPause(_ done: @escaping @MainActor () -> Void) {
        Task { @MainActor [weak self] in
            while let self, self.pauseState == .resuming || self.pauseState == .pausing {
                try? await Task.sleep(for: .milliseconds(200))
            }
            done()
        }
    }

    /// `work`'s result, or nil when it takes longer than `timeout`. The work itself keeps running.
    static func value<T: Sendable>(
        within timeout: TimeInterval,
        of work: @escaping @Sendable () async -> T) async -> T?
    {
        let finished = OSAllocatedUnfairLock(initialState: false)
        return await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            @Sendable func finish(_ value: T?) {
                let first = finished.withLock { done in
                    defer { done = true }
                    return !done
                }
                if first { continuation.resume(returning: value) }
            }
            Task { finish(await work()) }
            Task {
                try? await Task.sleep(for: .seconds(timeout))
                finish(nil)
            }
        }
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

    static func runQuitProblemAlert(_ problem: QuitProblem) -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        switch problem {
        case .resumeIncomplete:
            alert.messageText = L("dock_agents_quit_resume_failed_title")
            alert.informativeText = L("dock_agents_quit_resume_failed_message")
        case .keepPausedNotSaved:
            alert.messageText = L("dock_agents_quit_keep_failed_title")
            alert.informativeText = L("dock_agents_quit_keep_failed_message")
        }
        alert.addButton(withTitle: L("dock_agents_quit_anyway"))
        let stay = alert.addButton(withTitle: L("dock_agents_quit_dont"))
        stay.keyEquivalent = "\u{1b}"
        NSApp.activate()
        return alert.runModal() == .alertFirstButtonReturn
    }

    static func runPauseErrorAlert(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = DockAgentsText.string("dock_agents_pause_error_title")
        alert.informativeText = message
        NSApp.activate()
        alert.runModal()
    }

    static func performOnRunLoop(_ action: @escaping @MainActor () -> Void) {
        RunLoop.main.perform(inModes: [.default]) {
            MainActor.assumeIsolated { action() }
        }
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

/// Tells its owner when AppKit closes a menu.
@MainActor
private final class MenuCloseObserver: NSObject, NSMenuDelegate {
    private let onClose: @MainActor () -> Void

    init(onClose: @escaping @MainActor () -> Void) {
        self.onClose = onClose
    }

    nonisolated func menuDidClose(_ menu: NSMenu) {
        MainActor.assumeIsolated {
            self.onClose()
        }
    }
}
