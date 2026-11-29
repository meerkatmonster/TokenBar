import AppKit
import Darwin
import Foundation
import os
import TokenBarPauseKit

// MARK: - Pause All Agents: the engine

// Freezes verified Orca agent process trees with SIGSTOP and resumes them with SIGCONT.
//
// - Selection: `AgentTreeSelection.swift` (an allowlist of verified leaders and their descendants).
// - Pausing: the journal is written (atomically, 0600) and the crash helper started before the first SIGSTOP. Trees are
//   stopped top-down (a terminal agent's shell first), then re-enumerated and stopped again until no new process
//   appears, so forks made during the pause are caught. Every process is checked against its start time right before
//   it is signalled.
// - Resuming: exactly the journal's processes, bottom-up (the reverse of the stop order), skipping any pid whose start
//   time changed. The journal is cleared after a full resume; after a partial one it keeps only what failed, so Resume
//   keeps working.
// - Timed pauses resume at `resumesAt` by the wall clock, checked at least every 15 seconds and straight after wake.
//   Untimed pauses never resume on their own.
// - At launch, `currentState()` restores PAUSED from the journal, or clears a journal from an earlier boot.
// - A process that exits between listing and signalling (ESRCH) counts as already gone; a freeze never stops part-way.
//
// Known costs, seen in a live freeze of real agents on a throwaway Orca workspace:
// - A reply that was streaming when the agent froze can end with "API Error: The response stopped arriving" after a
//   few minutes' pause, and Orca then marks the agent failed. This is the main cost; `AgentPausePlan.midTurnCount`
//   gives a cheap hint for warning about it.
// - Claude Code's 2-minute Bash tool timeout fires straight after resuming a longer pause: the command is moved to the
//   background and its work survives, but the turn ends early.
// - Orca keeps showing frozen agents as working and does not flag a hang. Looping work loses nothing.

public enum AgentPauseError: Error, Equatable, LocalizedError {
    case alreadyPaused
    case nothingToPause
    case journalUnavailable

    public var errorDescription: String? {
        switch self {
        case .alreadyPaused: "Agents are already paused. Resume them first."
        case .nothingToPause: "No running agents were found to pause."
        case .journalUnavailable: "Token Bar could not save its record of paused agents, so nothing was paused."
        }
    }
}

/// Wall-clock time and waiting, injected so tests control both.
protocol AgentPauseClock: Sendable {
    func now() -> Date
    /// Monotonic time for measuring CPU over an interval.
    func uptimeNanoseconds() -> UInt64
    func sleep(seconds: TimeInterval) async
}

struct SystemAgentPauseClock: AgentPauseClock {
    func now() -> Date { Date() }

    func uptimeNanoseconds() -> UInt64 { DispatchTime.now().uptimeNanoseconds }

    func sleep(seconds: TimeInterval) async {
        guard seconds > 0 else { return }
        try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
    }
}

/// Starts the crash helper. Injected so tests never spawn it.
protocol AgentPauseHelperLaunching: Sendable {
    func ensureRunning(store: PauseJournalStore)
}

