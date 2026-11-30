import AppKit
import Foundation

// MARK: - Orca agent feed

/// What one reading of Orca produced.
public enum OrcaFetchResult: Sendable, Equatable {
    /// Orca's agents. `gap` says what Orca's answer left out (workspaces, or agent rows that could not be read), so
    /// the count is a lower bound; nil when it is complete.
    case agents([OrcaAgent], gap: OrcaListGap? = nil)
    /// Orca is installed but not running (no runtime, or its process is gone).
    case notRunning
    /// Orca answered with a shape Token Bar does not understand.
    case formatChanged
    /// Orca did not answer: refused, timed out, closed, or answered for another request.
    case failed(OrcaFeedFailure)
}

/// Why Orca could not be read. Carries no token, path, payload or text, so it is safe to log.
public enum OrcaFeedFailure: Sendable, Equatable, CustomStringConvertible {
    /// A runtime socket call failed.
    case socket(OrcaRuntimeError)
    /// Orca's app is running but its runtime is not where Token Bar looks.
    case runtimeMissing
    /// The CLI fallback could not run or did not answer in time.
    case cli

    /// Orca took longer than the deadline to answer: busy, not gone.
    public var isTimeout: Bool {
        self == .socket(.timedOut)
    }

    public var description: String {
        switch self {
        case let .socket(error): error.description
        case .runtimeMissing: "Orca is running but its runtime was not found"
        case .cli: "Orca's CLI did not answer"
        }
    }
}

/// Where the monitor reads Orca from. The live transport reads Orca's runtime socket and runs its CLI; tests inject
/// their own. A push source (an Orca plugin bridge, say) could later replace polling behind ``OrcaAgentFeeding``
/// by feeding results to the same ``OrcaAgentMonitor/ingest(_:viaFallback:)`` path.
public protocol OrcaFeedTransport: Sendable {
    /// Whether Orca.app is installed. Called on the main actor, only when Orca is not answering.
    func isInstalled() -> Bool
    /// Whether an Orca process is running, as the window server sees it. Called on the main actor.
    func isRunning() -> Bool
    /// Reads Orca over its runtime socket. Blocks; called off the main actor.
    func fetchFromSocket() -> OrcaFetchResult
    /// Reads Orca through `orca worktree ps --json`. Blocks for a second or two; called off the main actor.
    func fetchFromCLI() -> OrcaFetchResult
}

/// Polls Orca for its agents, records today's peak, and delivers both on the main actor.
///
/// Cadence: every 3 s while any agent is active (which includes every agent waiting on the user), every 15 s when
/// none is, and every 60 s while Orca is not running or not installed. Orca launching wakes it at once (and polls
/// every 3 s for 30 s while Orca starts up); Orca quitting polls at once.
///
/// Failures: after 3 consecutive socket failures it also runs Orca's CLI, at most once per 60 s. While Orca does not
/// answer, the last agents are kept, as `.unreachable` and dated when they were read, for up to two polls; then the
/// list empties, which means the count is unknown (not zero). A changed format, once the CLI confirms it, shows
/// `.formatChanged` until Orca answers in a shape Token Bar reads again or stops running.
///
/// ``reading`` says what stands behind the current snapshot (its source, whether it is complete, whether it is a
/// held-over list, and when Orca last answered); it is updated before each delivery.
///
/// Polling pauses while the display sleeps or the session is locked or switched away, starting from the state the
/// system is in when the monitor starts; a reading begun before a pause or resume is dropped, and the next reading
/// seeds the peak afresh (see ``AgentActivityRecorder``).
@MainActor
public final class OrcaAgentMonitor: OrcaAgentFeeding {
    /// Timers and threads, injectable so tests drive the monitor with a manual clock.
    public struct Environment {
        public var now: @MainActor () -> Date
        /// Runs `action` after `delay` seconds; returns a function that cancels it.
        public var schedule: @MainActor (_ delay: TimeInterval, _ action: @escaping @MainActor () -> Void)
            -> @MainActor () -> Void
        /// Runs `work` off the main actor, then `completion` on it with the result.
        public var background: @MainActor (
            _ work: @escaping @Sendable () -> OrcaFetchResult,
            _ completion: @escaping @MainActor (OrcaFetchResult) -> Void) -> Void
        /// Whether to observe NSWorkspace launches, display sleep and session locks.
        public var observesSystemEvents: Bool
        /// The display and session state right now, read when the monitor starts (observers only see changes).
        public var currentSystemState: @MainActor () -> SystemState

