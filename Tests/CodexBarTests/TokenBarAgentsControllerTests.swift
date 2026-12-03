import AppKit
import Foundation
import Testing
import TokenBarDock
@testable import CodexBar

/// The app's Orca agents controller with a fake feed, pause engine, Orca and panel: no socket, no process, no signal,
/// no alert. Names are made up.
@MainActor
struct TokenBarAgentsControllerTests {
    // MARK: - Fakes

    @MainActor
    final class FakeFeed: OrcaAgentFeeding, OrcaAgentReadingProviding {
        var reading: OrcaAgentMonitor.Reading = .none
        var starts = 0
        var stops = 0
        var refreshes = 0
        var onUpdate: (@MainActor (OrcaAgentsSnapshot, OrcaAgentsPeak) -> Void)?

        func start(onUpdate: @escaping @MainActor (OrcaAgentsSnapshot, OrcaAgentsPeak) -> Void) {
            self.starts += 1
            self.onUpdate = onUpdate
        }

        func stop() {
            self.stops += 1
            self.onUpdate = nil
        }

        func refreshNow() {
            self.refreshes += 1
        }

        func send(_ snapshot: OrcaAgentsSnapshot, peak: OrcaAgentsPeak = .none) {
            self.onUpdate?(snapshot, peak)
        }
    }

    class FakeEngine: AgentPausing, @unchecked Sendable {
        private let lock = NSLock()
        private var _calls: [String] = []
        private var _state: AgentPauseState
        private var _plan: AgentPausePlan
        let pauseFails: Bool
        /// Thrown by `pause(_:duration:)`, after moving to `stateAfterFailure` when set.
        var pauseError: (any Error)?
        var stateAfterFailure: AgentPauseState?
        /// What `resume()` ends in, and how long it takes.
        var resumeResult: AgentPauseState = .running
        var resumeDelay: Duration?

        init(
            state: AgentPauseState = .running,
            plan: AgentPausePlan = FakeEngine.samplePlan,
            pauseFails: Bool = false)
        {
            self._state = state
            self._plan = plan
            self.pauseFails = pauseFails
        }

        static let samplePlan = AgentPausePlan(
            targets: [AgentPauseTarget(
                id: "1-1",
                kind: .claude,
                workspaceName: "harbor-fix",
                isTerminalAgent: false,
                processCount: 3,
                cpuPercent: 120,
                residentBytes: 1_073_741_824)],
            takenAt: Date(timeIntervalSince1970: 1_800_000_000))

        var calls: [String] {
            self.lock.withLock { self._calls }
        }

        var state: AgentPauseState {
            get { self.lock.withLock { self._state } }
            set { self.lock.withLock { self._state = newValue } }
        }

        var planToReturn: AgentPausePlan {
            get { self.lock.withLock { self._plan } }
            set { self.lock.withLock { self._plan = newValue } }
        }

        func record(_ call: String) {
            self.lock.withLock { self._calls.append(call) }
        }

        func count(_ call: String) -> Int {
            self.calls.count { $0 == call }
        }

        func plan() async -> AgentPausePlan {
            self.record("plan")
            return self.planToReturn
        }

        func pause(_ plan: AgentPausePlan, duration: AgentPauseDuration) async throws -> AgentPauseState {
            self.record("pause \(duration) \(plan.targets.map(\.id).joined(separator: ","))")
            if self.pauseFails { throw CancellationError() }
            if let error = self.pauseError {
                if let failed = self.stateAfterFailure { self.state = failed }
                throw error
            }
            let state = AgentPauseState.paused(
                since: Date(timeIntervalSince1970: 1_800_000_000),
                resumesAt: nil,
                agentCount: plan.targets.count)
            self.state = state
            return state
        }

        func resume() async -> AgentPauseState {
            self.record("resume")
            if let delay = self.resumeDelay {
                try? await Task.sleep(for: delay)
            }
            let result = self.resumeResult
            self.state = result
            return result
        }

        func currentState() async -> AgentPauseState {
            self.record("currentState")
            return self.state
        }
    }

    final class QuitAwareEngine: FakeEngine, AgentPauseQuitHandling, @unchecked Sendable {
        var keepFails = false

        func keepPausedForQuit() async -> Bool {
            self.record("keepPausedForQuit")
            return !self.keepFails
        }
    }

    /// Reports its own state changes, like the real engine when a timed pause ends.
    final class ReportingEngine: FakeEngine, AgentPauseStateReporting, @unchecked Sendable {
        private let observerLock = NSLock()
        private var observer: (@Sendable (AgentPauseState) -> Void)?

        func setStateObserver(_ observer: (@Sendable (AgentPauseState) -> Void)?) async {
            self.record(observer == nil ? "observer off" : "observer on")
            self.observerLock.withLock { self.observer = observer }
        }

