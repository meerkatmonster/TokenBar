import Darwin
import Foundation
@testable import TokenBarDock
import TokenBarPauseKit

// MARK: - Fakes for the pause engine tests

// Synthetic process tables, signal recorders, signature answers and clocks. Nothing here touches a real process
// other than reading this test process's own uid.

/// Under the checkout's `.build` folder, so the tests write nothing outside the repository.
func pauseTestDirectory(_ name: String, filePath: String = #filePath) -> URL {
    URL(fileURLWithPath: filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent(".build/AgentPauseTests-\(name)-\(UUID().uuidString)", isDirectory: true)
}

final class FakeProcessTable: AgentProcessInspecting, @unchecked Sendable {
    private let lock = NSLock()
    private var table: [Int32: KernelProcess] = [:]
    private var paths: [Int32: String] = [:]
    private var directories: [Int32: String] = [:]
    private var usages: [Int32: AgentProcessUsage] = [:]
    private var unavailable: Set<Int32> = []
    private var listingFails = false
    /// Runs after each full listing, for simulating forks between rounds.
    var afterListing: (@Sendable (FakeProcessTable) -> Void)?

    static let uid = getuid()

    @discardableResult
    func add(
        _ pid: Int32,
        parent: Int32,
        path: String,
        start: Int64? = nil,
        uid: UInt32 = FakeProcessTable.uid,
        cwd: String? = nil,
        cpu: UInt64 = 0,
        resident: UInt64 = 0,
        stopped: Bool = false,
        pgid: Int32? = nil,
        foregroundGroup: Int32 = 0)
        -> KernelProcess
    {
        let process = KernelProcess(
            pid: pid,
            ppid: parent,
            pgid: pgid ?? pid,
            uid: uid,
            startTime: start ?? (1_700_000_000_000_000 + Int64(pid)),
            name: String((path as NSString).lastPathComponent.prefix(16)),
            isStopped: stopped,
            terminalForegroundGroup: foregroundGroup)
        self.lock.withLock {
            self.table[pid] = process
            self.paths[pid] = path
            self.directories[pid] = cwd
            self.usages[pid] = AgentProcessUsage(cpuNanoseconds: cpu, residentBytes: resident)
        }
        return process
    }

    func remove(_ pid: Int32) {
        self.lock.withLock { _ = self.table.removeValue(forKey: pid) }
    }

    func setStopped(_ pid: Int32, _ stopped: Bool) {
        self.lock.withLock { self.table[pid]?.isStopped = stopped }
    }

    /// Makes lookups of `pid` fail as if the kernel could not answer.
    func setUnavailable(_ pid: Int32, _ unavailable: Bool = true) {
        self.lock.withLock {
            if unavailable { self.unavailable.insert(pid) } else { self.unavailable.remove(pid) }
        }
    }

    func setListingFails(_ fails: Bool) {
        self.lock.withLock { self.listingFails = fails }
    }

    func reparent(_ pid: Int32, to parent: Int32) {
        self.lock.withLock { self.table[pid]?.ppid = parent }
    }

    func setPath(_ pid: Int32, _ path: String) {
        self.lock.withLock { self.paths[pid] = path }
    }

    func addCPU(_ pid: Int32, nanoseconds: UInt64) {
        self.lock.withLock { self.usages[pid]?.cpuNanoseconds += nanoseconds }
    }

    var stoppedPIDs: Set<Int32> {
        self.lock.withLock { Set(self.table.values.filter(\.isStopped).map(\.pid)) }
    }

    func processes() -> [KernelProcess]? {
        let listing: [KernelProcess]? = self.lock.withLock { self.listingFails ? nil : Array(self.table.values) }
        self.afterListing?(self)
        return listing
    }

    func lookup(_ pid: Int32) -> ProcessLookupResult {
        self.lock.withLock {
            if self.unavailable.contains(pid) { return .unavailable(EIO) }
            return self.table[pid].map { .found($0) } ?? .absent
        }
    }

    func executablePath(_ pid: Int32) -> String? {
        self.lock.withLock { self.table[pid] == nil ? nil : self.paths[pid] }
    }

    func workingDirectory(_ pid: Int32) -> String? {
        self.lock.withLock { self.directories[pid] }
    }

    func usage(_ pid: Int32) -> AgentProcessUsage? {
        self.lock.withLock { self.table[pid] == nil ? nil : self.usages[pid] }
    }
}

/// Records signals instead of sending them, and marks the fake table's processes stopped or running.
final class RecordingSignals: PauseSignalSending, @unchecked Sendable {
    private let lock = NSLock()
    private var log: [(PauseSignal, Int32)] = []
    let table: FakeProcessTable?
    /// pid → errno to report instead of succeeding.
    var failures: [Int32: Int32] = [:]
    /// Runs after a successful stop, for simulating a fork racing the pause.
    var afterStop: (@Sendable (Int32) -> Void)?
    /// pids whose stop "succeeds" but never shows in the kernel's state.
    var ignoredStops: Set<Int32> = []

    init(table: FakeProcessTable? = nil) {
        self.table = table
    }

    var sent: [(PauseSignal, Int32)] { self.lock.withLock { self.log } }
    var stops: [Int32] { self.sent.filter { $0.0 == .stop }.map(\.1) }
    var resumes: [Int32] { self.sent.filter { $0.0 == .resume }.map(\.1) }

    func send(_ signal: PauseSignal, to pid: Int32) -> Int32 {
        self.lock.withLock { self.log.append((signal, pid)) }
        if let failure = self.lock.withLock({ self.failures[pid] }) { return failure }
        guard let table else { return 0 }
        guard table.process(pid) != nil else { return ESRCH }
        if !(signal == .stop && self.ignoredStops.contains(pid)) { table.setStopped(pid, signal == .stop) }
        if signal == .stop { self.afterStop?(pid) }
        return 0
    }
}

/// Answers signature checks from a fixed table of pid → satisfied requirements.
struct FakeVerifier: AgentCodeVerifying {
    var trusted: [Int32: Set<AgentCodeRequirement>]

    func process(_ identity: ProcessIdentity, satisfies requirement: AgentCodeRequirement) -> Bool {
        self.trusted[identity.pid]?.contains(requirement) ?? false
    }
}

final class FakeClock: AgentPauseClock, @unchecked Sendable {
    private let lock = NSLock()
    private var current: Date
    private var uptime: UInt64 = 1_000_000_000
    private var boot: Double = 5000
    /// Runs during each sleep, for advancing usage counters while CPU is measured.
    var duringSleep: (@Sendable (TimeInterval) -> Void)?

    init(_ start: Date = Date(timeIntervalSince1970: 1_800_000_000)) {
        self.current = start
    }

    func now() -> Date { self.lock.withLock { self.current } }

    func uptimeNanoseconds() -> UInt64 { self.lock.withLock { self.uptime } }

    func bootSeconds() -> Double { self.lock.withLock { self.boot } }

    func advance(_ seconds: TimeInterval) {
        self.lock.withLock {
            self.current = self.current.addingTimeInterval(seconds)
            self.uptime += UInt64(seconds * 1_000_000_000)
            self.boot += seconds
        }
    }

    /// Moves only the wall clock, as a user or network time change does.
    func jumpWallClock(_ seconds: TimeInterval) {
        self.lock.withLock { self.current = self.current.addingTimeInterval(seconds) }
    }

    /// A system sleep: wall clock and boot clock move on, uptime does not.
    func sleepSystem(_ seconds: TimeInterval) {
        self.lock.withLock {
            self.current = self.current.addingTimeInterval(seconds)
            self.boot += seconds
        }
    }

    func sleep(seconds: TimeInterval) async {
        self.duringSleep?(seconds)
        self.advance(seconds)
        await Task.yield()
    }
}

/// Stands in for the crash helper: acknowledges (or refuses) without spawning anything.
final class RecordingHelperLauncher: AgentPauseHelperLaunching, @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    private var seen: [(journal: PauseJournalReadResult, owner: PauseOwnerRecord?, generation: String)] = []
    /// What `arm` answers.
    var acknowledges = true

    init(acknowledges: Bool = true) {
        self.acknowledges = acknowledges
    }

    var launches: Int { self.lock.withLock { self.count } }
    /// For each arm: the journal and owner record on disk, and the generation asked for.
    var armed: [(journal: PauseJournalReadResult, owner: PauseOwnerRecord?, generation: String)] {
        self.lock.withLock { self.seen }
    }

    func arm(store: PauseJournalStore, owner: ProcessIdentity, generation: String) async -> Bool {
        let journal = store.readJournal()
        let record = store.readOwner()
        self.lock.withLock {
            self.count += 1
            self.seen.append((journal, record, generation))
        }
        return self.acknowledges
    }
}

