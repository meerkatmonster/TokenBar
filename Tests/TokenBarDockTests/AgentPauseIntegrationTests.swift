import Darwin
import Foundation
import Testing
@testable import TokenBarDock
import TokenBarPauseKit

/// Freezes and resumes a throwaway process tree these tests start themselves, through the engine's real process table
/// and real `kill(2)` path. The allowlist is pointed at that tree only, so nothing else can be signalled.
@Suite(.serialized)
struct AgentPauseIntegrationTests {
    struct ThrowawayTree {
        let shell: Process
        let members: [KernelProcess]

        var rootPID: Int32 { self.shell.processIdentifier }

        /// A finder that picks only this tree's shell as a leader.
        var finder: FixedLeaderFinder {
            let root = self.rootPID
            return FixedLeaderFinder { snapshot in
                guard let process = snapshot.process(root) else { return [] }
                return [AgentLeader(
                    leader: process,
                    shell: nil,
                    kind: .other,
                    isTerminal: false,
                    excludedPathPrefixes: [])]
            }
        }

        func cleanUp() {
            // Only processes this test started.
            for member in self.members.reversed()
                where KernelProcessTable.process(member.pid)?.startTime == member.startTime
            {
                kill(member.pid, SIGCONT)
                kill(member.pid, SIGKILL)
            }
            if self.shell.isRunning { self.shell.terminate() }
            self.shell.waitUntilExit()
        }
    }

    /// Starts `/bin/sh` with two `sleep` children and a subshell holding a third, and waits until all are running.
    static func startThrowawayTree() throws -> ThrowawayTree {
        let shell = Process()
        shell.executableURL = URL(fileURLWithPath: "/bin/sh")
        shell.arguments = ["-c", "sleep 300 & sleep 300 & (sleep 300; :) & wait"]
        shell.standardOutput = FileHandle.nullDevice
        shell.standardError = FileHandle.nullDevice
        try shell.run()
        let pid = shell.processIdentifier
        func members() -> [KernelProcess] {
            let snapshot = AgentProcessSnapshot(KernelProcessTable.processes() ?? [])
            guard let root = snapshot.process(pid) else { return [] }
            return [root] + snapshot.descendants(of: root) { _ in false }
        }
        let deadline = Date().addingTimeInterval(5)
        while members().count < 5, Date() < deadline {
            usleep(20000)
        }
        return ThrowawayTree(shell: shell, members: members())
    }

    static func waitForState(_ pids: [KernelProcess], stopped: Bool, timeout: TimeInterval = 3) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let states = pids.compactMap { KernelProcessTable.process($0.pid) }.map(\.isStopped)
            if states.count == pids.count, states.allSatisfy({ $0 == stopped }) { return true }
            usleep(10000)
        }
        return false
    }

    @Test
    func `a throwaway tree is frozen and resumed through the real signalling path`() async throws {
        let tree = try Self.startThrowawayTree()
        defer { tree.cleanUp() }
        try #require(tree.members.count == 5, "Expected sh, two sleeps, a subshell and its sleep")

        let directory = pauseTestDirectory("integration")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        let engine = AgentPauseEngine(
            store: store,
            inspector: SystemAgentProcessInspector(),
            finder: tree.finder,
            signals: KillSignalSender(),
            clock: SystemAgentPauseClock(),
            helper: RecordingHelperLauncher(),
            boot: { KernelProcessTable.bootSession() },
            measureInterval: 0.1)

        let plan = await engine.plan()
        #expect(plan.targets.count == 1)
        #expect(plan.targets.first?.processCount == 5)
        #expect((plan.targets.first?.residentBytes ?? 0) > 0)

        let state = try await engine.pause(plan, duration: .untilResumed)
        #expect(state.isPaused)
        #expect(Self.waitForState(tree.members, stopped: true))
        guard case let .journal(journal) = store.readJournal() else {
            Issue.record("No journal while paused")
            return
        }
        #expect(Set(journal.processes.map(\.pid)) == Set(tree.members.map(\.pid)))
        #expect(journal.processes.allSatisfy { $0.state == .stopped })
        #expect(journal.processes.first?.pid == tree.rootPID)

        // A fresh engine (a relaunch) sees the pause.
        let relaunched = AgentPauseEngine(
            store: store,
            inspector: SystemAgentProcessInspector(),
            finder: tree.finder,
            signals: KillSignalSender(),
            clock: SystemAgentPauseClock(),
            helper: RecordingHelperLauncher(),
            boot: { KernelProcessTable.bootSession() })
        #expect(await relaunched.currentState().isPaused)

        #expect(await relaunched.resume() == .running)
        #expect(Self.waitForState(tree.members, stopped: false))
        #expect(store.readJournal() == .absent)
    }
}