        /// Changes state behind the controller's back and reports it.
        func emit(_ state: AgentPauseState) {
            self.state = state
            let observer = self.observerLock.withLock { self.observer }
            observer?(state)
        }
    }

    @MainActor
    final class FakeOrca: TokenBarOrcaOpening {
        var isOrcaInstalled = true
        var isOrcaRunning = true
        var opened: [String] = []
        var orcaOpened = 0

        func openAgent(_ agent: OrcaAgent) {
            self.opened.append(agent.id)
        }

        func openOrca() {
            self.orcaOpened += 1
        }
    }

    @MainActor
    final class FakePanel: TokenBarAgentsPanel {
        var menus: [NSMenu] = []
        /// True leaves each menu "open" until the test closes it, as a user would by choosing or dismissing.
        var keepsMenusOpen = false

        func popUp(menu: NSMenu) -> DockMenuPopUpResult {
            self.menus.append(menu)
            return DockMenuPopUpResult(
                shown: self.keepsMenusOpen, choseItem: false, inputEvents: 0, itemChanges: 0, duration: 0)
        }

        func close(_ menu: NSMenu?) {
            guard let menu else { return }
            menu.delegate?.menuDidClose?(menu)
        }
    }

    @MainActor
    final class Harness {
        let feed = FakeFeed()
        let engine: FakeEngine
        let orca = FakeOrca()
        let panel = FakePanel()
        var settings = TokenBarAgentsSettings(showsAgents: true, includesEnded: true)
        var now = Date(timeIntervalSince1970: 1_800_000_000)
        var changes = 0
        var quitChoice: AgentQuitPrompt.Choice = .cancel
        var prompts = 0
        var terminations = 0
        var announcements: [String] = []
        var settingsOpened = 0
        var problems: [TokenBarAgentsController.QuitProblem] = []
        var quitAnyway = true
        var pauseErrors: [String] = []
        var canPause = true
        let workspaces = OrcaWorkspaceDirectory()
        lazy var controller = TokenBarAgentsController(
            feed: self.feed,
            engine: self.engine,
            workspaces: self.workspaces,
            canPause: self.canPause,
            orca: self.orca,
            panel: self.panel,
            settings: { [unowned self] in self.settings },
            setShowsAgents: { [unowned self] in self.settings.showsAgents = $0 },
            openSettings: { [unowned self] in self.settingsOpened += 1 },
            onChange: { [unowned self] in self.changes += 1 },
            now: { [unowned self] in self.now },
            askBeforeQuit: { [unowned self] _ in
                self.prompts += 1
                return self.quitChoice
            },
            terminate: { [unowned self] in self.terminations += 1 },
            announce: { [unowned self] in self.announcements.append($0) },
            askAfterQuitProblem: { [unowned self] problem in
                self.problems.append(problem)
                return self.quitAnyway
            },
            scheduleAfterMenus: { action in Task { @MainActor in action() } },
            showPauseError: { [unowned self] in self.pauseErrors.append($0) })

        init(engine: FakeEngine = FakeEngine()) {
            self.engine = engine
        }
    }

    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    static func agent(_ id: String, _ state: OrcaAgentState, unread: Bool = true) -> OrcaAgent {
        OrcaAgent(
            id: id,
            kind: .codex,
            state: state,
            since: Self.now.addingTimeInterval(-120),
            unread: unread,
            surface: .chat,
            isOrchestrationWorker: false,
            workspace: OrcaWorkspaceRef(
                displayName: "harbor-fix",
                projectName: "Lighthouse",
                activationSelector: nil,
                isFolderWorkspace: false))
    }

    static func snapshot(_ agents: [OrcaAgent], status: OrcaFeedStatus = .ready) -> OrcaAgentsSnapshot {
        OrcaAgentsSnapshot(status: status, agents: agents, takenAt: Self.now)
    }