/// Picks fixed leaders, for engine tests that are not about verification.
struct FixedLeaderFinder: AgentLeaderFinding {
    var pick: @Sendable (AgentProcessSnapshot) -> [AgentLeader]
    var verify: @Sendable (AgentLeader) -> Bool = { _ in true }

    func leaders(in snapshot: AgentProcessSnapshot, inspector: any AgentProcessInspecting) -> [AgentLeader] {
        self.pick(snapshot)
    }

    func reverify(_ leader: AgentLeader, inspector: any AgentProcessInspecting) -> Bool {
        self.verify(leader)
    }
}

// MARK: - A synthetic Orca

/// A fictitious Orca with chat and terminal agents, plus processes that must never be selected.
struct OrcaFixture {
    static let home = URL(fileURLWithPath: "/Users/fixture-user", isDirectory: true)
    static let allowlist = AgentPauseAllowlist.orca(home: home)
    static let runtimes = "/Users/fixture-user/Library/Application Support/orca/agent-runtimes"
    static let orcaApp = "/Applications/Orca.app/Contents/MacOS/Orca"
    static let providerExec = "/Applications/Orca.app/Contents/MacOS/orca-provider-exec"
    static let orcaHelper = "/Applications/Orca.app/Contents/Frameworks/Orca Helper.app/Contents/MacOS/Orca Helper"
    static let bootID = "11111111-2222-3333-4444-555555555555"

