import ApplicationServices
import Foundation
import os

/// The log for Dock geometry decisions. Every message marks a transition (a read starting or
/// stopping to work, a helper starting, a frame rejected), never a routine read.
///
/// `log show --last 1d --predicate 'subsystem == "dev.tokenbar.TokenBar" AND category == "dock-geometry"'`
enum DockGeometryLog {
    static let logger = Logger(subsystem: "dev.tokenbar.TokenBar", category: "dock-geometry")

    static func describe(_ frame: CGRect?) -> String {
        guard let frame else { return "none" }
        return "(\(Int(frame.minX.rounded())), \(Int(frame.minY.rounded())), "
            + "\(Int(frame.width.rounded()))×\(Int(frame.height.rounded())))"
    }
}

// MARK: - Escalation

/// Decides where the Dock is read from: this process, or a helper process.
///
/// The Dock checks each Accessibility client with tccd once, on its first request, and keeps the
/// answer for as long as that client runs. At login tccd can fail that check (on 2026-12-01 it ran out
/// of file descriptors for four seconds and refused everything it was asked), and the Dock then refuses
/// every later request from this process although it is trusted. Only a process the Dock has not
/// checked yet gets a fresh answer, so reads move to a helper: a child of this app, which tccd
/// attributes to this app and so trusts the same way.
///
/// The same applies to this process's own trust check, which HIServices caches until the Accessibility
/// list changes: a failed check at login would otherwise read as "not trusted" for good. A helper asks
/// afresh, now and then, without touching the Dock while untrusted.
///
/// Pure state, so tests drive it with any sequence of outcomes and times.
struct DockReadEscalation: Equatable {
    enum Mode: Equatable {
        /// This process reads the Dock itself.
        case inProcess
        /// A helper reads the Dock; this process retries now and then.
        case helper
    }

    /// Failures other than a refusal or missing trust that last this long move reads to the helper.
    static let persistentFailure: TimeInterval = 6
    /// While the helper reads, this process tries again this often and takes over when it can.
    static let inProcessRetryInterval: TimeInterval = 60
    /// Waits before starting another helper after one failed: doubling, up to the cap.
    static let firstHelperBackoff: TimeInterval = 2
    static let helperBackoffCap: TimeInterval = 60
    /// Asking a helper whether this app is trusted, while this process says it is not: first wait, cap.
    static let firstTrustRecheck: TimeInterval = 10
    static let trustRecheckCap: TimeInterval = 600

    private(set) var mode: Mode = .inProcess
    private(set) var dockPID: pid_t?
    /// Whether a helper can be started at all (the app names its executable). Without one, reads stay here.
    var helperAvailable = true
    /// When this process's reads started failing in a row, for failures that may clear by themselves.
    private var failingSince: TimeInterval?
    private var lastInProcessAttempt: TimeInterval?
    /// The helper may not be asked before this time.
    private(set) var helperNotBefore: TimeInterval = 0
    private var helperBackoff: TimeInterval = 0
    /// Why the helper is in use, for the log.
    private(set) var reason: DockBarReadFailure?

    /// A different Dock process starts with no memory of earlier checks: read it here again.
    mutating func noteDock(pid: pid_t) -> Bool {
        guard pid != self.dockPID else { return false }
        let changed = self.dockPID != nil
        let helperAvailable = self.helperAvailable
        self = DockReadEscalation()
        self.dockPID = pid
        self.helperAvailable = helperAvailable
        return changed
    }

    /// Whether to try this process's own read now.
    func wantsInProcessRead(now: TimeInterval) -> Bool {
        switch self.mode {
        case .inProcess: true
        case .helper: now - (self.lastInProcessAttempt ?? -.infinity) >= Self.inProcessRetryInterval
        }
    }

    /// Whether the helper may be asked now.
    func wantsHelperRead(now: TimeInterval) -> Bool {
        self.mode == .helper && now >= self.helperNotBefore
    }