    /// Lets the controller's engine tasks finish.
    static func settle(until condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    // MARK: - Summary

    @Test
    func `the summary merges counts, peak and attention into the usage snapshot`() async {
        let harness = Harness()
        harness.controller.start()
        #expect(harness.feed.starts == 1)
        #expect(harness.controller.summary == nil)

        let peakAt = Self.now.addingTimeInterval(-3600)
        harness.feed.send(
            Self.snapshot([
                Self.agent("w", .working),
                Self.agent("q", .needsAnswer),
                Self.agent("f", .failed),
                Self.agent("s", .stopped, unread: false),
            ]),
            peak: OrcaAgentsPeak(count: 5, at: peakAt))
        let summary = harness.controller.summary

        #expect(summary?.status == .ready)
        #expect(summary?.activeCount == 2)
        #expect(summary?.peakToday == 5)
        #expect(summary?.peakAt == peakAt)
        #expect(summary?.attention.map(\.id) == ["q", "f"])
        #expect(summary?.pause == .running)
        #expect(harness.changes > 0)

        harness.settings.includesEnded = false
        #expect(harness.controller.summary?.attention.map(\.id) == ["q"])
    }

    @Test
    func `the section is hidden when switched off or orca is not installed`() {
        let harness = Harness()
        harness.settings.showsAgents = false
        harness.controller.start()
        #expect(harness.feed.starts == 0)
        #expect(harness.controller.summary == nil)

        harness.settings.showsAgents = true
        harness.controller.settingsChanged()
        harness.feed.send(.unavailable(.notInstalled, at: Self.now))
        #expect(harness.controller.summary == nil)

        harness.settings.showsAgents = false
        harness.controller.settingsChanged()
        #expect(harness.feed.stops == 1)
    }

    @Test
    func `a pause restored at launch shows even with the section off`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let harness = Harness(engine: FakeEngine(state: paused))
        harness.settings.showsAgents = false
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }

