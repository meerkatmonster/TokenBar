import Foundation
import Testing
@testable import TokenBarDock

/// A transport that answers from queues the test fills.
final class ScriptedOrcaTransport: OrcaFeedTransport, @unchecked Sendable {
    private let lock = NSLock()
    private var socketResults: [OrcaFetchResult] = []
    private var cliResults: [OrcaFetchResult] = []
    private var socketCalls = 0
    private var cliCalls = 0
    var defaultSocket: OrcaFetchResult = .notRunning
    var defaultCLI: OrcaFetchResult = .failed(.cli)
    var installed = true
    var running = false

    func queueSocket(_ results: OrcaFetchResult...) {
        self.lock.withLock { self.socketResults += results }
    }

    func queueCLI(_ results: OrcaFetchResult...) {
        self.lock.withLock { self.cliResults += results }
    }

    var socketCallCount: Int {
        self.lock.withLock { self.socketCalls }
    }

    var cliCallCount: Int {
        self.lock.withLock { self.cliCalls }
    }

    func isInstalled() -> Bool {
        self.lock.withLock { self.installed }
    }

    func isRunning() -> Bool {
        self.lock.withLock { self.running }
    }

    func fetchFromSocket() -> OrcaFetchResult {
        self.lock.withLock {
            self.socketCalls += 1
            return self.socketResults.isEmpty ? self.defaultSocket : self.socketResults.removeFirst()
        }
    }

    func fetchFromCLI() -> OrcaFetchResult {
        self.lock.withLock {
            self.cliCalls += 1
            return self.cliResults.isEmpty ? self.defaultCLI : self.cliResults.removeFirst()
        }
    }
}

/// A manual clock and scheduler: nothing runs until the test advances time. Timers follow uptime, as Dispatch's do,
/// so setting the wall clock (`now`) back or forward does not move them.
@MainActor
final class ManualMonitorClock {
    struct Pending {
        var id: Int
        var due: TimeInterval
        var action: @MainActor () -> Void
    }

    var now: Date
    var systemState = OrcaAgentMonitor.SystemState()
    private var uptime: TimeInterval = 0
    private var pending: [Pending] = []
    private var nextID = 0
    /// When true, background work waits for ``finishBackground()``.
    var defersBackground = false
    private typealias Work = (work: @Sendable () -> OrcaFetchResult, completion: @MainActor (OrcaFetchResult) -> Void)
    private var backgroundQueue: [Work] = []

    init(now: Date) {
        self.now = now
    }

    var environment: OrcaAgentMonitor.Environment {
        OrcaAgentMonitor.Environment(
            now: { [unowned self] in self.now },
            schedule: { [unowned self] delay, action in
                let id = self.nextID
                self.nextID += 1
                self.pending.append(Pending(id: id, due: self.uptime + delay, action: action))
                return { [weak self] in self?.pending.removeAll { $0.id == id } }
            },
            background: { [unowned self] work, completion in
                if self.defersBackground {
                    self.backgroundQueue.append((work, completion))
                } else {
                    completion(work())
                }
            },
            observesSystemEvents: false,
            currentSystemState: { [unowned self] in self.systemState })
    }

    /// Seconds until the next scheduled poll, or nil when none is scheduled.
    var nextDelay: TimeInterval? {
        self.pending.map { $0.due - self.uptime }.min()
    }

    var scheduledCount: Int {
        self.pending.count
    }

    /// Moves time forward, running whatever falls due.
    func advance(by seconds: TimeInterval) {
        let target = self.uptime + seconds
        while let next = self.pending.filter({ $0.due <= target }).min(by: { $0.due < $1.due }) {
            self.pending.removeAll { $0.id == next.id }
            self.now = self.now.addingTimeInterval(next.due - self.uptime)
            self.uptime = next.due
            next.action()
        }
        self.now = self.now.addingTimeInterval(target - self.uptime)
        self.uptime = target
    }

    func finishBackground() {
        while !self.backgroundQueue.isEmpty {
            let next = self.backgroundQueue.removeFirst()
            next.completion(next.work())
        }
    }
}