public actor AgentPauseEngine: AgentPausing {
    // MARK: Configuration

    private let store: PauseJournalStore
    private let inspector: any AgentProcessInspecting
    private let finder: any AgentLeaderFinding
    private let signals: any PauseSignalSending
    private let clock: any AgentPauseClock
    private let helper: (any AgentPauseHelperLaunching)?
    private let bootID: @Sendable () -> String?
    private let workspaceName: (@Sendable (String) -> String?)?
    private let measureInterval: TimeInterval
    private let ownIdentity: ProcessIdentity?
    private let selfPID: Int32
    private let logger = Logger(subsystem: "dev.tokenbar.TokenBar", category: "agent-pause")

    /// The most stop-and-re-enumerate rounds before giving up on a tree that keeps forking.
    static let maximumRounds = 12
    /// How often a timed pause checks the wall clock while waiting.
    static let deadlineCheckInterval: TimeInterval = 15

    // MARK: State

    private var state: AgentPauseState = .running
    private var restored = false
    private var deadlineTask: Task<Void, Never>?
    private var wakeObserver: (any NSObjectProtocol)?
    private var stateObserver: (@Sendable (AgentPauseState) -> Void)?

    /// The production engine.
    /// - Parameters:
    ///   - journalDirectory: where `paused.json` lives (`~/Library/Application Support/Token Bar`).
    ///   - helperURL: the bundled crash helper; nil runs without one (development builds).
    ///   - workspaceName: maps an agent's working directory to its Orca workspace name, for the pause menu.
    public init(
        journalDirectory: URL = PauseJournalStore.defaultDirectory(),
        helperURL: URL? = AgentPauseEngine.bundledHelperURL(),
        workspaceName: (@Sendable (String) -> String?)? = nil)
    {
        let verifier = SecurityCodeVerifier()
        self.init(
            store: PauseJournalStore(directory: journalDirectory),
            inspector: SystemAgentProcessInspector(),
            finder: OrcaAgentLeaderFinder(
                allowlist: .orca(),
                verifier: verifier,
                bootID: { KernelProcessTable.bootSessionID() }),
            signals: KillSignalSender(),
            clock: SystemAgentPauseClock(),
            helper: helperURL.map { BundledPauseHelperLauncher(executable: $0) },
            bootID: { KernelProcessTable.bootSessionID() },
            workspaceName: workspaceName)
    }

    init(
        store: PauseJournalStore,
        inspector: any AgentProcessInspecting,
        finder: any AgentLeaderFinding,
        signals: any PauseSignalSending,
        clock: any AgentPauseClock,
        helper: (any AgentPauseHelperLaunching)?,
        bootID: @escaping @Sendable () -> String?,
        workspaceName: (@Sendable (String) -> String?)? = nil,
        measureInterval: TimeInterval = 0.5,
        ownIdentity: ProcessIdentity? = KernelProcessTable.process(getpid())?.identity,
        selfPID: Int32 = getpid())
    {
        self.selfPID = selfPID
        self.store = store
        self.inspector = inspector
        self.finder = finder
        self.signals = signals
        self.clock = clock
        self.helper = helper
        self.bootID = bootID
        self.workspaceName = workspaceName
        self.measureInterval = measureInterval
        self.ownIdentity = ownIdentity
    }

    /// `Contents/Helpers/TokenBarPauseHelper` in the running app, when it exists.
    public static func bundledHelperURL(bundle: Bundle = .main) -> URL? {
        let url = bundle.bundleURL.appendingPathComponent("Contents/Helpers/TokenBarPauseHelper")
        return FileManager.default.isExecutableFile(atPath: url.path) ? url : nil
    }

    /// Receives every state change, including a timed pause ending on its own. Called off the main thread.
    public func setStateObserver(_ observer: (@Sendable (AgentPauseState) -> Void)?) {
        self.stateObserver = observer
    }

    // MARK: AgentPausing

    public func plan() async -> AgentPausePlan {
        let trees = self.currentTrees()
        let members = trees.flatMap(\.members).map(\.process)
        var before: [ProcessIdentity: AgentProcessUsage] = [:]
        for process in members {
            before[process.identity] = self.inspector.usage(process.pid)
        }
        let start = self.clock.uptimeNanoseconds()
        await self.clock.sleep(seconds: self.measureInterval)
        let elapsed = max(1, self.clock.uptimeNanoseconds() &- start)

        let targets = trees.map { tree -> AgentPauseTarget in
            var cpuNanoseconds: UInt64 = 0
            var leaderNanoseconds: UInt64 = 0
            var resident: UInt64 = 0
            for member in tree.members {
                let identity = member.process.identity
                guard self.inspector.process(identity.pid)?.startTime == identity.startTime,
                      let after = self.inspector.usage(identity.pid)
                else { continue }
                resident &+= after.residentBytes
                if let earlier = before[identity], after.cpuNanoseconds >= earlier.cpuNanoseconds {
                    cpuNanoseconds &+= after.cpuNanoseconds - earlier.cpuNanoseconds
                    if member.role == .leader { leaderNanoseconds = after.cpuNanoseconds - earlier.cpuNanoseconds }
                }
            }
            let workspace = self.workspaceName.flatMap { name in
                self.inspector.workingDirectory(tree.leader.leader.pid).flatMap(name)
            }
            return AgentPauseTarget(
                id: tree.id,
                kind: tree.leader.kind,
                workspaceName: workspace,
                isTerminalAgent: tree.leader.isTerminal,
                processCount: tree.members.count,
                cpuPercent: Double(cpuNanoseconds) / Double(elapsed) * 100,
                residentBytes: resident,
                leaderCPUPercent: Double(leaderNanoseconds) / Double(elapsed) * 100)
        }
        .sorted { lhs, rhs in
            lhs.cpuPercent != rhs.cpuPercent ? lhs.cpuPercent > rhs.cpuPercent : lhs.id < rhs.id
        }
        return AgentPausePlan(targets: targets, takenAt: self.clock.now())
    }

    public func pause(_ plan: AgentPausePlan, duration: AgentPauseDuration) async throws -> AgentPauseState {
        self.restoreIfNeeded()
        switch self.store.readJournal() {
        case .absent: break
        case .journal, .unreadable: throw AgentPauseError.alreadyPaused
        }
        let wanted = Set(plan.targets.map(\.id))
        let trees = self.currentTrees().filter { wanted.contains($0.id) }
        guard !trees.isEmpty else { throw AgentPauseError.nothingToPause }
        guard let bootID = self.bootID(), let owner = self.ownIdentity else {
            throw AgentPauseError.journalUnavailable
        }

        let since = self.clock.now()
        let resumesAt: Date? = switch duration {
        case .untilResumed: nil
        case let .minutes(minutes): since.addingTimeInterval(TimeInterval(max(1, minutes)) * 60)
        }
        var journal = PauseJournal(
            bootID: bootID,
            since: since,
            resumesAt: resumesAt,
            agentCount: trees.count,
            processes: [])
        var batch = trees.flatMap { tree in
            tree.members.map { PausedProcess(
                pid: $0.process.pid,
                startTime: $0.process.startTime,
                role: $0.role,
                bootID: bootID) }
        }

        // The journal and the helper come first: from here on a crash can never strand a frozen agent.
        journal.processes = batch
        do {
            try self.store.writeJournal(journal)
            try self.store.writeOwner(PauseOwnerRecord(
                pid: owner.pid,
                startTime: owner.startTime,
                keepPaused: false))
        } catch {
            self.store.clear()
            self.logger.error("Pause aborted: the journal could not be written")
            throw AgentPauseError.journalUnavailable
        }
        self.setState(.pausing)
        self.helper?.ensureRunning(store: self.store)

        let uid = getuid()
        let lookup = self.inspector.lookup
        var recorded = Set(batch.map(\.identity))
        var stopped = Set<ProcessIdentity>()
        var failures = 0
        var journalFailed = false
        var rounds = 0
        while !batch.isEmpty, rounds < Self.maximumRounds {
            rounds += 1
            for entry in batch {
                // Never signal a pid whose start time changed since it was recorded.
                guard lookup.isAlive(entry.identity, uid: uid) else { continue }
                switch self.signals.send(.stop, to: entry.pid) {
                case 0: stopped.insert(entry.identity)
                case ESRCH: break
                default: failures += 1
                }
            }
            // Catch anything forked while the tree was being stopped.
            let snapshot = AgentProcessSnapshot(self.inspector.processes())
            let limits = AgentPauseGuard.current(snapshot: snapshot, selfPID: self.selfPID)
            batch = []
            for tree in trees where stopped.contains(tree.leader.leader.identity) {
                guard snapshot.process(tree.leader.leader.pid)?.startTime == tree.leader.leader.startTime else {
                    continue
                }
                let fresh = AgentTreeBuilder.descendants(
                    of: tree.leader,
                    snapshot: snapshot,
                    inspector: self.inspector,
                    guard: limits)
                for process in fresh where recorded.insert(process.identity).inserted {
                    batch.append(PausedProcess(
                        pid: process.pid,
                        startTime: process.startTime,
                        role: .member,
                        bootID: bootID))
                }
            }
            guard !batch.isEmpty else { break }
            journal.processes += batch
            do {
                try self.store.writeJournal(journal)
            } catch {
                // Never signal a process the journal does not hold.
                journalFailed = true
                journal.processes.removeLast(batch.count)
                break
            }
        }
        let unstable = !batch.isEmpty && !journalFailed

        let frozenAgents = trees.count { stopped.contains($0.leader.leader.identity) }
        guard !stopped.isEmpty else {
            self.store.clear()
            self.logger.error("Pause failed: no process could be stopped (\(failures) failures)")
            self.setState(.failed(message: "No agents could be paused."))
            return self.state
        }
        journal.agentCount = frozenAgents
        try? self.store.writeJournal(journal)
        self.logger.info(
            "Paused \(frozenAgents) agents (\(stopped.count) processes, \(failures) failures, \(rounds) rounds)")

        if failures > 0 || journalFailed || unstable {
            self.setState(.failed(message: "Some agents could not be paused. Resume restarts the ones that were."))
        } else {
            self.setState(.paused(since: since, resumesAt: resumesAt, agentCount: frozenAgents))
        }
        self.scheduleDeadline(resumesAt)
        return self.state
    }

    public func resume() async -> AgentPauseState {
        self.restoreIfNeeded()
        self.scheduleDeadline(nil)
        switch self.store.readJournal() {
        case .absent:
            self.setState(.running)
            return self.state
        case .unreadable:
            // Nothing in it can be resumed safely; keep it for inspection and allow a new pause.
            self.store.setAsideUnreadableJournal(now: self.clock.now())
            self.logger.error("Set aside an unreadable pause journal")
            self.setState(.running)
            return self.state
        case let .journal(journal):
            self.setState(.resuming)
            let report = PauseResumer.resume(
                journal,
                currentBootID: self.bootID(),
                lookup: self.inspector.lookup,
                signals: self.signals)
            self.logger.info(
                "Resumed \(report.resumed) processes (\(report.gone) gone, \(report.failed.count) failed)")
            if report.isComplete {
                self.store.clear()
                self.setState(.running)
            } else {
                var remaining = journal
                remaining.processes = report.failed
                try? self.store.writeJournal(remaining)
                self.setState(.failed(message: "Some agents could not be resumed. Choose Resume to try again."))
            }
            return self.state
        }
    }

    public func currentState() async -> AgentPauseState {
        self.restoreIfNeeded()
        // The crash helper (or a manual --resume-now) may have resumed everything behind our back.
        if self.state.isPaused, case .absent = self.store.readJournal() {
            self.scheduleDeadline(nil)
            self.setState(.running)
        }
        return self.state
    }

    // MARK: Quitting

    /// Call before a deliberate quit. With `keepPaused`, the crash helper stands down and the agents stay paused until
    /// the next launch restores the PAUSED state (a timed pause still ends at its deadline). Without it, resume first.
    public nonisolated func prepareForQuit(keepPaused: Bool) {
        guard keepPaused, let owner = self.ownIdentity, case .journal = self.store.readJournal() else { return }
        try? self.store.writeOwner(PauseOwnerRecord(pid: owner.pid, startTime: owner.startTime, keepPaused: true))
    }

    /// "Keep Paused and Quit": the crash helper stands down, the agents stay frozen and the journal stays in place, so
    /// the next launch restores PAUSED from it. Matches `AgentPauseQuitHandling` (added by the menus branch).
    public func keepPausedAfterQuit() async {
        self.prepareForQuit(keepPaused: true)
    }

    // MARK: Internals

    private func currentTrees() -> [AgentTree] {
        let snapshot = AgentProcessSnapshot(self.inspector.processes())
        let leaders = self.finder.leaders(in: snapshot, inspector: self.inspector)
        return AgentTreeBuilder.trees(
            leaders: leaders,
            snapshot: snapshot,
            inspector: self.inspector,
            guard: AgentPauseGuard.current(snapshot: snapshot, selfPID: self.selfPID))
    }

    /// Restores the state from the journal once, at the first call after launch.
    private func restoreIfNeeded() {
        guard !self.restored else { return }
        self.restored = true
        switch self.store.readJournal() {
        case .absent:
            self.state = .running
        case .unreadable:
            self.state = .failed(message: "Token Bar could not read its record of paused agents.")
        case let .journal(journal):
            guard let bootID = self.bootID(), journal.bootID == bootID else {
                // From an earlier boot: none of its processes exist any more.
                self.store.clear()
                self.logger.info("Cleared a pause journal from an earlier boot")
                self.state = .running
                return
            }
            let uid = getuid()
            let lookup = self.inspector.lookup
            let alive = journal.processes.filter { lookup.isAlive($0.identity, uid: uid) }
            guard !alive.isEmpty else {
                self.store.clear()
                self.state = .running
                return
            }
            if let owner = self.ownIdentity {
                try? self.store.writeOwner(PauseOwnerRecord(
                    pid: owner.pid,
                    startTime: owner.startTime,
                    keepPaused: false))
            }
            self.helper?.ensureRunning(store: self.store)
            let leaders = alive.count { $0.role == .leader }
            self.logger.info("Restored a pause: \(alive.count) recorded processes still exist")
            self.state = .paused(since: journal.since, resumesAt: journal.resumesAt, agentCount: max(1, leaders))
            self.scheduleDeadline(journal.resumesAt)
        }
    }

    private func setState(_ state: AgentPauseState) {
        guard state != self.state else { return }
        self.state = state
        self.stateObserver?(state)
    }

    private func scheduleDeadline(_ resumesAt: Date?) {
        self.deadlineTask?.cancel()
        self.deadlineTask = nil
        if let observer = self.wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
            self.wakeObserver = nil
        }
        guard let resumesAt else { return }
        let clock = self.clock
        self.deadlineTask = Task { [weak self] in
            while !Task.isCancelled {
                let remaining = resumesAt.timeIntervalSince(clock.now())
                if remaining <= 0 {
                    await self?.deadlineReached(resumesAt)
                    return
                }
                await clock.sleep(seconds: min(remaining, Self.deadlineCheckInterval))
            }
        }
        // Sleep does not advance the waiting task's timer; check the wall clock as soon as the Mac wakes.
        self.wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: nil)
        { [weak self] _ in
            Task { await self?.checkDeadline() }
        }
    }

    private func checkDeadline() async {
        guard case let .journal(journal) = self.store.readJournal(), let resumesAt = journal.resumesAt,
              self.clock.now() >= resumesAt
        else { return }
        await self.deadlineReached(resumesAt)
    }

    /// Resumes when the journal still describes the timed pause that scheduled this deadline.
    private func deadlineReached(_ resumesAt: Date) async {
        guard case let .journal(journal) = self.store.readJournal(), journal.resumesAt == resumesAt else { return }
        self.logger.info("A timed pause ended")
        _ = await self.resume()
    }
}