    static let orcaTeamRequirement = AgentCodeRequirement.developerID(team: "6CX3WHS9HZ", identifier: nil)
    static let orcaAppRequirement = AgentCodeRequirement.developerID(
        team: "6CX3WHS9HZ",
        identifier: "com.stablyai.orca")
    static let claudeRequirement = AgentCodeRequirement.developerID(team: "Q6L2SF6YDW", identifier: nil)
    static let codexRequirement = AgentCodeRequirement.developerID(team: "2DC432GLL2", identifier: nil)

    let table = FakeProcessTable()
    var trusted: [Int32: Set<AgentCodeRequirement>] = [:]
    var records: [OrcaProviderRecord] = []

    /// pid 1 → Orca 100 with helpers, caffeinate, a chat agent tree (201), a terminal agent (302), an idle terminal,
    /// an unsigned look-alike and a chat agent whose record does not match.
    static func make() -> OrcaFixture {
        var fixture = OrcaFixture()
        let table = fixture.table
        table.add(1, parent: 0, path: "/sbin/launchd", uid: 0)
        let orca = table.add(100, parent: 1, path: orcaApp)
        table.add(101, parent: 100, path: orcaHelper)
        table.add(102, parent: 100, path: "/usr/bin/caffeinate")
        fixture.trust(100, [orcaTeamRequirement, orcaAppRequirement])
        fixture.trust(101, [orcaTeamRequirement])

        // Chat agent: launcher → claude → watcher (Orca's) + tool shell → build → compiler.
        table.add(200, parent: 100, path: providerExec)
        let claude = table.add(
            201,
            parent: 200,
            path: "\(runtimes)/claude/9.9.9/claude",
            cwd: "/Users/fixture-user/projects/alpha",
            cpu: 0,
            resident: 100)
        table.add(202, parent: 201, path: providerExec)
        table.add(203, parent: 201, path: "/bin/zsh", resident: 10)
        table.add(204, parent: 203, path: "/usr/bin/swift-build", resident: 1000)
        table.add(205, parent: 204, path: "/usr/bin/swift-frontend", resident: 2000)
        table.add(206, parent: 203, path: "/usr/bin/sudo", uid: 0)
        table.add(207, parent: 206, path: "/bin/ls", uid: 0)
        fixture.trust(200, [orcaTeamRequirement])
        fixture.trust(202, [orcaTeamRequirement])
        fixture.trust(201, [claudeRequirement])
        fixture.records.append(OrcaProviderRecord(
            bootID: bootID,
            owner: orca.identity,
            leader: claude.identity,
            leaderParent: 200))

        // Terminal agent: login → zsh → codex → child.
        table.add(300, parent: 100, path: "/usr/bin/login", uid: 0)
        // codex is the terminal's foreground job (process group 302), so its shell is paused with it.
        table.add(301, parent: 300, path: "/bin/zsh", foregroundGroup: 302)
        table.add(
            302,
            parent: 301,
            path: "\(runtimes)/codex/1.0.0/bin/codex",
            cwd: "/Users/fixture-user/projects/beta",
            foregroundGroup: 302)
        table.add(
            303,
            parent: 302,
            path: "\(runtimes)/codex/1.0.0/bin/codex-exec-server",
            pgid: 302,
            foregroundGroup: 302)
        fixture.trust(300, [.apple])
        fixture.trust(301, [.apple])
        fixture.trust(302, [codexRequirement])

        // An idle terminal: login → zsh → an editor. Nothing to pause.
        table.add(400, parent: 100, path: "/usr/bin/login", uid: 0)
        table.add(401, parent: 400, path: "/bin/zsh")
        table.add(402, parent: 401, path: "/usr/bin/vim")
        fixture.trust(400, [.apple])
        fixture.trust(401, [.apple])

        // A look-alike claude whose signature does not verify, under a launcher.
        table.add(500, parent: 200, path: "\(runtimes)/claude/9.9.9/claude")
        table.add(501, parent: 500, path: "/bin/zsh")

        // A signed claude under a launcher whose Orca record names a different start time (a reused pid).
        let stale = table.add(600, parent: 200, path: "\(runtimes)/claude/9.9.9/claude")
        table.add(601, parent: 600, path: "/bin/zsh")
        fixture.trust(600, [claudeRequirement])
        fixture.records.append(OrcaProviderRecord(
            bootID: bootID,
            owner: orca.identity,
            leader: ProcessIdentity(pid: 600, startTime: stale.startTime - 1),
            leaderParent: 200))

        // A process that is not Orca's, running claude from the runtime folder (no record, no login above it).
        table.add(700, parent: 1, path: "/usr/bin/some-launcher")
        table.add(701, parent: 700, path: "\(runtimes)/claude/9.9.9/claude")
        fixture.trust(701, [claudeRequirement])
        return fixture
    }

