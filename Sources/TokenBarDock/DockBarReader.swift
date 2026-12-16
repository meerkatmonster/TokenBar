import ApplicationServices
import Foundation
import os
import TokenBarPauseKit

/// The log for Dock geometry decisions. Every message marks a transition (a read starting or
/// stopping to work, a helper starting, a frame rejected), never a routine read.
///
/// `log show --last 1d --predicate 'subsystem == "io.github.meerkatmonster.BestDockEnergy" AND category == "dock-geometry"'`
enum DockGeometryLog {
    static let logger = Logger(subsystem: TokenBarProduct.logSubsystem, category: "dock-geometry")

    static func describe(_ frame: CGRect?) -> String {
        guard let frame else { return "none" }
        // Rejected frames also reach this log and may exceed the integer range.
        guard let x = Int(exactly: frame.minX.rounded()),
              let y = Int(exactly: frame.minY.rounded()),
              let width = Int(exactly: frame.width.rounded()),
              let height = Int(exactly: frame.height.rounded()) else { return "invalid frame" }
        return "(\(x), \(y), \(width)×\(height))"
    }
}

// MARK: - Escalation

/// Decides where the Dock is read from: this process, or a helper process.
///
/// The Dock checks each Accessibility client with tccd once, on its first request, and keeps the
/// answer for as long as that client runs. At login tccd can fail that check (on 2026-12-01 it ran out
/// of file descriptors for four seconds and refused everything it was asked), and the Dock then refuses
/// every later request from this process although it is trusted. A process the Dock has not checked yet
/// should get a fresh answer, so reads move to a helper: a child of this app, which tccd attributes to
/// this app and so trusts the same way. That the Dock keys its answer by client process rather than by
/// responsible app is an assumption no real refusal has confirmed yet, so helpers are bounded: they are
/// replaced after a doubling wait, the log asks for a relaunch after a few refusals in a row, and after
/// ``helperAttemptLimit`` no more are started until the Dock restarts or the panels start watching again.
///
/// Only a refusal starts a helper. Missing trust and a busy Dock (`kAXErrorCannotComplete`, no bar yet)
/// are not something a helper can fix: reads stay in this process on the normal poll, so a fresh grant
/// or a Dock that finishes starting is followed within one poll.
///
/// Pure state, so tests drive it with any sequence of outcomes and times.
struct DockReadEscalation: Equatable {
    enum Mode: Equatable {
        /// This process reads the Dock itself.
        case inProcess
        /// A helper reads the Dock; this process retries now and then.
        case helper
        /// Helpers kept being refused; only this process's occasional retry is left.
        case gaveUp
    }

    /// What to do with the helper after its read.
    enum HelperVerdict: Equatable {
        /// It answered, or failed in a way that passes (a busy Dock): keep it.
        case keep
        /// It was refused, untrusted or silent: stop it; a new one may start at ``helperNotBefore``.
        case replace
    }

    /// While a helper reads, this process tries again this often and takes over when it can.
    static let inProcessRetryInterval: TimeInterval = 60
    /// Waits before starting another helper after one was replaced: doubling, up to the cap.
    static let firstHelperBackoff: TimeInterval = 2
    static let helperBackoffCap: TimeInterval = 900
    /// After this many helpers in a row are replaced, the log says Token Bar needs a relaunch.
    static let relaunchAdviceAfter = 5
    /// After this many, no more helpers start (about 45 minutes of tries).
    static let helperAttemptLimit = 12

    private(set) var mode: Mode = .inProcess
    private(set) var dockPID: pid_t?
    /// Whether a helper can be started at all (the app names its executable). Without one, reads stay here.
    var helperAvailable = true
    private var lastInProcessAttempt: TimeInterval?
    /// The helper may not be asked before this time.
    private(set) var helperNotBefore: TimeInterval = 0
    private var helperBackoff: TimeInterval = 0
    /// Helpers replaced in a row since one last answered.
    private(set) var replacedHelpers = 0

