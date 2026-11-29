import AppKit
import Foundation

// MARK: - Orca agent feed

/// What one reading of Orca produced.
public enum OrcaFetchResult: Sendable, Equatable {
    case agents([OrcaAgent])
    /// Orca is installed but not running (no runtime, or its process is gone).
    case notRunning
    /// Orca answered with a shape Token Bar does not understand.
    case formatChanged
    /// Orca did not answer: refused, timed out, closed, or answered for another request.
    case failed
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
/// answer, the last agents are kept, as `.unreachable`, for up to two polls; then the list empties. A changed format
/// (confirmed by the CLI when the socket reports it) shows `.formatChanged`.
///
/// Polling pauses while the display sleeps or the session is locked or switched away; the next reading after that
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

        public init(
            now: @escaping @MainActor () -> Date,
            schedule: @escaping @MainActor (TimeInterval, @escaping @MainActor () -> Void) -> @MainActor () -> Void,
            background: @escaping @MainActor (
                @escaping @Sendable () -> OrcaFetchResult,
                @escaping @MainActor (OrcaFetchResult) -> Void) -> Void,
            observesSystemEvents: Bool)
        {
            self.now = now
            self.schedule = schedule
            self.background = background
            self.observesSystemEvents = observesSystemEvents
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
                observesSystemEvents: true)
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

    private let transport: any OrcaFeedTransport
    private let recorder: AgentActivityRecorder
    private let environment: Environment

    private var onUpdate: (@MainActor (OrcaAgentsSnapshot, OrcaAgentsPeak) -> Void)?
    private var isStarted = false
    /// Bumped by `stop()`, so a reading still in flight is dropped.
    private var generation = 0
    private var isPolling = false
    private var pollsAgainWhenDone = false
    private var cancelScheduledPoll: (@MainActor () -> Void)?
    private var pauseReasons: Set<PauseReason> = []
    private var observers: [(center: NotificationCenter, token: any NSObjectProtocol)] = []

    private var consecutiveSocketFailures = 0
    private var lastFallbackAttempt: Date?
    private var fallbackReportedFormatChange = false
    /// The last agents Orca reported, and when.
    private var lastGood: (agents: [OrcaAgent], at: Date, viaFallback: Bool)?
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
        environment: Environment = .live)
    {
        self.transport = transport
        self.recorder = recorder
        self.environment = environment
        self.snapshot = .unavailable(.notRunning, at: environment.now())
    }

    // MARK: OrcaAgentFeeding

    public func start(onUpdate: @escaping @MainActor (OrcaAgentsSnapshot, OrcaAgentsPeak) -> Void) {
        self.onUpdate = onUpdate
        guard !self.isStarted else { return }
        self.isStarted = true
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
        self.pollsAgainWhenDone = false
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
        // Nothing is seen while paused, so the next reading must not assume agents stayed as they were.
        self.recorder.markGap()
    }

    private func resume(_ reason: PauseReason) {
        guard self.pauseReasons.remove(reason) != nil, !self.isPaused else { return }
        self.poll()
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
            self.pollsAgainWhenDone = true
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
            result = .failed
        }
        switch result {
        case .agents:
            self.consecutiveSocketFailures = 0
            self.fallbackReportedFormatChange = false
        case .notRunning:
            self.consecutiveSocketFailures = 0
        case .failed, .formatChanged:
            self.consecutiveSocketFailures += 1
            if self.consecutiveSocketFailures >= Self.failuresBeforeFallback, self.fallbackAllowed(now) {
                self.lastFallbackAttempt = now
                let transport = self.transport
                self.environment.background({ transport.fetchFromCLI() }, { [weak self] fallback in
                    guard let self, generation == self.generation, self.isStarted else { return }
                    self.fallbackReportedFormatChange = fallback == .formatChanged
                    // A fallback that also failed leaves the socket's reading to speak for this poll.
                    self.finishPoll(fallback == .failed ? result : fallback, viaFallback: fallback != .failed)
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
        if self.pollsAgainWhenDone {
            self.pollsAgainWhenDone = false
            self.poll(force: true)
        } else {
            self.scheduleNextPoll()
        }
    }

    /// Turns one reading into a snapshot, records the peak, and delivers both.
    func ingest(_ result: OrcaFetchResult, viaFallback: Bool) {
        let now = self.environment.now()
        let snapshot: OrcaAgentsSnapshot
        switch result {
        case let .agents(agents):
            self.lastGood = (agents, now, viaFallback)
            self.missedPolls = 0
            snapshot = OrcaAgentsSnapshot(status: .ready, agents: agents, takenAt: now)
            self.peak = self.recorder.record(agents, at: now)
        case .notRunning:
            self.lastGood = nil
            self.missedPolls = 0
            self.lastFallbackAttempt = nil
            self.fallbackReportedFormatChange = false
            let installed = self.transport.isInstalled()
            snapshot = .unavailable(installed ? .notRunning : .notInstalled, at: now)
            // Nothing runs without Orca: a known zero, so the day can still roll over.
            self.peak = self.recorder.record([], at: now)
        case .failed, .formatChanged:
            if let lastGood, lastGood.viaFallback, now.timeIntervalSince(lastGood.at) >= 0,
               now.timeIntervalSince(lastGood.at) < Cadence.fallback + Cadence.idle
            {
                // Running on the fallback: its reading stands until the next fallback run is allowed.
                snapshot = OrcaAgentsSnapshot(status: .ready, agents: lastGood.agents, takenAt: lastGood.at)
            } else {
                self.missedPolls += 1
                self.recorder.markGap()
                let formatChanged = result == .formatChanged && self.fallbackReportedFormatChange
                let kept = self.missedPolls <= Self.pollsKeptWhenUnreachable ? self.lastGood?.agents ?? [] : []
                snapshot = OrcaAgentsSnapshot(
                    status: formatChanged ? .formatChanged : .unreachable,
                    agents: formatChanged ? [] : kept,
                    takenAt: kept.isEmpty || formatChanged ? now : self.lastGood?.at ?? now)
            }
            self.peak = self.recorder.peak(now: now)
        }
        self.snapshot = snapshot
        self.onUpdate?(snapshot, self.peak)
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
            case let .agents(agents): return .agents(agents)
            case .formatChanged: return .formatChanged
            }
        } catch {
            if error == .notRunning { return .notRunning }
            if error.isFormatChange || error == .runtimeChanged {
                self.lock.withLock { self.verifiedRuntimeID = nil }
            }
            return error.isFormatChange ? .formatChanged : .failed
        }
    }

    public func fetchFromCLI() -> OrcaFetchResult {
        guard let appURL = self.applicationURL(), let cli = Self.cliURL(inApp: appURL) else { return .failed }
        guard let output = Self.run(cli, arguments: ["worktree", "ps", "--json"]) else { return .failed }
        switch OrcaPsParser.parse(output) {
        case let .agents(agents)?: return .agents(agents)
        case .formatChanged?: return .formatChanged
        case nil: return .failed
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
