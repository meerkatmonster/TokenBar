import Darwin
import Foundation
import Testing
@testable import TokenBarDock
import TokenBarPauseKit

/// Freezes and resumes a throwaway process tree this test starts itself, through the engine's real process table and
/// real `kill(2)` path. The allowlist is pointed at that tree only, so nothing else can be signalled.
@Suite(.serialized)
struct AgentPauseIntegrationTests {
    /// Starts `/bin/sh` with two `sleep` children and a subshell holding a third, and waits until all are running.
    private static func startThrowawayTree() throws -> (shell: Process, members: () -> [KernelProcess]) {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "sleep 300 & sleep 300 & (sleep 300; :) & wait"]
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        let pid = shell.processIdentifier
        let members = {
            let snapshot = AgentProcessSnapshot(KernelProcessTable.processes())
            guard let root = snapshot.process(pid) else { return [KernelProcess]() }
            return [root] + snapshot.descendants(of: root) { _ in false }
        }
        let deadline = Date().addingTimeInterval(5)
        while members().count < 5, Date() < deadline {
            usleep(20000)
        }
        return (shell, members)
    }

    private static func cleanUp(_ shell: Process, members: [KernelProcess]) {
        // Only processes this test started.
        for member in members.reversed() where KernelProcessTable.process(member.pid)?.startTime == member.startTime {
            kill(member.pid, SIGCONT)
            kill(member.pid, SIGKILL)
        }
        if shell.isRunning { shell.terminate() }
        shell.waitUntilExit()
    }

    private static func waitForState(_ pids: [KernelProcess], stopped: Bool) -> Bool {
        let deadline = Date().addingTimeInterval(3)
        while Date() < deadline {
            let states = pids.compactMap { KernelProcessTable.process($0.pid) }.map(\.isStopped)
            if states.count == pids.count, states.allSatisfy({ $0 == stopped }) { return true }
            usleep(10000)
        }
        return false
    }

    @Test
    func `a throwaway tree is frozen and resumed through the real signalling path`() async throws {
        let (shell, members) = try Self.startThrowawayTree()
        let tree = members()
        defer { Self.cleanUp(shell, members: tree) }
        try #require(tree.count == 5, "Expected sh, two sleeps, a subshell and its sleep")

        let directory = pauseTestDirectory("integration")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        let rootPID = shell.processIdentifier
        let finder = FixedLeaderFinder { snapshot in
            guard let root = snapshot.process(rootPID) else { return [] }
            return [AgentLeader(leader: root, shell: nil, kind: .other, isTerminal: false, excludedPathPrefixes: [])]
        }
        let engine = AgentPauseEngine(
            store: store,
            inspector: SystemAgentProcessInspector(),
            finder: finder,
            signals: KillSignalSender(),
            clock: SystemAgentPauseClock(),
            helper: nil,
            bootID: { KernelProcessTable.bootSessionID() },
            measureInterval: 0.1)

        let plan = await engine.plan()
        #expect(plan.targets.count == 1)
        #expect(plan.targets.first?.processCount == 5)
        #expect((plan.targets.first?.residentBytes ?? 0) > 0)

        let state = try await engine.pause(plan, duration: .untilResumed)
        #expect(state.isPaused)
        #expect(Self.waitForState(tree, stopped: true))
        guard case let .journal(journal) = store.readJournal() else {
            Issue.record("No journal while paused")
            return
        }
        #expect(Set(journal.processes.map(\.pid)) == Set(tree.map(\.pid)))
        #expect(journal.processes.first?.pid == rootPID)

        // A fresh engine (a relaunch) sees the pause.
        let relaunched = AgentPauseEngine(
            store: store,
            inspector: SystemAgentProcessInspector(),
            finder: finder,
            signals: KillSignalSender(),
            clock: SystemAgentPauseClock(),
            helper: nil,
            bootID: { KernelProcessTable.bootSessionID() })
        #expect(await relaunched.currentState().isPaused)

        #expect(await relaunched.resume() == .running)
        #expect(Self.waitForState(tree, stopped: false))
        #expect(store.readJournal() == .absent)
    }

    /// Opt-in, about a minute: set `TOKENBAR_PAUSE_HELPER` to a built `TokenBarPauseHelper`. A `sleep` stands in for
    /// Token Bar; when it dies without a successor the helper must resume the throwaway tree and clear the journal.
    @Test(.enabled(if: ProcessInfo.processInfo.environment["TOKENBAR_PAUSE_HELPER"] != nil))
    func `the crash helper resumes a frozen tree when its owner dies`() async throws {
        let helperPath = try #require(ProcessInfo.processInfo.environment["TOKENBAR_PAUSE_HELPER"])
        let (shell, members) = try Self.startThrowawayTree()
        let tree = members()
        defer { Self.cleanUp(shell, members: tree) }
        try #require(tree.count == 5)

        let standIn = Process()
        standIn.executableURL = URL(fileURLWithPath: "/bin/sleep")
        standIn.arguments = ["300"]
        try standIn.run()
        defer { if standIn.isRunning { standIn.terminate() } }
        let owner = try #require(KernelProcessTable.process(standIn.processIdentifier))

        let directory = pauseTestDirectory("helper")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        let boot = try #require(KernelProcessTable.bootSessionID())
        try store.writeJournal(PauseJournal(
            bootID: boot,
            since: Date(),
            resumesAt: nil,
            agentCount: 1,
            processes: tree.map { PausedProcess(pid: $0.pid, startTime: $0.startTime, role: .member, bootID: boot) }))
        try store.writeOwner(PauseOwnerRecord(pid: owner.pid, startTime: owner.startTime, keepPaused: false))
        for member in tree {
            kill(member.pid, SIGSTOP)
        }
        #expect(Self.waitForState(tree, stopped: true))

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: helperPath)
        helper.arguments = ["--watch", String(owner.pid), "--journal-dir", directory.path]
        try helper.run()
        defer { if helper.isRunning { helper.terminate() } }
        try await Task.sleep(nanoseconds: 2_000_000_000)
        #expect(Self.waitForState(tree, stopped: true), "The helper must not resume while its owner lives")

        standIn.terminate()
        standIn.waitUntilExit()
        let deadline = Date().addingTimeInterval(90)
        while helper.isRunning, Date() < deadline {
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        #expect(!helper.isRunning)
        #expect(helper.terminationStatus == 0)
        #expect(Self.waitForState(tree, stopped: false))
        #expect(store.readJournal() == .absent)
    }
}