    mutating func trust(_ pid: Int32, _ requirements: Set<AgentCodeRequirement>) {
        self.trusted[pid, default: []].formUnion(requirements)
    }

    func finder(includeTerminalAgents: Bool = true) -> OrcaAgentLeaderFinder {
        var allowlist = Self.allowlist
        allowlist.includeTerminalAgents = includeTerminalAgents
        let records = self.records
        return OrcaAgentLeaderFinder(
            allowlist: allowlist,
            verifier: FakeVerifier(trusted: self.trusted),
            bootID: { Self.bootID },
            records: { _, boot in boot == Self.bootID ? records : [] })
    }

    func trees(selfPID: Int32 = 99999) -> [AgentTree] {
        let snapshot = AgentProcessSnapshot(self.table.processes() ?? [])
        return AgentTreeBuilder.trees(
            leaders: self.finder().leaders(in: snapshot, inspector: self.table),
            snapshot: snapshot,
            inspector: self.table,
            guard: AgentPauseGuard.current(snapshot: snapshot, selfPID: selfPID))
    }

    func engine(
        store: PauseJournalStore,
        signals: RecordingSignals,
        clock: FakeClock = FakeClock(),
        helper: RecordingHelperLauncher? = RecordingHelperLauncher(),
        boot: BootSession = .id(OrcaFixture.bootID),
        selfPID: Int32 = 99999)
        -> AgentPauseEngine
    {
        AgentPauseEngine(
            store: store,
            inspector: self.table,
            finder: self.finder(),
            signals: signals,
            clock: clock,
            helper: helper,
            boot: { boot },
            workspaceName: { path in path.hasSuffix("/alpha") ? "Alpha" : nil },
            measureInterval: 1,
            ownIdentity: ProcessIdentity(pid: selfPID, startTime: 42),
            selfPID: selfPID)
    }
}