        public init(
            now: @escaping @MainActor () -> Date,
            schedule: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> @MainActor () -> Void,
            background: @escaping @MainActor (
                @escaping @Sendable () -> OrcaFetchResult,
                @escaping @MainActor (OrcaFetchResult) -> Void) -> Void,
            observesSystemEvents: Bool,
            currentSystemState: @escaping @MainActor () -> SystemState = { SystemState() })
        {
            self.now = now
            self.schedule = schedule
            self.background = background
            self.observesSystemEvents = observesSystemEvents
            self.currentSystemState = currentSystemState
        }

        public static var live: Environment {
            let queue = DispatchQueue(label: "TokenBarDock.OrcaAgentMonitor", qos: .utility)
            return Environment(
                now: { Date() },
                schedule: { delay, action in
                    let item = DispatchWorkItem {
                        MainActor.assumeIsolated { action() }
                    }
                    DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
                    return { item.cancel() }
                },
                background: { work, completion in
                    queue.async {
                        let result = work()
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { completion(result) }
                        }
                    }
                },
                observesSystemEvents: true,
                currentSystemState: { SystemState.live() })
        }
    }

    /// Whether the display sleeps and the session is locked or switched away.
    public struct SystemState: Sendable, Equatable {
        public var displayAsleep: Bool
        public var sessionLocked: Bool
        public var sessionInactive: Bool

        public init(displayAsleep: Bool = false, sessionLocked: Bool = false, sessionInactive: Bool = false) {
            self.displayAsleep = displayAsleep
            self.sessionLocked = sessionLocked
            self.sessionInactive = sessionInactive
        }

        /// From the window server: the main display's sleep state and the console session's dictionary.
        public static func live() -> SystemState {
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            return SystemState(
                displayAsleep: CGDisplayIsAsleep(CGMainDisplayID()) != 0,
                sessionLocked: session?["CGSSessionScreenIsLocked"] as? Bool == true,
                sessionInactive: session.map { $0[kCGSessionOnConsoleKey as String] as? Bool == false } ?? false)
        }
    }

    /// What stands behind the current snapshot.
    public struct Reading: Sendable, Equatable {
        public enum Source: Sendable, Equatable {
            /// Orca's runtime socket.
            case socket
            /// Orca's CLI, the fallback, read at most once a minute.
            case cli
        }

        /// Where the agents shown came from; nil when none are shown.
        public var source: Source?
        /// When Orca last answered with a usable list (the agents shown, when there are any); nil if it never has.
        public var lastSuccessAt: Date?
        /// What the list shown left out (workspaces or agents), so counts and the peak are lower bounds; nil when it
        /// is complete or no list is shown.
        public var gap: OrcaListGap?
        /// True when the agents shown are a list held over from an earlier poll, not this poll's.
        public var isHeldOver: Bool
        /// Why this poll could not read Orca; nil when it did.
        public var failure: OrcaFeedFailure?

        public init(
            source: Source?,
            lastSuccessAt: Date?,
            gap: OrcaListGap? = nil,
            isHeldOver: Bool,
            failure: OrcaFeedFailure? = nil)
        {
            self.source = source
            self.lastSuccessAt = lastSuccessAt
            self.gap = gap
            self.isHeldOver = isHeldOver
            self.failure = failure
        }

        public static let none = Reading(source: nil, lastSuccessAt: nil, isHeldOver: false)

        /// False when the list shown left workspaces or agents out.
        public var isComplete: Bool {
            self.gap == nil
        }

        /// Orca's socket timed out this poll, but the list it gave a poll or two ago is still shown: it is slow to
        /// answer, not gone.
        public var isSlow: Bool {
            self.failure?.isTimeout == true && self.isHeldOver && self.source == .socket
        }
    }

    /// What stands behind the AGENTS counts, as the log records it when it changes. No names, IDs, token or text.
    public struct FeedState: Sendable, Equatable, CustomStringConvertible {
        public var status: OrcaFeedStatus
        public var gap: OrcaListGap?
        public var isHeldOver: Bool
        public var source: Reading.Source?
        public var failure: OrcaFeedFailure?

        public init(
            status: OrcaFeedStatus,
            gap: OrcaListGap?,
            isHeldOver: Bool,
            source: Reading.Source?,
            failure: OrcaFeedFailure?)
        {
            self.status = status
            self.gap = gap
            self.isHeldOver = isHeldOver
            self.source = source
            self.failure = failure
        }

        public var description: String {
            let list = self.gap.map { "partial (missing \($0.rawValue))" } ?? "complete"
            let source = self.source.map { $0 == .socket ? "socket" : "cli" } ?? "none"
            return "Orca feed: status \(self.status), list \(list), held over \(self.isHeldOver ? "yes" : "no"), "
                + "source \(source), error \(self.failure.map { "\"\($0)\"" } ?? "none")"
        }
    }

    /// System events that change how the monitor polls.
    public enum SystemEvent: Sendable, Equatable {
        case orcaLaunched
        case orcaTerminated
        case displaySlept
        case displayWoke
        case sessionLocked
        case sessionUnlocked
        case sessionResigned
        case sessionActivated
        case systemWoke
    }

    public enum Cadence {
        public static let active: TimeInterval = 3
        public static let idle: TimeInterval = 15
        public static let notRunning: TimeInterval = 60
        /// The fastest the CLI fallback runs.
        public static let fallback: TimeInterval = 60
        /// After Orca launches, poll at the active cadence this long so its runtime is found as soon as it is up.
        public static let launchGrace: TimeInterval = 30
    }

    static let failuresBeforeFallback = 3
    /// Polls a vanished Orca's last agents are kept for.
    static let pollsKeptWhenUnreachable = 2

    public private(set) var snapshot: OrcaAgentsSnapshot
    public private(set) var peak: OrcaAgentsPeak = .none
    public private(set) var reading: Reading = .none

    private let transport: any OrcaFeedTransport
    private let recorder: AgentActivityRecorder
    private let environment: Environment
    /// Told each time ``FeedState`` changes (transitions only, not every poll), for the app's log.
    private let trace: (@MainActor (FeedState) -> Void)?
    private var lastTraced: FeedState?

    private var onUpdate: (@MainActor (OrcaAgentsSnapshot, OrcaAgentsPeak) -> Void)?
    private var isStarted = false
    /// Bumped by `stop()`, and at every pause and resume, so a reading still in flight is dropped.
    private var generation = 0
    private var isPolling = false
    /// A poll asked for while one was running: nil for none, true when it was a refresh that ignores a pause.
    private var queuedPollIsForced: Bool?
    private var cancelScheduledPoll: (@MainActor () -> Void)?
    private var pauseReasons: Set<PauseReason> = []
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    private var consecutiveSocketFailures = 0
    private var lastFallbackAttempt: Date?
    /// The CLI confirmed that Orca's format changed; it stands until a readable answer or Orca stops running.
    private var formatChangeConfirmed = false
    /// The last agents Orca reported, and when.
    private var lastGood: (agents: [OrcaAgent], at: Date, viaFallback: Bool, gap: OrcaListGap?)?
    private var missedPolls = 0
    private var launchGraceUntil: Date?

    private enum PauseReason: Hashable {
        case displayAsleep
        case sessionLocked
        case sessionInactive
    }

    public init(
        transport: any OrcaFeedTransport = OrcaLiveTransport(),
        recorder: AgentActivityRecorder,
        environment: Environment = .live,
        trace: (@MainActor (FeedState) -> Void)? = nil)
    {
        self.transport = transport
        self.recorder = recorder
        self.environment = environment
        self.trace = trace
        self.snapshot = .unavailable(.notRunning, at: environment.now())
    }

    // MARK: OrcaAgentFeeding

    public func start(onUpdate: @escaping @MainActor (OrcaAgentsSnapshot, OrcaAgentsPeak) -> Void) {
        self.onUpdate = onUpdate
        guard !self.isStarted else { return }
        self.isStarted = true
        // Observers report changes only, and none ran while stopped: start from the system's current state.
        let state = self.environment.currentSystemState()
        self.pauseReasons = []
        if state.displayAsleep { self.pauseReasons.insert(.displayAsleep) }
        if state.sessionLocked { self.pauseReasons.insert(.sessionLocked) }
        if state.sessionInactive { self.pauseReasons.insert(.sessionInactive) }
        if self.environment.observesSystemEvents {
            self.observeSystemEvents()
        }
        self.poll()
    }

    public func stop() {
        guard self.isStarted else { return }
        self.isStarted = false
        self.generation += 1
        self.isPolling = false
        self.queuedPollIsForced = nil
        self.pauseReasons = []
        self.launchGraceUntil = nil
        self.cancelScheduledPoll?()
        self.cancelScheduledPoll = nil
        for observer in self.observers {
            observer.center.removeObserver(observer.token)
        }
        self.observers.removeAll()
        self.recorder.stop()
    }

    public func refreshNow() {
        guard self.isStarted else { return }
        // Asked for by someone looking at the screen, so it runs even while polling is paused.
        self.poll(force: true)
    }

    /// Whether polling is paused for the display or the session.
    public var isPaused: Bool {
        !self.pauseReasons.isEmpty
    }

    // MARK: System events

    public func handle(_ event: SystemEvent) {
        switch event {
        case .orcaLaunched:
            self.launchGraceUntil = self.environment.now().addingTimeInterval(Cadence.launchGrace)
            self.poll()
        case .orcaTerminated:
            self.poll()
        case .displaySlept:
            self.pause(.displayAsleep)
        case .displayWoke:
            self.resume(.displayAsleep)
        case .sessionLocked:
            self.pause(.sessionLocked)
        case .sessionUnlocked:
            self.resume(.sessionLocked)
        case .sessionResigned:
            self.pause(.sessionInactive)
        case .sessionActivated:
            self.resume(.sessionInactive)
        case .systemWoke:
            // Timers did not run during sleep; agents may have changed. Readings start a new run.
            self.recorder.markGap()
            if !self.isPaused { self.poll() }
        }
    }

    private func pause(_ reason: PauseReason) {
        let wasPaused = self.isPaused
        self.pauseReasons.insert(reason)
        guard !wasPaused else { return }
        self.cancelScheduledPoll?()
        self.cancelScheduledPoll = nil
        self.fence()
        // Nothing is seen while paused, so the next reading must not assume agents stayed as they were.
        self.recorder.markGap()
    }

    private func resume(_ reason: PauseReason) {
        guard self.pauseReasons.remove(reason) != nil, !self.isPaused else { return }
        self.fence()
        self.poll()
    }

    /// Drops any reading in flight and any queued poll: they belong to the other side of a pause boundary.
    private func fence() {
        self.generation += 1
        self.isPolling = false
        self.queuedPollIsForced = nil
    }

    private func observeSystemEvents() {
        let workspace = NSWorkspace.shared.notificationCenter
        func observe(_ center: NotificationCenter, _ name: Notification.Name, _ event: SystemEvent, orcaOnly: Bool) {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                if orcaOnly {
                    let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
                    guard app?.bundleIdentifier == OrcaLiveTransport.bundleIdentifier else { return }
                }
                MainActor.assumeIsolated { self?.handle(event) }
            }
            self.observers.append((center, token))
        }
        observe(workspace, NSWorkspace.didLaunchApplicationNotification, .orcaLaunched, orcaOnly: true)
        observe(workspace, NSWorkspace.didTerminateApplicationNotification, .orcaTerminated, orcaOnly: true)
        observe(workspace, NSWorkspace.screensDidSleepNotification, .displaySlept, orcaOnly: false)
        observe(workspace, NSWorkspace.screensDidWakeNotification, .displayWoke, orcaOnly: false)
        observe(workspace, NSWorkspace.sessionDidResignActiveNotification, .sessionResigned, orcaOnly: false)
        observe(workspace, NSWorkspace.sessionDidBecomeActiveNotification, .sessionActivated, orcaOnly: false)
        observe(workspace, NSWorkspace.didWakeNotification, .systemWoke, orcaOnly: false)
        let distributed = DistributedNotificationCenter.default()
        observe(distributed, Notification.Name("com.apple.screenIsLocked"), .sessionLocked, orcaOnly: false)
        observe(distributed, Notification.Name("com.apple.screenIsUnlocked"), .sessionUnlocked, orcaOnly: false)
    }

    // MARK: Polling

    private func poll(force: Bool = false) {
        guard self.isStarted, force || !self.isPaused else { return }
        guard !self.isPolling else {
            self.queuedPollIsForced = (self.queuedPollIsForced ?? false) || force
            return
        }
        self.cancelScheduledPoll?()
        self.cancelScheduledPoll = nil
        self.isPolling = true
        let generation = self.generation
        let transport = self.transport
        self.environment.background({ transport.fetchFromSocket() }, { [weak self] result in
            self?.finishSocketRead(result, generation: generation)
        })
    }

    private func finishSocketRead(_ result: OrcaFetchResult, generation: Int) {
        guard generation == self.generation, self.isStarted else { return }
        let now = self.environment.now()
        var result = result
        if result == .notRunning, self.transport.isRunning(), !self.isInLaunchGrace(now) {
            // The app is up but its runtime is not where Token Bar looks: count it as a failure, so the CLI
            // fallback gets a chance.
            result = .failed(.runtimeMissing)
        }
        switch result {
        case .agents:
            self.consecutiveSocketFailures = 0
        case .notRunning:
            self.consecutiveSocketFailures = 0
        case .failed, .formatChanged:
            self.consecutiveSocketFailures += 1
            if self.consecutiveSocketFailures >= Self.failuresBeforeFallback, self.fallbackAllowed(now) {
                self.lastFallbackAttempt = now
                let transport = self.transport
                self.environment.background({ transport.fetchFromCLI() }, { [weak self] fallback in
                    guard let self, generation == self.generation, self.isStarted else { return }
                    if fallback == .formatChanged { self.formatChangeConfirmed = true }
                    // A fallback that also failed leaves the socket's reading to speak for this poll.
                    if case .failed = fallback {
                        self.finishPoll(result, viaFallback: false)
                    } else {
                        self.finishPoll(fallback, viaFallback: true)
                    }
                })
                return
            }
        }
        self.finishPoll(result, viaFallback: false)
    }

    private func fallbackAllowed(_ now: Date) -> Bool {
        guard let last = self.lastFallbackAttempt else { return true }
        let elapsed = now.timeIntervalSince(last)
        // A clock turned back must not block the fallback until it catches up.
        return elapsed < 0 || elapsed >= Cadence.fallback
    }

    private func finishPoll(_ result: OrcaFetchResult, viaFallback: Bool) {
        self.isPolling = false
        self.ingest(result, viaFallback: viaFallback)
        if let force = self.queuedPollIsForced {
            self.queuedPollIsForced = nil
            // A queued scheduled poll still respects a pause; only a refresh someone asked for runs through it.
            if force || !self.isPaused {
                self.poll(force: force)
                return
            }
        }
        self.scheduleNextPoll()
    }

    /// Turns one reading into a snapshot, records the peak, and delivers both.
    func ingest(_ result: OrcaFetchResult, viaFallback: Bool) {
        let now = self.environment.now()
        let snapshot: OrcaAgentsSnapshot
        let source: Reading.Source = viaFallback ? .cli : .socket
        switch result {
        case let .agents(agents, gap):
            self.lastGood = (agents, now, viaFallback, gap)
            self.missedPolls = 0
            self.formatChangeConfirmed = false
            snapshot = OrcaAgentsSnapshot(status: .ready, agents: agents, takenAt: now)
            // An incomplete list still proves at least this many agents were active together.
            self.peak = self.recorder.record(agents, at: now)
            self.reading = Reading(source: source, lastSuccessAt: now, gap: gap, isHeldOver: false)
        case .notRunning:
            self.lastGood = nil
            self.missedPolls = 0
            self.lastFallbackAttempt = nil
            // A new runtime will be read afresh.
            self.formatChangeConfirmed = false
            let installed = self.transport.isInstalled()
            snapshot = .unavailable(installed ? .notRunning : .notInstalled, at: now)
            // Nothing runs without Orca: a known zero, so the day can still roll over.
            self.peak = self.recorder.record([], at: now)
            self.reading = Reading(source: nil, lastSuccessAt: nil, isHeldOver: false)
        case .failed, .formatChanged:
            let lastSuccessAt = self.lastGood?.at
            let failure: OrcaFeedFailure? = if case let .failed(failure) = result { failure } else { nil }
            if self.formatChangeConfirmed {
                // Confirmed by the CLI: neither a transport failure nor an older fallback list hides it.
                self.missedPolls += 1
                self.recorder.markGap()
                snapshot = OrcaAgentsSnapshot(status: .formatChanged, agents: [], takenAt: lastSuccessAt ?? now)
                self.reading = Reading(
                    source: nil, lastSuccessAt: lastSuccessAt, isHeldOver: false, failure: failure)
            } else if let lastGood, lastGood.viaFallback, now.timeIntervalSince(lastGood.at) >= 0,
                      now.timeIntervalSince(lastGood.at) < Cadence.fallback + Cadence.idle
            {
                // Running on the fallback: its list stands, dated when it was read, until the CLI may run again.
                snapshot = OrcaAgentsSnapshot(status: .ready, agents: lastGood.agents, takenAt: lastGood.at)
                self.reading = Reading(
                    source: .cli, lastSuccessAt: lastGood.at, gap: lastGood.gap, isHeldOver: true, failure: failure)
            } else {
                self.missedPolls += 1
                self.recorder.markGap()
                let kept = self.missedPolls <= Self.pollsKeptWhenUnreachable ? self.lastGood : nil
                // Dated when Orca last answered: an emptied list is an unknown count, not a reading of zero now.
                snapshot = OrcaAgentsSnapshot(
                    status: .unreachable, agents: kept?.agents ?? [], takenAt: lastSuccessAt ?? now)
                self.reading = Reading(
                    source: kept.map { $0.viaFallback ? .cli : .socket }, lastSuccessAt: lastSuccessAt,
                    gap: kept?.gap, isHeldOver: kept != nil, failure: failure)
            }
            self.peak = self.recorder.peak(now: now)
        }
        self.snapshot = snapshot
        self.traceIfChanged()
        self.onUpdate?(snapshot, self.peak)
    }

    /// Reports the feed's state when it differs from the last one reported.
    private func traceIfChanged() {
        guard let trace = self.trace else { return }
        let state = FeedState(
            status: self.snapshot.status,
            gap: self.reading.gap,
            isHeldOver: self.reading.isHeldOver,
            source: self.reading.source,
            failure: self.reading.failure)
        guard state != self.lastTraced else { return }
        self.lastTraced = state
        trace(state)
    }

    private func scheduleNextPoll() {
        guard self.isStarted, !self.isPaused else { return }
        let delay = self.nextDelay(now: self.environment.now())
        self.cancelScheduledPoll = self.environment.schedule(delay) { [weak self] in
            self?.cancelScheduledPoll = nil
            self?.poll()
        }
    }

    func nextDelay(now: Date) -> TimeInterval {
        switch self.snapshot.status {
        case .notInstalled, .notRunning:
            return self.isInLaunchGrace(now) ? Cadence.active : Cadence.notRunning
        case .ready, .unreachable, .formatChanged:
            let agents = self.snapshot.agents.isEmpty ? self.lastGood?.agents ?? [] : self.snapshot.agents
            return agents.contains { $0.state.isActive } ? Cadence.active : Cadence.idle
        }
    }

    private func isInLaunchGrace(_ now: Date) -> Bool {
        guard let until = self.launchGraceUntil else { return false }
        if now < until, until.timeIntervalSince(now) <= Cadence.launchGrace { return true }
        self.launchGraceUntil = nil
        return false
    }
}