    /// Records this process's read. Returns true when reads move to or from the helper.
    @discardableResult
    mutating func recordInProcess(_ read: DockBarRead, now: TimeInterval) -> Bool {
        self.lastInProcessAttempt = now
        guard let failure = read.failure else {
            self.failingSince = nil
            guard self.mode == .helper else { return false }
            self.mode = .inProcess
            self.reason = nil
            return true
        }
        if self.failingSince == nil { self.failingSince = now }
        guard self.mode == .inProcess, self.helperAvailable else { return false }
        let escalate = switch failure {
        case .refused, .notTrusted: true
        case .noDock: false
        case .accessibilityError, .noDockList, .emptyFrame:
            now - (self.failingSince ?? now) >= Self.persistentFailure
        }
        guard escalate else { return false }
        self.mode = .helper
        self.reason = failure
        self.helperBackoff = 0
        // A missing trust is asked about later; it rarely clears by itself in seconds.
        self.helperNotBefore = failure == .notTrusted ? now + Self.firstTrustRecheck : now
        return true
    }

    /// Records the helper's read. Returns true when the helper must be replaced (it is refused,
    /// untrusted, or not answering), in which case the next one waits a while.
    mutating func recordHelper(_ read: DockBarRead?, now: TimeInterval) -> Bool {
        if read?.frame != nil {
            self.helperBackoff = 0
            return false
        }
        if read?.failure == .noDock { return false }
        let untrusted = read?.failure == .notTrusted
        let first = untrusted ? Self.firstTrustRecheck : Self.firstHelperBackoff
        let cap = untrusted ? Self.trustRecheckCap : Self.helperBackoffCap
        self.helperBackoff = self.helperBackoff == 0 ? first : min(cap, self.helperBackoff * 2)
        self.helperNotBefore = now + self.helperBackoff
        return true
    }
}

// MARK: - Helper protocol

/// The helper's line protocol: the app writes `read <dock pid>`, the helper answers with one line.
enum DockBarHelperProtocol {
    static let argument = "--tokenbar-dock-reader"

    static func request(dockPID: pid_t) -> String {
        "read \(dockPID)\n"
    }

    static func dockPID(fromRequest line: String) -> pid_t? {
        let parts = line.split(separator: " ")
        guard parts.count == 2, parts[0] == "read", let pid = pid_t(parts[1]), pid > 0 else { return nil }
        return pid
    }

    static func encode(_ read: DockBarRead) -> String {
        switch read {
        case let .frame(frame):
            "frame \(Double(frame.minX)) \(Double(frame.minY)) \(Double(frame.width)) \(Double(frame.height))"
        case .failed(.notTrusted): "fail notTrusted"
        case .failed(.noDock): "fail noDock"
        case .failed(.refused): "fail refused"
        case let .failed(.accessibilityError(code)): "fail ax \(code)"
        case .failed(.noDockList): "fail noList"
        case .failed(.emptyFrame): "fail empty"
        }
    }

    static func decode(_ line: String) -> DockBarRead? {
        let parts = line.split(separator: " ").map(String.init)
        switch parts.first {
        case "frame":
            let values = parts.dropFirst().compactMap(Double.init)
            guard parts.count == 5, values.count == 4, values.allSatisfy(\.isFinite) else { return nil }
            return .frame(CGRect(x: values[0], y: values[1], width: values[2], height: values[3]))
        case "fail":
            switch parts.dropFirst().first {
            case "notTrusted": return .failed(.notTrusted)
            case "noDock": return .failed(.noDock)
            case "refused": return .failed(.refused)
            case "noList": return .failed(.noDockList)
            case "empty": return .failed(.emptyFrame)
            case "ax":
                guard parts.count == 3, let code = Int32(parts[2]) else { return nil }
                return .failed(.accessibilityError(code))
            default: return nil
            }
        default:
            return nil
        }
    }
}

// MARK: - Helper process