/// Opt-in, with a built helper: set `TOKENBAR_PAUSE_HELPER` to a built `TokenBarPauseHelper`. These run the production
/// launcher and helper against throwaway trees; the crash test takes about a minute.
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["TOKENBAR_PAUSE_HELPER"] != nil))
struct AgentPauseHelperIntegrationTests {
    private static var helperURL: URL {
        URL(fileURLWithPath: ProcessInfo.processInfo.environment["TOKENBAR_PAUSE_HELPER"] ?? "/nonexistent")
    }

    private static func standIn() throws -> (Process, KernelProcess) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/sleep")
        process.arguments = ["300"]
        try process.run()
        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            if let kernel = KernelProcessTable.process(process.processIdentifier), kernel.name == "sleep" {
                return (process, kernel)
            }
            usleep(10000)
        }
        throw POSIXError(.ESRCH)
    }

    /// The real launcher arms the real helper (owner record, handshake, acknowledgement) before any stop; when the
    /// stand-in Token Bar dies without a successor, the helper resumes the tree and clears the journal.
    @Test
    func `the production launcher arms the helper, which resumes a frozen tree when its owner dies`() async throws {
        let tree = try AgentPauseIntegrationTests.startThrowawayTree()
        defer { tree.cleanUp() }
        try #require(tree.members.count == 5)
        let (standIn, owner) = try Self.standIn()
        defer { if standIn.isRunning { standIn.terminate() } }

        let directory = pauseTestDirectory("helper")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        let engine = AgentPauseEngine(
            store: store,
            inspector: SystemAgentProcessInspector(),
            finder: tree.finder,
            signals: KillSignalSender(),
            clock: SystemAgentPauseClock(),
            helper: BundledPauseHelperLauncher(executable: Self.helperURL),
            boot: { KernelProcessTable.bootSession() },
            measureInterval: 0.1,
            ownIdentity: owner.identity)

        let state = try await engine.pause(await engine.plan(), duration: .untilResumed)
        #expect(state.isPaused)
        let generation = try #require(AgentPauseEngineTests.journal(store)?.generation)
        let ack = try #require(store.readAcknowledgement())
        #expect(ack.generation == generation)
        #expect(ack.owner == owner.identity)
        #expect(store.isHelperRunning() == true)
        #expect(AgentPauseIntegrationTests.waitForState(tree.members, stopped: true))
        try await Task.sleep(nanoseconds: 2_000_000_000)
        #expect(AgentPauseIntegrationTests.waitForState(tree.members, stopped: true),
                "The helper must not resume while its owner lives")

        standIn.terminate()
        standIn.waitUntilExit()
        let deadline = Date().addingTimeInterval(90)
        while store.readJournal() != .absent, Date() < deadline {
            try await Task.sleep(nanoseconds: 500_000_000)
        }
        #expect(store.readJournal() == .absent)
        #expect(AgentPauseIntegrationTests.waitForState(tree.members, stopped: false))
        try await Task.sleep(nanoseconds: 1_000_000_000)
        #expect(store.isHelperRunning() == false)
    }

    @Test
    func `the production launcher refuses to arm for an owner that does not match its record`() async throws {
        let directory = pauseTestDirectory("helper-mismatch")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        let (standIn, owner) = try Self.standIn()
        defer { standIn.terminate() }
        let boot = try #require(KernelProcessTable.bootSessionID())
        try store.writeJournal(PauseJournal(
            generation: "G1", bootID: boot, since: Date(), resumesAt: nil, agentCount: 0, processes: []))
        // The record names another generation: the helper must refuse to arm.
        try store.writeOwner(PauseOwnerRecord(
            pid: owner.pid, startTime: owner.startTime, generation: "G0", keepPaused: false))
        let launcher = BundledPauseHelperLauncher(executable: Self.helperURL, timeout: 2)
        #expect(!(await launcher.arm(store: store, owner: owner.identity, generation: "G1")))
        #expect(store.readAcknowledgement() == nil)
    }

    @Test
    func `resume-now resumes, reports busy and unreadable records with distinct exit codes`() throws {
        let tree = try AgentPauseIntegrationTests.startThrowawayTree()
        defer { tree.cleanUp() }
        let directory = pauseTestDirectory("resume-now")
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PauseJournalStore(directory: directory)
        let boot = try #require(KernelProcessTable.bootSessionID())
        try store.writeJournal(PauseJournal(
            bootID: boot,
            since: Date(),
            resumesAt: nil,
            agentCount: 1,
            processes: tree.members.map {
                PausedProcess(pid: $0.pid, startTime: $0.startTime, role: .member, bootID: boot)
            }))
        for member in tree.members {
            kill(member.pid, SIGSTOP)
        }
        #expect(AgentPauseIntegrationTests.waitForState(tree.members, stopped: true))

        func run() throws -> Int32 {
            let helper = Process()
            helper.executableURL = Self.helperURL
            helper.arguments = ["--resume-now", "--journal-dir", directory.path]
            helper.environment = ["TOKENBAR_PAUSE_TEST_DIRECTORY": "1"]
            helper.standardOutput = FileHandle.nullDevice
            helper.standardError = FileHandle.nullDevice
            try helper.run()
            helper.waitUntilExit()
            return helper.terminationStatus
        }

        let held = try #require(store.lockTransaction(timeout: 0).lock)
        #expect(try run() == 75)
        held.release()
        #expect(AgentPauseIntegrationTests.waitForState(tree.members, stopped: true))
        #expect(try run() == 0)
        #expect(AgentPauseIntegrationTests.waitForState(tree.members, stopped: false))
        #expect(store.readJournal() == .absent)
        #expect(try run() == 0)

        let fd = open(store.journalURL.path, O_WRONLY | O_CREAT, 0o600)
        _ = write(fd, "{", 1)
        close(fd)
        #expect(try run() == 65)
        #expect(FileManager.default.fileExists(atPath: store.journalURL.path))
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
        let snapshot = AgentProcessSnapshot(inspector.processes() ?? [])
        let leaders = finder.leaders(in: snapshot, inspector: inspector)
        let trees = AgentTreeBuilder.trees(
            leaders: leaders,
            snapshot: snapshot,
            inspector: inspector,
            guard: AgentPauseGuard.current(snapshot: snapshot))
        let selected = trees.flatMap { $0.members }
        let mine = Set([getpid()] + snapshot.ancestors(of: getpid()).map { $0.pid })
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
            boot: { KernelProcessTable.bootSession() },
            measureInterval: 0.5)
        let plan = await engine.plan()
        print("Live plan: \(plan.targets.count) targets, \(Int(plan.totalCPUPercent))% CPU, "
            + "\(plan.totalResidentBytes / 1_048_576) MB, \(plan.midTurnCount) look mid-turn")
    }
}

/// Fails the test if anything tries to signal.
struct RefusingSignals: PauseSignalSending {
    func send(_ signal: PauseSignal, to pid: Int32) -> Int32 {
        Issue.record("The live plan test must never signal")
        return EPERM
    }
}