// MARK: - Live transport

/// Reads the real Orca: the runtime socket first, Orca's own CLI as the fallback.
public final class OrcaLiveTransport: OrcaFeedTransport, @unchecked Sendable {
    public static let bundleIdentifier = "com.stablyai.orca"
    /// The CLI's answer is about twice the socket's; anything near this is not Orca's.
    static let maximumCLIOutput = 4 * 1024 * 1024
    static let cliTimeout: TimeInterval = 10

    private let client: OrcaRuntimeClient
    private let lock = NSLock()
    /// The runtime whose `status.get` passed the gate; checked again whenever Orca restarts.
    private var verifiedRuntimeID: String?

    public init(client: OrcaRuntimeClient = OrcaRuntimeClient()) {
        self.client = client
    }

    public func isInstalled() -> Bool {
        self.applicationURL() != nil
    }

    public func isRunning() -> Bool {
        !NSRunningApplication.runningApplications(withBundleIdentifier: Self.bundleIdentifier).isEmpty
    }

    private func applicationURL() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: Self.bundleIdentifier)
    }

    public func fetchFromSocket() -> OrcaFetchResult {
        do throws(OrcaRuntimeError) {
            let endpoint = try self.client.endpoint()
            if self.lock.withLock({ self.verifiedRuntimeID }) != endpoint.runtimeID {
                // Once per runtime: the version and capabilities gate, and a check that the status is this runtime's.
                let status = try self.client.status()
                guard status.isSupported, status.runtimeID.map({ $0 == endpoint.runtimeID }) ?? true else {
                    return .formatChanged
                }
                self.lock.withLock { self.verifiedRuntimeID = endpoint.runtimeID }
            }
            switch OrcaPsParser.agents(from: try self.client.worktreePS()) {
            case let .agents(agents, gap): return .agents(agents, gap: gap)
            case .formatChanged: return .formatChanged
            }
        } catch {
            if error == .notRunning { return .notRunning }
            if error.isFormatChange || error == .runtimeChanged {
                self.lock.withLock { self.verifiedRuntimeID = nil }
            }
            return error.isFormatChange ? .formatChanged : .failed(.socket(error))
        }
    }

    public func fetchFromCLI() -> OrcaFetchResult {
        guard let appURL = self.applicationURL(), let cli = Self.cliURL(inApp: appURL) else { return .failed(.cli) }
        guard let output = Self.run(cli, arguments: ["worktree", "ps", "--json"]) else { return .failed(.cli) }
        switch OrcaPsParser.parse(output) {
        case let .agents(agents, gap)?: return .agents(agents, gap: gap)
        case .formatChanged?: return .formatChanged
        case nil: return .failed(.cli)
        }
    }

    // MARK: CLI

    /// The `orca` launcher inside Orca.app, resolved and checked to stay inside the bundle: a regular, executable
    /// file this user or root owns that nobody else can write.
    static func cliURL(inApp appURL: URL) -> URL? {
        let app = appURL.resolvingSymlinksInPath().standardizedFileURL
        let cli = app.appendingPathComponent("Contents/Resources/bin/orca").resolvingSymlinksInPath()
            .standardizedFileURL
        guard cli.path.hasPrefix(app.path + "/") else { return nil }
        var status = stat()
        guard lstat(cli.path, &status) == 0, status.st_mode & S_IFMT == S_IFREG,
              status.st_uid == getuid() || status.st_uid == 0, status.st_mode & 0o022 == 0,
              access(cli.path, X_OK) == 0
        else { return nil }
        return cli
    }

    /// A fixed environment: no `ORCA_*` (a session's CLI handoff variables would redirect the launcher), no
    /// `NODE_OPTIONS` or `ELECTRON_*`, nothing inherited but who the user is and where temporary files go.
    static func cliEnvironment(from inherited: [String: String] = ProcessInfo.processInfo.environment)
        -> [String: String]
    {
        var environment = ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin"]
        for key in ["HOME", "USER", "LOGNAME", "TMPDIR", "LANG"] {
            if let value = inherited[key], !value.isEmpty { environment[key] = value }
        }
        return environment
    }

    /// Runs `executable` with fixed arguments and no shell, and returns its standard output if it exits 0 in time
    /// and within the size limit. Standard error is discarded unread.
    static func run(_ executable: URL, arguments: [String]) -> Data? {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.environment = self.cliEnvironment()
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let descriptor = output.fileHandleForReading.fileDescriptor
        let deadline = OrcaRuntimeClient.Deadline(seconds: self.cliTimeout)
        var data = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        var complete = false
        reading: while true {
            let remaining = deadline.remainingMilliseconds
            guard remaining > 0 else { break }
            var entry = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            let ready = poll(&entry, 1, remaining)
            if ready < 0, errno == EINTR { continue }
            guard ready > 0 else { break }
            let count = chunk.withUnsafeMutableBytes { Darwin.read(descriptor, $0.baseAddress!, $0.count) }
            switch count {
            case 0:
                complete = true
                break reading
            case ..<0:
                if errno == EINTR || errno == EAGAIN { continue }
                break reading
            default:
                data.append(contentsOf: chunk[0..<count])
                if data.count > self.maximumCLIOutput { break reading }
            }
        }
        if !complete, process.isRunning {
            // Our own child, late or too talkative.
            process.terminate()
        }
        self.waitForExit(of: process)
        try? output.fileHandleForReading.close()
        guard complete, !process.isRunning, process.terminationReason == .exit, process.terminationStatus == 0
        else { return nil }
        return data
    }

    /// Waits up to two seconds for our child to exit, then kills it, so a stuck CLI never holds the feed's queue.
    private static func waitForExit(of process: Process) {
        let deadline = OrcaRuntimeClient.Deadline(seconds: 2)
        while process.isRunning, deadline.remainingMilliseconds > 0 {
            usleep(10000)
        }
        if process.isRunning {
            kill(process.processIdentifier, SIGKILL)
            process.waitUntilExit()
        }
    }
}