        #expect(harness.controller.pauseState == paused)
        #expect(harness.controller.summary?.pause == paused)
        // The feed runs while paused, so the panel can say what is frozen.
        #expect(harness.feed.starts == 1)
        #expect(harness.controller.contextMenuItems().map(\.title)
            == ["Show Orca Agents", "Resume All Agents", "Open Orca"])
    }

    // MARK: - Clicks

    @Test
    func `a click on the section refreshes and opens the agents menu`() {
        let harness = Harness()
        harness.controller.start()
        harness.feed.send(Self.snapshot([Self.agent("q", .needsAnswer)]))
        harness.controller.handleClick(.agents)

        #expect(harness.feed.refreshes == 1)
        #expect(harness.panel.menus.map(\.title) == ["Orca Agents"])
        let row = harness.panel.menus.first?.items.first { $0.title == "Lighthouse / harbor-fix" }
        if let row, let action = row.action, let target = row.target as? NSObject {
            target.perform(action, with: row)
        }
        #expect(harness.orca.opened == ["q"])
    }

    @Test
    func `the pause glyph opens the pause menu with a fresh plan`() async {
        let harness = Harness()
        harness.controller.start()
        harness.controller.handleClick(.pauseButton)
        await Self.settle { harness.engine.calls.contains("plan") }

        #expect(harness.engine.calls.contains("plan"))
        #expect(harness.panel.menus.map(\.title) == ["Pause All Agents"])
    }

    @Test
    func `choosing a duration pauses with the plan shown, and the resume control resumes at once`() async {
        let harness = Harness()
        harness.controller.start()
        harness.controller.pause(FakeEngine.samplePlan, duration: .minutes(45))
        #expect(harness.controller.pauseState == .pausing)
        await Self.settle { harness.controller.pauseState.isPaused }
        #expect(harness.engine.calls.contains("pause minutes(45) 1-1"))
        #expect(harness.controller.summary?.pause.isPaused == true)

        harness.controller.handleClick(.resumeButton)
        #expect(harness.controller.pauseState == .resuming)
        await Self.settle { harness.controller.pauseState == .running }
        #expect(harness.engine.calls.contains("resume"))
        #expect(harness.panel.menus.isEmpty)
    }

    @Test
    func `a pause that froze nothing stays running and says why`() async {
        let harness = Harness(engine: FakeEngine(pauseFails: true))
        harness.controller.start()
        harness.controller.pause(FakeEngine.samplePlan, duration: .untilResumed)
        await Self.settle { harness.controller.pauseState != .pausing }

        #expect(harness.controller.pauseState == .running)
        #expect(harness.pauseErrors == ["Agents could not be paused."])
        #expect(harness.controller.terminationReply() == nil)

        // The engine's own refusals are explained in its words, translated.
        let refusing = FakeEngine()
        refusing.pauseError = AgentPauseError.recoveryUnavailable
        let other = Harness(engine: refusing)
        other.controller.start()
        other.controller.pause(FakeEngine.samplePlan, duration: .untilResumed)
        await Self.settle { !other.pauseErrors.isEmpty }
        #expect(other.pauseErrors == [DockAgentsText.message(for: .recoveryUnavailable)])
        #expect(other.controller.pauseState == .running)
    }

    @Test
    func `a pause that froze some agents before failing shows the failure and offers resume`() async {
        let engine = FakeEngine()
        engine.pauseError = AgentPauseError.busy
        engine.stateAfterFailure = .failed(
            message: "Some agents could not be paused. Resume restarts the ones that were.")
        let harness = Harness(engine: engine)
        harness.controller.start()
        harness.controller.pause(FakeEngine.samplePlan, duration: .untilResumed)
        await Self.settle { harness.controller.pauseState != .pausing }

        #expect(harness.controller.pauseState
            == .failed(message: "Some agents could not be paused. Resume restarts the ones that were."))
        #expect(harness.pauseErrors.isEmpty)
        #expect(harness.controller.contextMenuItems().map(\.title).contains("Resume All Agents"))
    }

    @Test
    func `a build without the crash helper explains why it cannot pause`() async {
        let harness = Harness()
        harness.canPause = false
        harness.controller.start()
        harness.controller.pointerEnteredSection()
        await Self.settle { harness.controller.plan != nil }
        harness.controller.handleClick(.pauseButton)

        let menu = harness.panel.menus.first
        #expect(menu.map(Self.lines)?.contains { $0.hasPrefix("This build has no safety helper") } == true)
        #expect(menu?.items.first { $0.title == "Pause Until I Resume" }?.isEnabled == false)
    }

    @Test
    func `partial, held over and lost readings are shown honestly`() {
        let harness = Harness()
        harness.controller.start()
        harness.feed.reading = OrcaAgentMonitor.Reading(
            source: .socket, lastSuccessAt: Self.now, gap: .agents, isHeldOver: false)
        harness.feed.send(Self.snapshot([Self.agent("w", .working)]))
        var summary = harness.controller.summary
        #expect(summary?.isComplete == false)
        #expect(summary?.isDimmed == true)
        #expect(summary.map { DockAgentsFormatting.summary(for: $0, now: Self.now) }?
            .contains("Partial list: some agents could not be read") == true)
        harness.controller.handleClick(.agents)
        #expect(harness.panel.menus.last.map(Self.lines)?.contains("Partial list: some agents could not be read")
            == true)

        // A timeout while the last list stands is called slow, in the hover text and the menu.
        harness.feed.reading = OrcaAgentMonitor.Reading(
            source: .socket, lastSuccessAt: Self.now, isHeldOver: true, failure: .socket(.timedOut))
        harness.feed.send(OrcaAgentsSnapshot(
            status: .unreachable, agents: [Self.agent("w", .working)], takenAt: Self.now))
        summary = harness.controller.summary
        #expect(summary?.isSlow == true)
        #expect(summary.map { DockAgentsFormatting.summary(for: $0, now: Self.now) }?
            .hasPrefix("Orca was slow to answer.") == true)
        harness.controller.handleClick(.agents)
        #expect(harness.panel.menus.last.map(Self.lines)?.contains("Orca was slow to answer") == true)

        harness.feed.reading = OrcaAgentMonitor.Reading(
            source: .cli, lastSuccessAt: Self.now, isHeldOver: true)
        harness.feed.send(Self.snapshot([Self.agent("w", .working)]))
        summary = harness.controller.summary
        #expect(summary?.isHeldOver == true)
        #expect(summary?.isCountKnown == true)
        harness.controller.handleClick(.agents)
        #expect(harness.panel.menus.last.map(Self.lines)?.contains("Updated just now") == true)

        // Orca stopped answering and its last list was dropped: the count is unknown, not zero.
        harness.feed.reading = OrcaAgentMonitor.Reading(
            source: nil, lastSuccessAt: Self.now, isHeldOver: false, failure: .socket(.connectionClosed))
        harness.feed.send(.unavailable(.unreachable, at: Self.now))
        summary = harness.controller.summary
        #expect(summary?.isCountKnown == false)
    }

    @Test
    func `an empty plan pauses nothing`() {
        let harness = Harness()
        harness.controller.start()
        harness.controller.pause(AgentPausePlan(targets: [], takenAt: Self.now), duration: .untilResumed)
        #expect(harness.controller.pauseState == .running)
    }

    // MARK: - Context menu

    @Test
    func `the context menu offers the toggle, pause and open orca, and resume survives orca leaving`() async {
        let harness = Harness()
        harness.controller.start()
        let items = harness.controller.contextMenuItems()
        #expect(items.map(\.title) == ["Show Orca Agents", "Pause All Agents…", "Open Orca"])
        #expect(items.first?.state == .on)
        // Nothing is paused, so the widget strip's menu gains no agents items.
        #expect(harness.controller.contextMenuItems(resumeOnly: true).isEmpty)

        if let toggle = items.first, let action = toggle.action, let target = toggle.target as? NSObject {
            target.perform(action, with: toggle)
        }
        #expect(harness.settings.showsAgents == false)

        harness.controller.pause(FakeEngine.samplePlan, duration: .untilResumed)
        await Self.settle { harness.controller.pauseState.isPaused }
        // The widget strip's menu offers only Resume.
        #expect(harness.controller.contextMenuItems(resumeOnly: true).map(\.title) == ["Resume All Agents"])
        harness.orca.isOrcaInstalled = false
        #expect(harness.controller.contextMenuItems().map(\.title) == ["Resume All Agents"])
    }

    // MARK: - Reminder and deadline

    @Test
    func `an untimed pause announces the reminder once after forty five minutes`() async {
        let harness = Harness()
        harness.controller.start()
        harness.controller.pause(FakeEngine.samplePlan, duration: .untilResumed)
        await Self.settle { harness.controller.pauseState.isPaused }

        harness.now = Self.now.addingTimeInterval(44 * 60)
        harness.controller.tick()
        #expect(harness.announcements.isEmpty)

        harness.now = Self.now.addingTimeInterval(46 * 60)
        harness.controller.tick()
        harness.controller.tick()
        #expect(harness.announcements == ["Still paused after 46 min. Resume when you're ready."])
    }

    @Test
    func `a timed pause past its end is resumed if the engine missed it`() async {
        let timed = AgentPauseState.paused(
            since: Self.now,
            resumesAt: Self.now.addingTimeInterval(15 * 60),
            agentCount: 1)
        let harness = Harness(engine: FakeEngine(state: timed))
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == timed }

        harness.now = Self.now.addingTimeInterval(16 * 60)
        harness.controller.tick()
        await Self.settle { harness.controller.pauseState == .running }
        #expect(harness.engine.calls.contains("resume"))
    }

    // MARK: - Quitting

    @Test
    func `quitting while running asks nothing`() {
        let harness = Harness()
        harness.controller.start()
        #expect(harness.controller.terminationReply() == nil)
        #expect(harness.prompts == 0)
    }

    @Test
    func `cancel keeps the app running and the agents paused`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let harness = Harness(engine: FakeEngine(state: paused))
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }

        harness.quitChoice = .cancel
        #expect(harness.controller.terminationReply() == .terminateCancel)
        #expect(harness.prompts == 1)
        #expect(!harness.engine.calls.contains("resume"))
        #expect(harness.terminations == 0)
    }

    @Test
    func `resume and quit resumes first, then quits through the normal path`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let harness = Harness(engine: FakeEngine(state: paused))
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }

        harness.quitChoice = .resumeAndQuit
        #expect(harness.controller.terminationReply() == .terminateCancel)
        await Self.settle { harness.terminations > 0 }
        #expect(harness.engine.calls.contains("resume"))
        #expect(harness.terminations == 1)
        // The second pass through the quit path goes straight on.
        #expect(harness.controller.terminationReply() == nil)
        #expect(harness.prompts == 1)
    }

    @Test
    func `keep paused and quit tells an engine that cares, then quits`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let aware = Harness(engine: QuitAwareEngine(state: paused))
        aware.controller.start()
        await Self.settle { aware.controller.pauseState == paused }
        aware.quitChoice = .keepPausedAndQuit
        #expect(aware.controller.terminationReply() == .terminateCancel)
        await Self.settle { aware.terminations > 0 }
        #expect(aware.engine.calls.contains("keepPausedForQuit"))
        #expect(!aware.engine.calls.contains("resume"))

        let plain = Harness(engine: FakeEngine(state: paused))
        plain.controller.start()
        await Self.settle { plain.controller.pauseState == paused }
        // An engine that cannot keep agents paused across a quit: the user decides, and Don't Quit stays.
        plain.quitChoice = .keepPausedAndQuit
        plain.quitAnyway = false
        #expect(plain.controller.terminationReply() == .terminateCancel)
        await Self.settle { !plain.problems.isEmpty }
        #expect(plain.problems == [.keepPausedNotSaved])
        #expect(plain.terminations == 0)
        #expect(!plain.engine.calls.contains("resume"))
    }

    // MARK: - End-to-end flows

    static func lines(_ menu: NSMenu) -> [String] {
        menu.items.map { $0.title.replacingOccurrences(of: "\n", with: " ") }
    }

    static func choose(_ title: String, in menu: NSMenu?) {
        guard let item = menu?.items.first(where: { $0.title == title }), let action = item.action,
              let target = item.target as? NSObject
        else {
            Issue.record("no item \(title)")
            return
        }
        target.perform(action, with: item)
    }

    @Test
    func `launch with a journal restores the pause, listens to the engine and keeps resume reachable`() async {
        let failed = AgentPauseState.failed(message: "Some agents could not be resumed.")
        let engine = ReportingEngine(state: failed)
        let harness = Harness(engine: engine)
        harness.settings.showsAgents = false
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == failed }

        #expect(engine.calls.contains("observer on"))
        #expect(harness.controller.summary?.pause == failed)
        #expect(harness.feed.starts == 1)
        #expect(harness.controller.contextMenuItems().map(\.title).contains("Resume All Agents"))
        // A quit now asks first.
        harness.quitChoice = .cancel
        #expect(harness.controller.terminationReply() == .terminateCancel)
        #expect(harness.prompts == 1)

        harness.controller.stop()
        await Self.settle { engine.calls.contains("observer off") }
        #expect(engine.calls.contains("observer off"))
    }

    @Test
    func `the pause glyph opens the menu at once and the plan fills it in while open`() async {
        let harness = Harness()
        harness.panel.keepsMenusOpen = true
        harness.controller.start()
        harness.controller.handleClick(.pauseButton)

        let menu = harness.panel.menus.first
        #expect(menu.map(Self.lines)?.first == "Checking agents…")
        #expect(menu?.items.first { $0.title == "Pause Until I Resume" }?.isEnabled == false)
        await Self.settle { menu.map(Self.lines)?.first?.hasPrefix("Pause 1 agent") == true }
        #expect(menu.map(Self.lines)?.first == "Pause 1 agent · 120% CPU · 1.0 GB")
        #expect(menu?.items.first { $0.title == "Pause Until I Resume" }?.isEnabled == true)

        // A second click while it is open opens nothing more.
        harness.controller.handleClick(.pauseButton)
        #expect(harness.panel.menus.count == 1)

        Self.choose("Pause Until I Resume", in: menu)
        harness.panel.close(menu)
        await Self.settle { harness.controller.pauseState.isPaused }
        #expect(harness.engine.calls.contains("pause untilResumed 1-1"))
        harness.controller.handleClick(.pauseButton)
        #expect(harness.panel.menus.count == 2)
    }

    @Test
    func `a measured plan opens the menu filled in, and the pointer measures ahead`() async {
        let harness = Harness()
        harness.controller.start()
        harness.controller.pointerEnteredSection()
        await Self.settle { harness.controller.plan != nil }
        // Passing over the section again soon after does not measure again.
        harness.controller.pointerEnteredSection()
        #expect(harness.engine.count("plan") == 1)

        harness.controller.handleClick(.pauseButton)
        #expect(harness.panel.menus.first.map(Self.lines)?.first == "Pause 1 agent · 120% CPU · 1.0 GB")
    }

    @Test
    func `pause all from the agents menu and from the context menu opens the pause menu`() async {
        let harness = Harness()
        harness.controller.start()
        harness.feed.send(Self.snapshot([Self.agent("w", .working)]))
        harness.controller.handleClick(.agents)
        // Opening the Agents menu measures the plan for the pause menu it leads to.
        await Self.settle { harness.engine.count("plan") == 1 }
        #expect(harness.engine.count("plan") == 1)
        Self.choose("Pause All Agents…", in: harness.panel.menus.first)
        await Self.settle { harness.panel.menus.count == 2 }
        #expect(harness.panel.menus.last?.title == "Pause All Agents")

        let pause = harness.controller.contextMenuItems().first { $0.title == "Pause All Agents…" }
        if let pause, let action = pause.action, let target = pause.target as? NSObject {
            target.perform(action, with: pause)
        }
        await Self.settle { harness.panel.menus.count == 3 }
        #expect(harness.panel.menus.last?.title == "Pause All Agents")
        Self.choose("Pause for 45 Minutes", in: harness.panel.menus.last)
        await Self.settle { harness.controller.pauseState.isPaused }
        #expect(harness.engine.calls.contains("pause minutes(45) 1-1"))
    }

    @Test
    func `a timed pause that ends by itself updates the panel`() async {
        let engine = ReportingEngine()
        let harness = Harness(engine: engine)
        harness.controller.start()
        await Self.settle { engine.calls.contains("observer on") }
        harness.feed.send(Self.snapshot([Self.agent("w", .working)]))
        harness.controller.pause(FakeEngine.samplePlan, duration: .minutes(15))
        await Self.settle { harness.controller.pauseState.isPaused }
        let changes = harness.changes

        // The engine's deadline passes: it resumes on its own and says so.
        engine.emit(.resuming)
        engine.emit(.running)
        await Self.settle { harness.controller.pauseState == .running }
        #expect(harness.controller.summary?.pause == .running)
        #expect(harness.changes > changes)
        #expect(!engine.calls.contains("resume"))
    }

    @Test
    func `the helper resuming behind the app's back is noticed on the next tick`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let harness = Harness(engine: FakeEngine(state: paused))
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }

        harness.engine.state = .running
        harness.controller.tick()
        await Self.settle { harness.controller.pauseState == .running }
        #expect(harness.controller.pauseState == .running)
        #expect(harness.controller.terminationReply() == nil)
    }

    @Test
    func `resume works from the panel and from the context menu, once`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let harness = Harness(engine: FakeEngine(state: paused))
        harness.engine.resumeDelay = .milliseconds(50)
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }

        harness.controller.handleClick(.resumeButton)
        // A second click while resuming does nothing.
        harness.controller.handleClick(.resumeButton)
        #expect(harness.controller.contextMenuItems().map(\.title).contains("Resuming Agents…"))
        await Self.settle { harness.controller.pauseState == .running }
        #expect(harness.engine.count("resume") == 1)

        harness.engine.state = paused
        harness.controller.reconcileWithEngine()
        await Self.settle { harness.controller.pauseState == paused }
        let resume = harness.controller.contextMenuItems().first { $0.title == "Resume All Agents" }
        if let resume, let action = resume.action, let target = resume.target as? NSObject {
            target.perform(action, with: resume)
        }
        await Self.settle { harness.controller.pauseState == .running }
        #expect(harness.engine.count("resume") == 2)
    }

    @Test
    func `orca quitting while agents are paused resumes them`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let harness = Harness(engine: FakeEngine(state: paused))
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }
        harness.feed.send(Self.snapshot([Self.agent("w", .working)]))
        #expect(!harness.engine.calls.contains("resume"))

        harness.feed.send(.unavailable(.notRunning, at: Self.now))
        await Self.settle { harness.controller.pauseState == .running }
        #expect(harness.engine.count("resume") == 1)

        // Orca not running at launch is not a quit: nothing is resumed.
        let later = Harness(engine: FakeEngine(state: paused))
        later.controller.start()
        await Self.settle { later.controller.pauseState == paused }
        later.feed.send(.unavailable(.notRunning, at: Self.now))
        #expect(!later.engine.calls.contains("resume"))
    }

    @Test
    func `resume and quit that leaves agents frozen asks before quitting`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let harness = Harness(engine: FakeEngine(state: paused))
        let partial = AgentPauseState.failed(message: "Some agents could not be resumed.")
        harness.engine.resumeResult = partial
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }

        harness.quitChoice = .resumeAndQuit
        harness.quitAnyway = false
        #expect(harness.controller.terminationReply() == .terminateCancel)
        // A second quit while the first is being carried out neither asks nor quits.
        #expect(harness.controller.terminationReply() == .terminateCancel)
        await Self.settle { !harness.problems.isEmpty }
        #expect(harness.problems == [.resumeIncomplete])
        #expect(harness.terminations == 0)
        #expect(harness.prompts == 1)
        #expect(harness.controller.pauseState == partial)

        // Asked again, the user quits anyway.
        harness.quitAnyway = true
        #expect(harness.controller.terminationReply() == .terminateCancel)
        await Self.settle { harness.terminations > 0 }
        #expect(harness.problems == [.resumeIncomplete, .resumeIncomplete])
        #expect(harness.controller.terminationReply() == nil)
    }

    @Test
    func `resume and quit that takes too long asks instead of quitting silently`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let harness = Harness(engine: FakeEngine(state: paused))
        harness.engine.resumeDelay = .seconds(2)
        harness.controller.resumeBeforeQuitTimeout = 0.05
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }

        harness.quitChoice = .resumeAndQuit
        harness.quitAnyway = true
        #expect(harness.controller.terminationReply() == .terminateCancel)
        await Self.settle { harness.terminations > 0 }
        #expect(harness.problems == [.resumeIncomplete])
        #expect(harness.terminations == 1)
    }

    @Test
    func `keep paused and quit that cannot be recorded asks before quitting`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let engine = QuitAwareEngine(state: paused)
        engine.keepFails = true
        let harness = Harness(engine: engine)
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }

        harness.quitChoice = .keepPausedAndQuit
        harness.quitAnyway = true
        #expect(harness.controller.terminationReply() == .terminateCancel)
        await Self.settle { harness.terminations > 0 }
        #expect(harness.problems == [.keepPausedNotSaved])
        #expect(engine.calls.contains("keepPausedForQuit"))
        #expect(!engine.calls.contains("resume"))
    }

    @Test
    func `a quit while agents are resuming waits, then asks only if something stayed frozen`() async {
        let paused = AgentPauseState.paused(since: Self.now, resumesAt: nil, agentCount: 2)
        let harness = Harness(engine: FakeEngine(state: paused))
        harness.engine.resumeDelay = .milliseconds(100)
        harness.controller.start()
        await Self.settle { harness.controller.pauseState == paused }

        harness.controller.resumeAll()
        #expect(harness.controller.pauseState == .resuming)
        #expect(harness.controller.terminationReply() == .terminateCancel)
        await Self.settle { harness.terminations > 0 }
        // The resume finished, so the quit went on without a prompt.
        #expect(harness.terminations == 1)
        #expect(harness.prompts == 0)
    }

    @Test
    func `a result that arrives after stop is dropped`() async {
        let harness = Harness()
        harness.engine.resumeDelay = .milliseconds(100)
        harness.controller.start()
        harness.controller.pause(FakeEngine.samplePlan, duration: .untilResumed)
        await Self.settle { harness.controller.pauseState.isPaused }
        harness.controller.resumeAll()
        harness.controller.stop()
        try? await Task.sleep(for: .milliseconds(250))
        #expect(harness.controller.pauseState == .resuming)
    }

    @Test
    func `the feed's workspace folders name agents in the pause plan`() {
        let harness = Harness()
        harness.controller.start()
        var agent = Self.agent("w", .working)
        agent.workspace.path = OrcaWorkspaceFolder("/Users/example/harbor")
        harness.feed.send(Self.snapshot([agent]))
        #expect(harness.workspaces.name(forWorkingDirectory: "/Users/example/harbor/Sources") == "harbor-fix")
    }

    // MARK: - Settings

    @Test
    func `orca agents default on only when orca is installed, and a saved choice wins`() throws {
        let suite = "TokenBarAgentsControllerTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(TokenBarDockSettings(defaults: defaults, isOrcaInstalled: { true }).showsOrcaAgents)
        #expect(!TokenBarDockSettings(defaults: defaults, isOrcaInstalled: { false }).showsOrcaAgents)
        #expect(TokenBarDockSettings(defaults: defaults, isOrcaInstalled: { false }).includesEndedOrcaAgents)

        let settings = TokenBarDockSettings(defaults: defaults, isOrcaInstalled: { true })
        settings.showsOrcaAgents = false
        settings.includesEndedOrcaAgents = false
        let reloaded = TokenBarDockSettings(defaults: defaults, isOrcaInstalled: { true })
        #expect(!reloaded.showsOrcaAgents)
        #expect(!reloaded.includesEndedOrcaAgents)
    }

    @Test
    func `the attention highlight is on by default and a saved choice wins`() throws {
        let suite = "TokenBarAgentsControllerTests-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        #expect(TokenBarDockSettings(defaults: defaults, isOrcaInstalled: { true }).highlightsOrcaAttention)
        #expect(defaults.object(forKey: TokenBarDockSettings.highlightsOrcaAttentionKey) == nil)

        let settings = TokenBarDockSettings(defaults: defaults, isOrcaInstalled: { true })
        settings.highlightsOrcaAttention = false
        #expect(!TokenBarDockSettings(defaults: defaults, isOrcaInstalled: { true }).highlightsOrcaAttention)
    }
}