/// Opt-in and read-only: set `TOKENBAR_LIVE_PAUSE_PLAN=1` to run the real allowlist against this Mac's Orca. It lists
/// what a pause would freeze and checks the selection rules; it never signals anything and prints counts only.
@Suite(.enabled(if: ProcessInfo.processInfo.environment["TOKENBAR_LIVE_PAUSE_PLAN"] == "1"))
struct AgentPauseLivePlanTests {
    @Test
    func `the real allowlist selects only verified agent trees`() async throws {
        let inspector = SystemAgentProcessInspector()
        let finder = OrcaAgentLeaderFinder(
            allowlist: .orca(),
            verifier: SecurityCodeVerifier(),
            bootID: { KernelProcessTable.bootSessionID() })
        let snapshot = AgentProcessSnapshot(inspector.processes())
        let leaders = finder.leaders(in: snapshot, inspector: inspector)
        let trees = AgentTreeBuilder.trees(
            leaders: leaders,
            snapshot: snapshot,
            inspector: inspector,
            guard: AgentPauseGuard.current(snapshot: snapshot))
        let selected = trees.flatMap(\.members)
        let mine = Set([getpid()] + snapshot.ancestors(of: getpid()).map(\.pid))
        let terminal = trees.count { $0.leader.isTerminal }
        let ownTreeSkipped = leaders.contains { mine.contains($0.leader.pid) }
        print("Live plan: \(leaders.count) verified leaders, \(trees.count) trees (\(terminal) terminal), "
            + "\(selected.count) processes; this test's own tree skipped: \(ownTreeSkipped)")
        for member in selected {
            #expect(member.process.pid > 1)
            #expect(!mine.contains(member.process.pid))
            let path = inspector.executablePath(member.process.pid) ?? ""
            #expect(!path.contains("/Orca.app/"), "An Orca process was selected")
        }
        let engine = AgentPauseEngine(
            store: PauseJournalStore(directory: pauseTestDirectory("live")),
            inspector: inspector,
            finder: finder,
            signals: RefusingSignals(),
            clock: SystemAgentPauseClock(),
            helper: nil,
            bootID: { KernelProcessTable.bootSessionID() },
            measureInterval: 0.5)
        let plan = await engine.plan()
        print("Live plan: \(plan.targets.count) targets, \(Int(plan.totalCPUPercent))% CPU, "
            + "\(plan.totalResidentBytes / 1_048_576) MB, \(plan.midTurnCount) look mid-turn; leader CPU: "
            + plan.targets.map { String(format: "%.1f%%", $0.leaderCPUPercent) }.joined(separator: " "))
    }
}

/// Fails the test if anything tries to signal.
struct RefusingSignals: PauseSignalSending {
    func send(_ signal: PauseSignal, to pid: Int32) -> Int32 {
        Issue.record("The live plan test must never signal")
        return EPERM
    }
}