/// The helper that reads the Dock when the Dock refuses this process: this app's own executable,
/// started with ``DockBarHelperProtocol/argument``.
public enum DockBarHelper {
    private static let executable = OSAllocatedUnfairLock<URL?>(initialState: nil)

    /// The executable to start as the helper. It must call ``runIfRequested(arguments:)`` first thing
    /// in `main`. Nil (the default) means no helper: reads stay in this process.
    public static var executableURL: URL? {
        get { self.executable.withLock { $0 } }
        set { self.executable.withLock { $0 = newValue } }
    }

    /// Serves the app's read requests when started as the helper, and exits when the app goes away.
    /// Returns false at once otherwise. Call it before any other setup.
    public static func runIfRequested(arguments: [String] = CommandLine.arguments) -> Bool {
        guard arguments.dropFirst().contains(DockBarHelperProtocol.argument) else { return false }
        // Make every Accessibility call give up quickly; the app waits for this process only briefly.
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
        while let line = readLine() {
            guard let pid = DockBarHelperProtocol.dockPID(fromRequest: line) else { continue }
            // Asked afresh in this process, so a failed check in the app does not stick here. Untrusted,
            // the helper never touches the Dock: that would register an attempt with the system.
            let read = AXIsProcessTrusted() ? DockAccessibility.readDockBar(dockPID: pid) : .failed(.notTrusted)
            print(DockBarHelperProtocol.encode(read))
            fflush(stdout)
        }
        return true
    }
}

/// The app's side of one running helper. Used only from the Dock reader's queue.
final class DockBarHelperProcess: @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private let firstAnswerTimeout: TimeInterval
    private let answerTimeout: TimeInterval
    private var hasAnswered = false

    /// How long the app waits for one answer before giving up on the helper.
    static let answerTimeout: TimeInterval = 1.5
    /// The first answer also waits for the helper to start, which takes longer on a busy Mac at login
    /// (a fresh binary can take over a second to launch).
    static let firstAnswerTimeout: TimeInterval = 10

    init(
        executable: URL,
        firstAnswerTimeout: TimeInterval = DockBarHelperProcess.firstAnswerTimeout,
        answerTimeout: TimeInterval = DockBarHelperProcess.answerTimeout) throws
    {
        self.firstAnswerTimeout = firstAnswerTimeout
        self.answerTimeout = answerTimeout
        self.process.executableURL = executable
        self.process.arguments = [DockBarHelperProtocol.argument]
        self.process.standardInput = self.input
        self.process.standardOutput = self.output
        self.process.standardError = FileHandle.nullDevice
        // A helper that died must not take the app with it: a write to its pipe fails instead.
        _ = fcntl(self.input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        try self.process.run()
    }

    var processIdentifier: pid_t {
        self.process.processIdentifier
    }

    /// Asks the helper to read the Dock running as `dockPID`. Nil when it does not answer in time.
    func read(dockPID: pid_t) -> DockBarRead? {
        guard self.process.isRunning else { return nil }
        let request = Data(DockBarHelperProtocol.request(dockPID: dockPID).utf8)
        let written = request.withUnsafeBytes { bytes in
            Darwin.write(self.input.fileHandleForWriting.fileDescriptor, bytes.baseAddress, bytes.count)
        }
        let timeout = self.hasAnswered ? self.answerTimeout : self.firstAnswerTimeout
        guard written == request.count, let line = self.readLine(timeout: timeout) else { return nil }
        self.hasAnswered = true
        return DockBarHelperProtocol.decode(line)
    }

    private func readLine(timeout: TimeInterval) -> String? {
        let descriptor = self.output.fileHandleForReading.fileDescriptor
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            if let newline = self.buffer.firstIndex(of: UInt8(ascii: "\n")) {
                let line = String(decoding: self.buffer[..<newline], as: UTF8.self)
                self.buffer.removeSubrange(...newline)
                return line
            }
            let remaining = deadline.timeIntervalSinceNow
            guard remaining > 0 else { return nil }
            var poller = pollfd(fd: descriptor, events: Int16(POLLIN), revents: 0)
            guard poll(&poller, 1, Int32((remaining * 1000).rounded(.up))) > 0 else { return nil }
            var chunk = [UInt8](repeating: 0, count: 512)
            let count = Darwin.read(descriptor, &chunk, chunk.count)
            guard count > 0 else { return nil }
            self.buffer.append(contentsOf: chunk[..<count])
        }
    }

    func terminate() {
        try? self.input.fileHandleForWriting.close()
        if self.process.isRunning {
            self.process.terminate()
        }
    }

    deinit {
        self.terminate()
    }
}