// MARK: - Crash helper launcher

/// Starts the bundled helper in its own session, unless one already holds the helper lock.
struct BundledPauseHelperLauncher: AgentPauseHelperLaunching {
    let executable: URL

    func ensureRunning(store: PauseJournalStore) {
        guard !store.isHelperRunning() else { return }
        let arguments = [
            self.executable.path, "--watch", String(getpid()), "--journal-dir", store.directory.path,
        ]
        var attributes: posix_spawnattr_t?
        posix_spawnattr_init(&attributes)
        defer { posix_spawnattr_destroy(&attributes) }
        // Its own session, so it outlives Token Bar; no inherited descriptors beyond /dev/null.
        posix_spawnattr_setflags(&attributes, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_CLOEXEC_DEFAULT))
        var actions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&actions)
        defer { posix_spawn_file_actions_destroy(&actions) }
        posix_spawn_file_actions_addopen(&actions, 0, "/dev/null", O_RDONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 1, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", O_WRONLY, 0)

        var argv: [UnsafeMutablePointer<CChar>?] = arguments.map { strdup($0) } + [nil]
        defer { argv.forEach { free($0) } }
        var pid: pid_t = 0
        let result = posix_spawn(&pid, self.executable.path, &actions, &attributes, &argv, environ)
        guard result == 0 else {
            Logger(subsystem: "dev.tokenbar.TokenBar", category: "agent-pause")
                .error("Could not start the pause helper (error \(result))")
            return
        }
        HelperReaper.shared.reap(pid)
    }
}

/// Collects the helper's exit status so it never lingers as a zombie while Token Bar runs.
private final class HelperReaper: @unchecked Sendable {
    static let shared = HelperReaper()
    private let lock = NSLock()
    private var sources: [pid_t: any DispatchSourceProcess] = [:]

    func reap(_ pid: pid_t) {
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global(qos: .utility))
        source.setEventHandler { [weak self] in
            var status: Int32 = 0
            waitpid(pid, &status, WNOHANG)
            self?.lock.withLock { self?.sources[pid]?.cancel(); self?.sources[pid] = nil }
        }
        self.lock.withLock { self.sources[pid] = source }
        source.resume()
        // It may have exited before the source was armed.
        var status: Int32 = 0
        if waitpid(pid, &status, WNOHANG) == pid {
            self.lock.withLock { self.sources[pid]?.cancel(); self.sources[pid] = nil }
        }
    }
}