@MainActor
struct OrcaAgentMonitorTests {
    static let start = AgentActivityRecorderTests.morning

    static func agent(_ id: String, _ state: OrcaAgentState) -> OrcaAgent {
        AgentActivityRecorderTests.agent(id, state, since: start.addingTimeInterval(-60))
    }

    struct Harness {
        let monitor: OrcaAgentMonitor
        let transport: ScriptedOrcaTransport
        let clock: ManualMonitorClock
        let updates: UpdateLog
    }

    @MainActor
    final class UpdateLog {
        var snapshots: [OrcaAgentsSnapshot] = []
        var peaks: [OrcaAgentsPeak] = []
        var last: OrcaAgentsSnapshot? {
            self.snapshots.last
        }
    }

    static func harness(
        start shouldStart: Bool = true,
        at now: Date = start,
        configure: (ScriptedOrcaTransport) -> Void = { _ in },
        trace: (@MainActor (OrcaAgentMonitor.FeedState) -> Void)? = nil) -> Harness
    {
        let transport = ScriptedOrcaTransport()
        configure(transport)
        let clock = ManualMonitorClock(now: now)
        let recorder = AgentActivityRecorder(
            fileURL: nil, calendar: AgentActivityRecorderTests.calendar, now: now)
        let monitor = OrcaAgentMonitor(
            transport: transport, recorder: recorder, environment: clock.environment, trace: trace)
        let log = UpdateLog()
        if shouldStart {
            monitor.start { snapshot, peak in
                log.snapshots.append(snapshot)
                log.peaks.append(peak)
            }
        }
        return Harness(monitor: monitor, transport: transport, clock: clock, updates: log)
    }

    // MARK: Cadence

    @Test
    func `polls every 3 seconds while an agent is active`() {
        let harness = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        #expect(harness.transport.socketCallCount == 1)
        #expect(harness.updates.last?.status == .ready)
        #expect(harness.updates.last?.activeCount == 1)
        #expect(harness.clock.nextDelay == 3)
        harness.clock.advance(by: 9)
        #expect(harness.transport.socketCallCount == 4)
    }