// MARK: - Reader

/// Reads the Dock bar for ``DockGeometryMonitor`` on its background queue: in this process while
/// the Dock answers it, through a helper process while it does not (see ``DockReadEscalation``).
final class DockBarReader: @unchecked Sendable {
    /// What a read can call on, injectable for tests.
    struct System {
        var isTrusted: @Sendable () -> Bool
        var dockPID: @Sendable () -> pid_t?
        var readInProcess: @Sendable (pid_t) -> DockBarRead
        /// Starts a helper; nil when none can be started. Returns a read function and a stop function.
        var startHelper: @Sendable () -> DockBarHelperHandle?
        /// Whether ``startHelper`` can work at all.
        var helperAvailable: @Sendable () -> Bool
        var now: @Sendable () -> TimeInterval

        /// Set in the app's defaults (or as `-tokenBarDockReadThroughHelper YES` on the command line) to
        /// treat this process as refused by the Dock, so the helper path can be checked on a running app.
        static let forceHelperKey = "tokenBarDockReadThroughHelper"

        static let live = System(
            isTrusted: { DockAccessibility.isTrusted },
            dockPID: { DockAccessibility.dockProcessIdentifier() },
            readInProcess: { pid in
                if UserDefaults.standard.bool(forKey: System.forceHelperKey) { return .failed(.refused) }
                return DockAccessibility.readDockBar(dockPID: pid)
            },
            startHelper: {
                guard let executable = DockBarHelper.executableURL else { return nil }
                do {
                    let process = try DockBarHelperProcess(executable: executable)
                    return DockBarHelperHandle(
                        pid: process.processIdentifier,
                        read: { process.read(dockPID: $0) },
                        stop: { process.terminate() })
                } catch {
                    DockGeometryLog.logger.error("""
                    Could not start the Dock reader helper: \(error.localizedDescription, privacy: .public)
                    """)
                    return nil
                }
            },
            helperAvailable: { DockBarHelper.executableURL != nil },
            now: { ProcessInfo.processInfo.systemUptime })
    }

    private let system: System
    /// Guards everything below. Reads run on the monitor's serial queue; `stop()` may come from anywhere.
    private let lock = NSLock()
    private var escalation = DockReadEscalation()
    private var helper: DockBarHelperHandle?
    private var lastOutcome: DockBarRead?
    private var lastSource: DockBarReadSource?
    /// The last helper failure logged, so a helper that keeps failing the same way is logged once.
    private var lastHelperFailure: String?

    init(system: System = .live) {
        self.system = system
    }

    /// Reads the Dock bar once.
    typealias Outcome = (read: DockBarRead, source: DockBarReadSource)

    func read() -> Outcome {
        self.lock.withLock { self.readLocked() }
    }

    /// Stops the helper, if one runs, and forgets the escalation: watching stopped.
    func stop() {
        self.lock.withLock {
            self.stopHelper(reason: "the panels stopped watching the Dock")
            self.escalation = DockReadEscalation()
            self.lastOutcome = nil
            self.lastSource = nil
            self.lastHelperFailure = nil
        }
    }

    var usesHelper: Bool {
        self.lock.withLock { self.escalation.mode == .helper }
    }