    /// True once enough helpers in a row were refused that only a relaunch is likely to help.
    var needsRelaunch: Bool {
        self.replacedHelpers >= Self.relaunchAdviceAfter
    }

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
        case .helper, .gaveUp: now - (self.lastInProcessAttempt ?? -.infinity) >= Self.inProcessRetryInterval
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
        switch read.failure {
        case nil, .notTrusted?:
            // Answered here, or no longer trusted at all (a helper is trusted no more than this app):
            // reads belong here, on the normal poll.
            guard self.mode != .inProcess else { return false }
            self.mode = .inProcess
            self.helperBackoff = 0
            self.replacedHelpers = 0
            self.helperNotBefore = 0
            return true
        case .refused?:
            guard self.mode == .inProcess, self.helperAvailable else { return false }
            self.mode = .helper
            self.helperNotBefore = now
            return true
        case .noDock?, .accessibilityError?, .noDockList?, .emptyFrame?:
            // Nothing a helper could change: the Dock is starting, busy or gone.
            return false
        }
    }

    /// Records the helper's read. A refused, untrusted or silent helper is replaced after a doubling
    /// wait; anything else keeps it, so one passing error does not cost a working helper.
    mutating func recordHelper(_ read: DockBarRead?, now: TimeInterval) -> HelperVerdict {
        switch read {
        case .frame?:
            self.helperBackoff = 0
            self.replacedHelpers = 0
            return .keep
        case .failed(.noDock)?, .failed(.accessibilityError)?, .failed(.noDockList)?, .failed(.emptyFrame)?:
            return .keep
        case nil, .failed(.refused)?, .failed(.notTrusted)?:
            self.replacedHelpers += 1
            self.helperBackoff = self.helperBackoff == 0
                ? Self.firstHelperBackoff
                : min(Self.helperBackoffCap, self.helperBackoff * 2)
            self.helperNotBefore = now + self.helperBackoff
            if self.replacedHelpers >= Self.helperAttemptLimit {
                self.mode = .gaveUp
            }
            return .replace
        }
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
            guard parts.count == 5, values.count == 4, values.allSatisfy(\.isFinite),
                  values[2] > 0, values[3] > 0
            else { return nil }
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
        self.serve(
            readLine: { readLine() },
            write: { line in
                print(line)
                fflush(stdout)
            },
            isTrusted: { AXIsProcessTrusted() },
            dockPID: { DockAccessibility.dockProcessIdentifier() },
            readDock: { DockAccessibility.readDockBar(dockPID: $0) })
        return true
    }

    /// The helper's loop: one answer per request, until input ends (the app quit or closed the pipe).
    static func serve(
        readLine: () -> String?,
        write: (String) -> Void,
        isTrusted: () -> Bool,
        dockPID: () -> pid_t?,
        readDock: (pid_t) -> DockBarRead)
    {
        while let line = readLine() {
            guard let requested = DockBarHelperProtocol.dockPID(fromRequest: line) else { continue }
            let read: DockBarRead
            if !isTrusted() {
                // Untrusted, the helper never touches the Dock: that would register an attempt with the system.
                read = .failed(.notTrusted)
            } else if requested != dockPID() {
                // Only the Dock is ever read, whatever pid is asked for.
                read = .failed(.noDock)
            } else {
                read = readDock(requested)
            }
            write(DockBarHelperProtocol.encode(read))
        }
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
    /// Whether the "relaunch Token Bar" advice was logged for the current run of refused helpers.
    private var relaunchAdviceLogged = false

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
            self.relaunchAdviceLogged = false
        }
    }

    var usesHelper: Bool {
        self.lock.withLock { self.escalation.mode == .helper }
    }

    /// True once enough helpers in a row were refused that only relaunching Token Bar is likely to help.
    var needsRelaunch: Bool {
        self.lock.withLock { self.escalation.needsRelaunch }
    }

    private func readLocked() -> Outcome {
        guard let pid = self.system.dockPID() else {
            return self.finish(.failed(.noDock), source: .inProcess)
        }
        if self.escalation.noteDock(pid: pid) {
            DockGeometryLog.logger.notice("The Dock restarted (pid \(pid, privacy: .public)); reading it here again")
            self.stopHelper(reason: "the Dock restarted")
            self.relaunchAdviceLogged = false
        }
        let now = self.system.now()
        self.escalation.helperAvailable = self.system.helperAvailable()

        // Trust is checked on every read: the check is local, and a fresh grant must be followed at once.
        // Untrusted, nothing touches the Dock, and no helper runs: it would be no more trusted than this app.
        guard self.system.isTrusted() else {
            if self.escalation.recordInProcess(.failed(.notTrusted), now: now) {
                DockGeometryLog.logger.notice(
                    "Best Dock Energy is no longer trusted for Accessibility; the helper stops")
                self.stopHelper(reason: "not trusted")
            }
            return self.finish(.failed(.notTrusted), source: .inProcess)
        }

        var inProcess: DockBarRead?
        if self.escalation.wantsInProcessRead(now: now) {
            let read = self.system.readInProcess(pid)
            inProcess = read
            if self.escalation.recordInProcess(read, now: now) {
                if self.escalation.mode == .helper {
                    DockGeometryLog.logger.error("""
                    The Dock refuses Accessibility requests from Best Dock Energy although it is trusted (its check of \
                    Best Dock Energy failed); reading the Dock through a helper process from now on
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
            // Waiting to start another helper, or given up: no frame, so the tracker's grace period and
            // fallback apply.
            return self.finish(inProcess ?? .failed(.refused), source: .helper)
        }
        if self.helper == nil {
            self.helper = self.system.startHelper()
            if let helper = self.helper, self.lastHelperFailure == nil {
                DockGeometryLog.logger.notice("Started Dock reader helper (pid \(helper.pid, privacy: .public))")
            }
        }
        let read = self.helper?.read(pid)
        // Startup and the first answer can take longer than the backoff. Start the wait at failure.
        let completedAt = self.system.now()
        switch self.escalation.recordHelper(read, now: completedAt) {
        case .replace:
            let why = read?.failure?.description ?? (self.helper == nil ? "could not start" : "no answer")
            if why != self.lastHelperFailure {
                DockGeometryLog.logger.error("""
                Dock reader helper failed (\(why, privacy: .public)); trying new ones after a doubling wait, \
                first \(Int(self.escalation.helperNotBefore - completedAt), privacy: .public) s
                """)
            }
            self.lastHelperFailure = why
            self.stopHelper(reason: nil)
            if self.escalation.needsRelaunch, !self.relaunchAdviceLogged {
                self.relaunchAdviceLogged = true
                DockGeometryLog.logger.error("""
                Best Dock Energy cannot read the Dock: the Dock refused Best Dock Energy and \
                \(self.escalation.replacedHelpers, privacy: .public) helpers in a row. Quit and reopen \
                Best Dock Energy to put the panels back beside the Dock.
                """)
            }
            if self.escalation.mode == .gaveUp {
                DockGeometryLog.logger.error("""
                No more Dock reader helpers until the Dock restarts or the panels are shown again; Best Dock Energy \
                still tries reading the Dock itself every minute
                """)
            }
        case .keep:
            if read?.frame != nil, self.lastHelperFailure != nil {
                DockGeometryLog.logger.notice("""
                Dock reader helper answers (pid \(self.helper?.pid ?? 0, privacy: .public))
                """)
                self.lastHelperFailure = nil
                self.relaunchAdviceLogged = false
            }
        }
        return self.finish(read ?? .failed(.refused), source: .helper)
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