// MARK: - The right-click Pause item

extension TokenBarAgentsControllerTests {
    @Test
    func `pause is disabled while orca is not running, and resume never is`() async {
        let harness = Harness()
        func pauseItem() -> NSMenuItem? {
            harness.controller.contextMenuItems().first { $0.title == "Pause All Agents…" }
        }
        // No reading yet: whether Orca runs decides.
        harness.orca.isOrcaRunning = false
        #expect(pauseItem()?.isEnabled == false)
        harness.orca.isOrcaRunning = true
        #expect(pauseItem()?.isEnabled == true)

        harness.controller.start()
        harness.feed.send(Self.snapshot([]))
        #expect(pauseItem()?.isEnabled == true)
        harness.feed.send(.unavailable(.notRunning, at: Self.now))
        #expect(pauseItem()?.isEnabled == false)
        harness.feed.send(.unavailable(.formatChanged, at: Self.now))
        #expect(pauseItem()?.isEnabled == false)
        harness.feed.send(.unavailable(.unreachable, at: Self.now))
        #expect(pauseItem()?.isEnabled == true)

        // The panel's menu keeps it disabled once it is up to date.
        harness.feed.send(.unavailable(.notRunning, at: Self.now))
        let menu = TokenBarDockContextMenu.make(
            for: .usage,
            preferences: DockPanelPreferences(),
            dockEdge: .bottom,
            items: (leading: [], agents: harness.controller.contextMenuItems()),
            actions: TokenBarDockContextMenu.Actions(refreshNow: {}, change: { _ in }, openSettings: {}, quit: {}))
        menu.update()
        #expect(menu.items.first { $0.title == "Pause All Agents…" }?.isEnabled == false)
        #expect(menu.items.first { $0.title == "Dock Settings…" }?.isEnabled == true)

        harness.controller.pause(FakeEngine.samplePlan, duration: .untilResumed)
        await Self.settle { harness.controller.pauseState.isPaused }
        harness.orca.isOrcaRunning = false
        let resume = harness.controller.contextMenuItems().first { $0.title == "Resume All Agents" }
        #expect(resume?.isEnabled == true)
    }
}