    private func readLocked() -> Outcome {
        guard let pid = self.system.dockPID() else {
            return self.finish(.failed(.noDock), source: .inProcess)
        }
        if self.escalation.noteDock(pid: pid) {
            DockGeometryLog.logger.notice("The Dock restarted (pid \(pid, privacy: .public)); reading it here again")
            self.stopHelper(reason: "the Dock restarted")
        }
        let now = self.system.now()
        self.escalation.helperAvailable = self.system.helperAvailable()
        var inProcess: DockBarRead?
        if self.escalation.wantsInProcessRead(now: now) {
            let read = self.system.isTrusted() ? self.system.readInProcess(pid) : .failed(.notTrusted)
            inProcess = read
            if self.escalation.recordInProcess(read, now: now) {
                if self.escalation.mode == .helper, let reason = self.escalation.reason {
                    DockGeometryLog.logger.error("""
                    Reading the Dock here failed (\(reason.description, privacy: .public)); reading it through \
                    a helper process from now on
                    """)
                } else {
                    DockGeometryLog.logger.notice("The Dock answers this process again; the helper stops")
                    self.stopHelper(reason: "no longer needed")
                }
            }
            if self.escalation.mode == .inProcess {
                return self.finish(read, source: .inProcess)
            }
        }
        guard self.escalation.wantsHelperRead(now: now) else {
            // Waiting to start another helper: no frame, so the tracker's grace period and fallback apply.
            return self.finish(inProcess ?? .failed(self.escalation.reason ?? .refused), source: .helper)
        }
        if self.helper == nil {
            self.helper = self.system.startHelper()
            if let helper = self.helper, self.lastHelperFailure == nil {
                DockGeometryLog.logger.notice("Started Dock reader helper (pid \(helper.pid, privacy: .public))")
            }
        }
        let read = self.helper?.read(pid)
        if self.escalation.recordHelper(read, now: now) {
            let why = read?.failure?.description ?? (self.helper == nil ? "could not start" : "no answer")
            if why != self.lastHelperFailure {
                DockGeometryLog.logger.error("""
                Dock reader helper failed (\(why, privacy: .public)); trying new ones after a doubling wait, \
                first \(Int(self.escalation.helperNotBefore - now), privacy: .public) s
                """)
            }
            self.lastHelperFailure = why
            self.stopHelper(reason: nil)
        } else if read?.frame != nil, self.lastHelperFailure != nil {
            DockGeometryLog.logger.notice("Dock reader helper answers (pid \(self.helper?.pid ?? 0, privacy: .public))")
            self.lastHelperFailure = nil
        }
        return self.finish(read ?? inProcess ?? .failed(.refused), source: .helper)
    }

    private func stopHelper(reason: String?) {
        guard let helper = self.helper else { return }
        helper.stop()
        self.helper = nil
        if let reason {
            DockGeometryLog.logger.notice("""
            Stopped Dock reader helper (pid \(helper.pid, privacy: .public)): \(reason, privacy: .public)
            """)
        }
    }

    /// Logs a change in what reads return, then returns the read.
    private func finish(_ read: DockBarRead, source: DockBarReadSource) -> Outcome {
        let kindChanged = self.lastOutcome.map { Self.kind(of: $0) != Self.kind(of: read) } ?? true
        if kindChanged || source != self.lastSource {
            let what = read.failure.map { "fails: \($0.description)" } ?? "works"
            DockGeometryLog.logger.notice("""
            Reading the Dock (\(source.rawValue, privacy: .public)) \(what, privacy: .public)
            """)
        }
        self.lastOutcome = read
        self.lastSource = source
        return (read, source)
    }

    /// Frames compare by kind only, so a Dock that grows is not a transition.
    private static func kind(of read: DockBarRead) -> DockBarReadFailure? {
        read.failure
    }
}

/// Where a read came from.
enum DockBarReadSource: String, Equatable, Sendable {
    case inProcess = "in this process"
    case helper = "through the helper"
}

/// A running helper as the reader sees it.
struct DockBarHelperHandle: Sendable {
    var pid: pid_t
    var read: @Sendable (pid_t) -> DockBarRead?
    var stop: @Sendable () -> Void
}
