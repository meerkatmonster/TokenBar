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
    final class FakeFeed: OrcaAgentFeeding {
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
        let plan: AgentPausePlan
        let pauseFails: Bool

        init(
            state: AgentPauseState = .running,
            plan: AgentPausePlan = FakeEngine.samplePlan,
            pauseFails: Bool = false)
        {
            self._state = state
            self.plan = plan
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

        func record(_ call: String) {
            self.lock.withLock { self._calls.append(call) }
        }

        func plan() async -> AgentPausePlan {
            self.record("plan")
            return self.plan
        }

        func pause(_ plan: AgentPausePlan, duration: AgentPauseDuration) async throws -> AgentPauseState {
            self.record("pause \(duration)")
            if self.pauseFails { throw CancellationError() }
            let state = AgentPauseState.paused(
                since: Date(timeIntervalSince1970: 1_800_000_000),
                resumesAt: nil,
                agentCount: plan.targets.count)
            self.lock.withLock { self._state = state }
            return state
        }

        func resume() async -> AgentPauseState {
            self.record("resume")
            self.lock.withLock { self._state = .running }
            return .running
        }

        func currentState() async -> AgentPauseState {
            self.record("currentState")
            return self.lock.withLock { self._state }
        }
    }

    final class QuitAwareEngine: FakeEngine, AgentPauseQuitHandling, @unchecked Sendable {
        func keepPausedAfterQuit() async {
            self.record("keepPausedAfterQuit")
        }
    }

    @MainActor
    final class FakeOrca: TokenBarOrcaOpening {
        var isOrcaInstalled = true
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

        func popUp(menu: NSMenu) -> DockMenuPopUpResult {
            self.menus.append(menu)
            return .notShown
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
        lazy var controller = TokenBarAgentsController(
            feed: self.feed,
            engine: self.engine,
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
            announce: { [unowned self] in self.announcements.append($0) })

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
        await Self.settle { !harness.panel.menus.isEmpty }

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
        #expect(harness.engine.calls.contains("pause minutes(45)"))
        #expect(harness.controller.summary?.pause.isPaused == true)

        harness.controller.handleClick(.resumeButton)
        #expect(harness.controller.pauseState == .resuming)
        await Self.settle { harness.controller.pauseState == .running }
        #expect(harness.engine.calls.contains("resume"))
        #expect(harness.panel.menus.isEmpty)
    }

    @Test
    func `a pause that fails is reported and can still be resumed`() async {
        let harness = Harness(engine: FakeEngine(pauseFails: true))
        harness.controller.start()
        harness.controller.pause(FakeEngine.samplePlan, duration: .untilResumed)
        await Self.settle { harness.controller.pauseState != .pausing }

        #expect(harness.controller.pauseState == .failed(message: "Agents could not be paused"))
        #expect(harness.controller.contextMenuItems().map(\.title).contains("Resume All Agents"))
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

        if let toggle = items.first, let action = toggle.action, let target = toggle.target as? NSObject {
            target.perform(action, with: toggle)
        }
        #expect(harness.settings.showsAgents == false)

        harness.controller.pause(FakeEngine.samplePlan, duration: .untilResumed)
        await Self.settle { harness.controller.pauseState.isPaused }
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
        #expect(aware.engine.calls.contains("keepPausedAfterQuit"))
        #expect(!aware.engine.calls.contains("resume"))

        let plain = Harness(engine: FakeEngine(state: paused))
        plain.controller.start()
        await Self.settle { plain.controller.pauseState == paused }
        plain.quitChoice = .keepPausedAndQuit
        #expect(plain.controller.terminationReply() == nil)
        #expect(!plain.engine.calls.contains("resume"))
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
}