    @Test
    func `an agent waiting on the user keeps the fast cadence`() {
        let harness = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .needsApproval)]) }
        #expect(harness.clock.nextDelay == 3)
    }

    @Test
    func `polls every 15 seconds when nothing is active`() {
        let harness = Self.harness {
            $0.defaultSocket = .agents([Self.agent("a", .finished), Self.agent("b", .unknown)])
        }
        #expect(harness.clock.nextDelay == 15)
        harness.clock.advance(by: 30)
        #expect(harness.transport.socketCallCount == 3)
    }

    @Test
    func `polls every minute while Orca is not running, and says whether it is installed`() {
        let harness = Self.harness { $0.defaultSocket = .notRunning }
        #expect(harness.updates.last?.status == .notRunning)
        #expect(harness.clock.nextDelay == 60)

        harness.transport.installed = false
        harness.clock.advance(by: 60)
        #expect(harness.updates.last?.status == .notInstalled)
        #expect(harness.updates.last?.agents.isEmpty == true)
        #expect(harness.clock.nextDelay == 60)
    }

    @Test
    func `Orca launching wakes the monitor at once and polls quickly while it starts`() {
        let harness = Self.harness { $0.defaultSocket = .notRunning }
        #expect(harness.clock.nextDelay == 60)
        harness.clock.advance(by: 10)
        harness.transport.running = true
        harness.monitor.handle(.orcaLaunched)
        #expect(harness.transport.socketCallCount == 2)
        // Still starting: its runtime is not up yet, which is not a failure during the grace period.
        #expect(harness.updates.last?.status == .notRunning)
        #expect(harness.clock.nextDelay == 3)
        harness.transport.queueSocket(.agents([Self.agent("a", .working)]))
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.status == .ready)
    }

    @Test
    func `the launch grace ends`() {
        let harness = Self.harness { $0.defaultSocket = .notRunning }
        harness.monitor.handle(.orcaLaunched)
        harness.clock.advance(by: 30)
        #expect(harness.clock.nextDelay == 60)
    }

    @Test
    func `Orca quitting is noticed at once`() {
        let harness = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        harness.transport.defaultSocket = .notRunning
        harness.monitor.handle(.orcaTerminated)
        #expect(harness.updates.last?.status == .notRunning)
        #expect(harness.clock.nextDelay == 60)
        #expect(harness.clock.scheduledCount == 1)
    }

    // MARK: Failures and fallback

    @Test
    func `a vanished Orca's agents are kept for two polls, then cleared`() {
        let harness = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        let takenAt = harness.updates.last?.takenAt
        harness.transport.defaultSocket = .failed(.socket(.connectionClosed))
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.status == .unreachable)
        #expect(harness.updates.last?.agents.count == 1)
        #expect(harness.updates.last?.takenAt == takenAt)
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.agents.count == 1)
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.status == .unreachable)
        #expect(harness.updates.last?.agents.isEmpty == true)
    }

    @Test
    func `after three socket failures the CLI is tried, at most once a minute`() {
        let harness = Self.harness { $0.defaultSocket = .failed(.socket(.connectionClosed)) }
        harness.transport.defaultCLI = .agents([Self.agent("a", .working)])
        #expect(harness.transport.cliCallCount == 0)
        harness.clock.advance(by: 15)
        #expect(harness.transport.cliCallCount == 0)
        harness.clock.advance(by: 15)
        #expect(harness.transport.socketCallCount == 3)
        #expect(harness.transport.cliCallCount == 1)
        #expect(harness.updates.last?.status == .ready)
        #expect(harness.updates.last?.activeCount == 1)

        // The socket keeps being tried; the fallback's reading stands until the CLI may run again.
        harness.clock.advance(by: 57)
        #expect(harness.transport.cliCallCount == 1)
        #expect(harness.updates.last?.status == .ready)
        harness.clock.advance(by: 3)
        #expect(harness.transport.cliCallCount == 2)
    }

    @Test
    func `the socket recovering ends the fallback`() {
        let harness = Self.harness { $0.defaultSocket = .failed(.socket(.connectionClosed)) }
        harness.transport.defaultCLI = .agents([Self.agent("a", .working)])
        harness.clock.advance(by: 30)
        #expect(harness.transport.cliCallCount == 1)
        harness.transport.defaultSocket = .agents([Self.agent("a", .working), Self.agent("b", .working)])
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.activeCount == 2)
        harness.transport.defaultSocket = .failed(.socket(.connectionClosed))
        // Three fresh failures before the CLI runs again.
        harness.clock.advance(by: 6)
        #expect(harness.transport.cliCallCount == 1)
    }

    @Test
    func `a format change is shown once the CLI confirms it`() {
        let harness = Self.harness { $0.defaultSocket = .formatChanged }
        harness.transport.defaultCLI = .formatChanged
        #expect(harness.updates.last?.status == .unreachable)
        harness.clock.advance(by: 30)
        #expect(harness.transport.cliCallCount == 1)
        #expect(harness.updates.last?.status == .formatChanged)
        harness.clock.advance(by: 15)
        #expect(harness.updates.last?.status == .formatChanged)
        #expect(harness.transport.cliCallCount == 1)
    }

    @Test
    func `a confirmed format change stays until Orca answers readably`() {
        let harness = Self.harness { $0.defaultSocket = .formatChanged }
        harness.transport.defaultCLI = .formatChanged
        harness.clock.advance(by: 30)
        #expect(harness.updates.last?.status == .formatChanged)
        // The socket now fails at the transport level and the CLI may not run yet: still a format change.
        harness.transport.defaultSocket = .failed(.socket(.connectionClosed))
        harness.clock.advance(by: 15)
        #expect(harness.updates.last?.status == .formatChanged)
        #expect(harness.transport.cliCallCount == 1)
        harness.transport.defaultSocket = .agents([Self.agent("a", .finished)])
        harness.clock.advance(by: 15)
        #expect(harness.updates.last?.status == .ready)
    }

    @Test
    func `an earlier fallback list does not hide a newer confirmed format change`() {
        let harness = Self.harness { $0.defaultSocket = .failed(.socket(.connectionClosed)) }
        harness.transport.queueCLI(.agents([Self.agent("a", .working)]), .formatChanged)
        harness.clock.advance(by: 30)
        #expect(harness.updates.last?.status == .ready)
        #expect(harness.monitor.reading.source == .cli)
        // A minute on, the CLI says the format changed; the older list no longer stands.
        harness.clock.advance(by: 60)
        #expect(harness.transport.cliCallCount == 2)
        #expect(harness.updates.last?.status == .formatChanged)
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.status == .formatChanged)
    }

    @Test
    func `the reading says where the agents came from and how complete and fresh they are`() {
        let harness = Self.harness { $0.queueSocket(.agents([Self.agent("a", .working)], gap: .workspaces)) }
        let first = harness.clock.now
        #expect(harness.monitor.reading == OrcaAgentMonitor.Reading(
            source: .socket, lastSuccessAt: first, gap: .workspaces, isHeldOver: false))

        harness.transport.defaultSocket = .failed(.socket(.connectionClosed))
        harness.clock.advance(by: 3)
        #expect(harness.monitor.reading == OrcaAgentMonitor.Reading(
            source: .socket, lastSuccessAt: first, gap: .workspaces, isHeldOver: true,
            failure: .socket(.connectionClosed)))
        harness.clock.advance(by: 3)
        // The third failure runs the CLI, which fails too: the list is gone and the count unknown, dated when Orca
        // last answered rather than now. No list is shown, so none is partial.
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.agents.isEmpty == true)
        #expect(harness.updates.last?.takenAt == first)
        #expect(harness.monitor.reading == OrcaAgentMonitor.Reading(
            source: nil, lastSuccessAt: first, isHeldOver: false, failure: .socket(.connectionClosed)))
    }

    @Test
    func `a timed-out poll reads as slow while the last list stands, then as not responding`() {
        let harness = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        #expect(harness.monitor.reading.isSlow == false)
        harness.transport.defaultSocket = .failed(.socket(.timedOut))
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.status == .unreachable)
        #expect(harness.monitor.reading.isSlow)
        harness.clock.advance(by: 3)
        #expect(harness.monitor.reading.isSlow)
        // Past two missed polls the list is dropped: Orca is no longer just slow.
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.agents.isEmpty == true)
        #expect(harness.monitor.reading.isSlow == false)
        // Any other failure is never called slow.
        let closed = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        closed.transport.defaultSocket = .failed(.socket(.connectionClosed))
        closed.clock.advance(by: 3)
        #expect(closed.monitor.reading.isSlow == false)
    }

    @Test
    func `feed changes are traced once per transition, never per poll`() {
        final class Log {
            var states: [OrcaAgentMonitor.FeedState] = []
        }
        let log = Log()
        let harness = Self.harness(
            configure: { $0.defaultSocket = .agents([Self.agent("a", .working)]) },
            trace: { log.states.append($0) })
        harness.clock.advance(by: 9)
        #expect(log.states.count == 1)
        #expect(log.states.last == OrcaAgentMonitor.FeedState(
            status: .ready, gap: nil, isHeldOver: false, source: .socket, failure: nil))

        harness.transport.defaultSocket = .agents([Self.agent("a", .working)], gap: .agents)
        harness.clock.advance(by: 6)
        #expect(log.states.count == 2)
        #expect(log.states.last?.gap == .agents)

        harness.transport.defaultSocket = .failed(.socket(.timedOut))
        harness.clock.advance(by: 3)
        #expect(log.states.count == 3)
        #expect(log.states.last?.status == .unreachable)
        #expect(log.states.last?.failure == .socket(.timedOut))

        #expect(log.states.map(\.description) == [
            "Orca feed: status ready, list complete, held over no, source socket, error none",
            "Orca feed: status ready, list partial (missing agents), held over no, source socket, error none",
            "Orca feed: status unreachable, list partial (missing agents), held over yes, source socket, "
                + "error \"Orca did not answer in time\"",
        ])
        // Nothing the log says names an agent or workspace.
        #expect(!log.states.map(\.description).joined().contains("Fictional"))
    }

    @Test
    func `a held-over fallback list is marked as such`() {
        let harness = Self.harness { $0.defaultSocket = .failed(.socket(.connectionClosed)) }
        harness.transport.defaultCLI = .agents([Self.agent("a", .working)])
        harness.clock.advance(by: 30)
        let fallbackAt = harness.clock.now
        #expect(harness.monitor.reading.isHeldOver == false)
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.takenAt == fallbackAt)
        #expect(harness.monitor.reading == OrcaAgentMonitor.Reading(
            source: .cli, lastSuccessAt: fallbackAt, isHeldOver: true, failure: .socket(.connectionClosed)))
    }

    @Test
    func `a runtime missing while Orca's app runs counts as a failure`() {
        let harness = Self.harness {
            $0.defaultSocket = .notRunning
            $0.running = true
        }
        #expect(harness.updates.last?.status == .unreachable)
        harness.transport.defaultCLI = .agents([Self.agent("a", .working)])
        harness.clock.advance(by: 30)
        #expect(harness.transport.cliCallCount == 1)
        #expect(harness.updates.last?.status == .ready)
    }

    @Test
    func `a clock turned back does not hold up the fallback`() {
        let harness = Self.harness { $0.defaultSocket = .failed(.socket(.connectionClosed)) }
        harness.clock.advance(by: 30)
        #expect(harness.transport.cliCallCount == 1)
        harness.clock.now = harness.clock.now.addingTimeInterval(-3600)
        harness.clock.advance(by: 15)
        #expect(harness.transport.cliCallCount == 2)
    }

    // MARK: Pausing

    @Test
    func `polling pauses while the display sleeps and resumes at once on wake`() {
        let harness = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        harness.monitor.handle(.displaySlept)
        #expect(harness.monitor.isPaused)
        #expect(harness.clock.scheduledCount == 0)
        harness.clock.advance(by: 600)
        #expect(harness.transport.socketCallCount == 1)
        harness.monitor.handle(.displayWoke)
        #expect(harness.transport.socketCallCount == 2)
        #expect(harness.clock.nextDelay == 3)
    }

    @Test
    func `a locked session stays paused until it is unlocked`() {
        let harness = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        harness.monitor.handle(.sessionLocked)
        harness.monitor.handle(.displaySlept)
        harness.monitor.handle(.displayWoke)
        #expect(harness.monitor.isPaused)
        #expect(harness.transport.socketCallCount == 1)
        harness.monitor.handle(.sessionUnlocked)
        #expect(!harness.monitor.isPaused)
        #expect(harness.transport.socketCallCount == 2)

        harness.monitor.handle(.sessionResigned)
        #expect(harness.clock.scheduledCount == 0)
        harness.monitor.handle(.sessionActivated)
        #expect(harness.transport.socketCallCount == 3)
    }

    @Test
    func `asking for a refresh polls now, even while paused`() {
        let harness = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .finished)]) }
        harness.monitor.refreshNow()
        #expect(harness.transport.socketCallCount == 2)
        #expect(harness.clock.scheduledCount == 1)
        harness.monitor.handle(.displaySlept)
        harness.monitor.refreshNow()
        #expect(harness.transport.socketCallCount == 3)
        // A refresh while paused does not restart the timer.
        #expect(harness.clock.scheduledCount == 0)
    }

    @Test
    func `a refresh during a poll runs once that poll ends`() {
        let harness = Self.harness(start: false) { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        harness.clock.defersBackground = true
        harness.monitor.start { _, _ in }
        harness.monitor.refreshNow()
        harness.monitor.refreshNow()
        #expect(harness.transport.socketCallCount == 0)
        harness.clock.finishBackground()
        #expect(harness.transport.socketCallCount == 2)
        #expect(harness.clock.scheduledCount == 1)
    }

    @Test
    func `stopping drops a reading still in flight and stops polling`() {
        let harness = Self.harness(start: false) { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        harness.clock.defersBackground = true
        var updates = 0
        harness.monitor.start { _, _ in updates += 1 }
        harness.monitor.stop()
        harness.clock.finishBackground()
        #expect(updates == 0)
        #expect(harness.clock.scheduledCount == 0)
        harness.monitor.refreshNow()
        #expect(harness.clock.scheduledCount == 0)
    }

    @Test
    func `a pause left over from before a stop does not block the next start`() {
        let harness = Self.harness { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        harness.monitor.handle(.sessionLocked)
        harness.monitor.stop()
        // The unlock happened while stopped, so no observer saw it.
        harness.monitor.start { _, _ in }
        #expect(!harness.monitor.isPaused)
        #expect(harness.transport.socketCallCount == 2)
        #expect(harness.clock.nextDelay == 3)
    }

    @Test
    func `starting while the display sleeps or the session is locked waits for it`() {
        let harness = Self.harness(start: false) { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        harness.clock.systemState = OrcaAgentMonitor.SystemState(displayAsleep: true, sessionLocked: true)
        harness.monitor.start { _, _ in }
        #expect(harness.monitor.isPaused)
        #expect(harness.transport.socketCallCount == 0)
        harness.monitor.handle(.displayWoke)
        #expect(harness.transport.socketCallCount == 0)
        harness.monitor.handle(.sessionUnlocked)
        #expect(harness.transport.socketCallCount == 1)
    }

    @Test
    func `a reading begun before a lock is dropped`() {
        let harness = Self.harness(start: false) { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        harness.clock.defersBackground = true
        var updates = 0
        harness.monitor.start { _, _ in updates += 1 }
        // A scheduled poll queued behind the one in flight.
        harness.monitor.handle(.orcaTerminated)
        harness.monitor.handle(.sessionLocked)
        harness.clock.finishBackground()
        #expect(updates == 0)
        #expect(harness.monitor.peak == .none)
        // Nothing was replayed through the lock.
        #expect(harness.transport.socketCallCount == 1)
        #expect(harness.clock.scheduledCount == 0)
        harness.monitor.handle(.sessionUnlocked)
        harness.clock.finishBackground()
        #expect(updates == 1)
        #expect(harness.transport.socketCallCount == 2)
    }

    @Test
    func `a refresh asked for during a lock still runs once the poll in flight ends`() {
        let harness = Self.harness(start: false) { $0.defaultSocket = .agents([Self.agent("a", .working)]) }
        harness.clock.defersBackground = true
        harness.monitor.start { _, _ in }
        harness.monitor.handle(.sessionLocked)
        harness.monitor.refreshNow()
        harness.monitor.refreshNow()
        harness.clock.finishBackground()
        // The first poll was fenced off; the refresh ran, and the one queued behind it ran as a refresh too.
        #expect(harness.transport.socketCallCount == 3)
        #expect(harness.clock.scheduledCount == 0)
    }

    // MARK: Peak

    @Test
    func `the peak is recorded and delivered with every snapshot`() {
        let harness = Self.harness {
            $0.queueSocket(
                .agents([Self.agent("a", .working), Self.agent("b", .needsAnswer)]),
                .agents([Self.agent("a", .working)]))
            $0.defaultSocket = .agents([])
        }
        #expect(harness.updates.peaks.last?.count == 2)
        harness.clock.advance(by: 3)
        #expect(harness.updates.last?.activeCount == 1)
        #expect(harness.updates.peaks.last?.count == 2)
        harness.transport.defaultSocket = .notRunning
        harness.clock.advance(by: 15)
        #expect(harness.updates.last?.status == .notRunning)
        #expect(harness.updates.peaks.last?.count == 2)
    }

    @Test
    func `a display asleep across midnight does not carry agents into the new day`() {
        // Starts shortly before midnight: hours of 3-second polls would hold the main actor for seconds.
        let harness = Self.harness(at: AgentActivityRecorderTests.midnight.addingTimeInterval(-120)) {
            $0.defaultSocket = .agents([Self.agent("a", .working), Self.agent("b", .working)])
        }
        let midnight = AgentActivityRecorderTests.midnight
        // Poll up to a minute before midnight, then sleep through it.
        harness.clock.advance(by: midnight.timeIntervalSince(harness.clock.now) - 60)
        #expect(harness.updates.peaks.last?.count == 2)
        harness.monitor.handle(.displaySlept)
        harness.clock.advance(by: 3600)
        let survivor = AgentActivityRecorderTests.agent("a", .working, since: midnight.addingTimeInterval(1800))
        harness.transport.defaultSocket = .agents([survivor])
        harness.monitor.handle(.displayWoke)
        #expect(harness.updates.peaks.last == OrcaAgentsPeak(count: 1, at: midnight.addingTimeInterval(1800)))
    }

    @Test
    func `readings running on across midnight carry the active agents into the new day`() {
        let harness = Self.harness(at: AgentActivityRecorderTests.midnight.addingTimeInterval(-119)) {
            $0.defaultSocket = .agents([Self.agent("a", .working), Self.agent("b", .working)])
        }
        let midnight = AgentActivityRecorderTests.midnight
        harness.clock.advance(by: midnight.timeIntervalSince(harness.clock.now) + 2)
        #expect(harness.updates.peaks.last == OrcaAgentsPeak(count: 2, at: midnight))
    }

    // MARK: Live transport

    @Test
    nonisolated func `the CLI runs with a fixed environment and no Orca session variables`() {
        let environment = OrcaLiveTransport.cliEnvironment(from: [
            "ORCA_CLI_COMMAND": "/tmp/elsewhere", "ORCA_AGENT_SESSION_ID": "x", "NODE_OPTIONS": "--require /tmp/x.js",
            "ELECTRON_RUN_AS_NODE": "1", "HOME": "/Users/example", "PATH": "/tmp/evil:/usr/bin", "LANG": "en_US.UTF-8",
        ])
        #expect(environment == [
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/Users/example", "LANG": "en_US.UTF-8",
        ])

        // A real child sees exactly that.
        let output = OrcaLiveTransport.run(URL(fileURLWithPath: "/usr/bin/env"), arguments: [])
        let text = output.map { String(decoding: $0, as: UTF8.self) } ?? ""
        #expect(text.contains("PATH=/usr/bin:/bin:/usr/sbin:/sbin"))
        #expect(!text.contains("ORCA_"))
        #expect(!text.contains("NODE_OPTIONS"))
    }

    @Test
    nonisolated func `the CLI's output is used only when it exits cleanly`() {
        #expect(OrcaLiveTransport.run(URL(fileURLWithPath: "/bin/echo"), arguments: ["hello"])
            == Data("hello\n".utf8))
        #expect(OrcaLiveTransport.run(URL(fileURLWithPath: "/usr/bin/false"), arguments: []) == nil)
        #expect(OrcaLiveTransport.run(URL(fileURLWithPath: "/nonexistent/orca"), arguments: []) == nil)
    }

    @Test
    func `the CLI is found only inside Orca's bundle`() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("orca-app-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let app = root.appendingPathComponent("Orca.app", isDirectory: true)
        let bin = app.appendingPathComponent("Contents/Resources/bin", isDirectory: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: true)
        let cli = bin.appendingPathComponent("orca")
        FileManager.default.createFile(atPath: cli.path, contents: Data("#!/bin/sh\n".utf8),
                                       attributes: [.posixPermissions: 0o755])
        #expect(OrcaLiveTransport.cliURL(inApp: app)?.lastPathComponent == "orca")

        #expect(chmod(cli.path, 0o777) == 0)
        #expect(OrcaLiveTransport.cliURL(inApp: app) == nil)

        // A link out of the bundle is refused.
        let outside = root.appendingPathComponent("elsewhere")
        FileManager.default.createFile(atPath: outside.path, contents: Data("#!/bin/sh\n".utf8),
                                       attributes: [.posixPermissions: 0o755])
        try FileManager.default.removeItem(at: cli)
        try FileManager.default.createSymbolicLink(at: cli, withDestinationURL: outside)
        #expect(OrcaLiveTransport.cliURL(inApp: app) == nil)
    }
}
