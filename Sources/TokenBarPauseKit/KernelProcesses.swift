import Darwin
import Foundation

// MARK: - Kernel process table

// Reads the process table with sysctl(KERN_PROC_*), never by parsing `ps`. Shared by Token Bar's pause engine and the
// crash helper, so it depends on Foundation and Darwin only.

/// One process as the kernel reports it. Holds no arguments, environment or other process memory.
public struct KernelProcess: Sendable, Equatable, Hashable {
    public var pid: Int32
    public var ppid: Int32
    public var pgid: Int32
    /// Effective user ID.
    public var uid: UInt32
    /// Real user ID.
    public var realUID: UInt32
    /// The kernel's start time in microseconds since 1970. With the pid it identifies the process: a reused pid has a
    /// different start time.
    public var startTime: Int64
    /// The kernel's short name (`p_comm`, at most 16 characters).
    public var name: String
    /// True while the process is stopped (SIGSTOP, or job control).
    public var isStopped: Bool
    /// True for a process that has exited but not been reaped. Its pid cannot be reused yet.
    public var isZombie: Bool
    /// The foreground process group of the process's controlling terminal, or 0 without one (`e_tpgid`).
    public var terminalForegroundGroup: Int32

    public init(
        pid: Int32,
        ppid: Int32,
        pgid: Int32 = 0,
        uid: UInt32,
        realUID: UInt32? = nil,
        startTime: Int64,
        name: String,
        isStopped: Bool = false,
        isZombie: Bool = false,
        terminalForegroundGroup: Int32 = 0)
    {
        self.pid = pid
        self.ppid = ppid
        self.pgid = pgid
        self.uid = uid
        self.realUID = realUID ?? uid
        self.startTime = startTime
        self.name = name
        self.isStopped = isStopped
        self.isZombie = isZombie
        self.terminalForegroundGroup = terminalForegroundGroup
    }

    public var identity: ProcessIdentity {
        ProcessIdentity(pid: self.pid, startTime: self.startTime)
    }
}

/// A pid and its start time: names exactly one process for the life of a boot.
public struct ProcessIdentity: Sendable, Equatable, Hashable, Codable, CustomStringConvertible {
    public var pid: Int32
    public var startTime: Int64

    public init(pid: Int32, startTime: Int64) {
        self.pid = pid
        self.startTime = startTime
    }

    public var description: String { "\(self.pid)@\(self.startTime)" }
}

/// The answer to "is there a process with this pid?". A kernel error is never mistaken for absence.
public enum ProcessLookupResult: Sendable, Equatable {
    case found(KernelProcess)
    /// The kernel positively reported no such process.
    case absent
    /// The kernel could not answer (the errno it reported).
    case unavailable(Int32)

    public var process: KernelProcess? {
        if case let .found(process) = self { return process }
        return nil
    }
}

/// Whether a recorded process still exists, judged by pid, start time and owner.
public enum ProcessLiveness: Sendable, Equatable {
    case alive(KernelProcess)
    /// Positively gone: no such pid, a zombie, or the pid now names another process or user.
    case gone
    /// The kernel could not answer; nothing may be concluded.
    case unknown
}

/// Looks up single processes. Injected so tests can supply a fake table.
public protocol ProcessLookup: Sendable {
    func lookup(_ pid: Int32) -> ProcessLookupResult
}

public extension ProcessLookup {
    func process(_ pid: Int32) -> KernelProcess? {
        self.lookup(pid).process
    }

    func liveness(_ identity: ProcessIdentity, uid: UInt32) -> ProcessLiveness {
        switch self.lookup(identity.pid) {
        case .absent:
            return .gone
        case .unavailable:
            return .unknown
        case let .found(process):
            guard process.startTime == identity.startTime, process.uid == uid, process.realUID == uid,
                  !process.isZombie
            else { return .gone }
            return .alive(process)
        }
    }

    /// True only when `identity` positively still names a live process owned by `uid`.
    func isAlive(_ identity: ProcessIdentity, uid: UInt32) -> Bool {
        if case .alive = self.liveness(identity, uid: uid) { return true }
        return false
    }
}

public enum KernelProcessTable {
    public static func lookup(_ pid: Int32) -> ProcessLookupResult {
        guard pid > 0 else { return .absent }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0 else { return .unavailable(errno) }
        // The kernel answers a missing pid with success and no data.
        if size == 0 { return .absent }
        guard size == MemoryLayout<kinfo_proc>.stride else { return .unavailable(EINVAL) }
        let process = self.convert(info)
        return process.pid == pid ? .found(process) : .unavailable(EINVAL)
    }

    /// The process with `pid`, or nil when there is none or the kernel could not answer.
    public static func process(_ pid: Int32) -> KernelProcess? {
        self.lookup(pid).process
    }

    /// Every process whose effective user is `uid`. Nil when the kernel could not list them.
    public static func processes(uid: UInt32 = getuid()) -> [KernelProcess]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: uid)]
        // The table can grow between the size query and the read; retry with headroom.
        for _ in 0..<5 {
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else { return nil }
            size += 64 * MemoryLayout<kinfo_proc>.stride
            let capacity = size / MemoryLayout<kinfo_proc>.stride
            var buffer = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
            let result = buffer.withUnsafeMutableBytes { raw in
                sysctl(&mib, UInt32(mib.count), raw.baseAddress, &size, nil, 0)
            }
            if result == 0 {
                let count = size / MemoryLayout<kinfo_proc>.stride
                return buffer.prefix(count).map(self.convert).filter { $0.pid > 0 && $0.uid == uid }
            }
            if errno != ENOMEM { return nil }
        }
        return nil
    }

    static func convert(_ info: kinfo_proc) -> KernelProcess {
        var comm = info.kp_proc.p_comm
        let name = withUnsafeBytes(of: &comm) { raw in
            let bytes = raw.prefix { $0 != 0 }
            return String(decoding: bytes, as: UTF8.self)
        }
        let start = info.kp_proc.p_starttime
        return KernelProcess(
            pid: info.kp_proc.p_pid,
            ppid: info.kp_eproc.e_ppid,
            pgid: info.kp_eproc.e_pgid,
            uid: info.kp_eproc.e_ucred.cr_uid,
            realUID: info.kp_eproc.e_pcred.p_ruid,
            startTime: Int64(start.tv_sec) * 1_000_000 + Int64(start.tv_usec),
            name: name,
            isStopped: info.kp_proc.p_stat == SSTOP,
            isZombie: info.kp_proc.p_stat == SZOMB,
            terminalForegroundGroup: info.kp_eproc.e_tpgid)
    }

    /// The current boot's session UUID (`kern.bootsessionuuid`), which Orca also records as `bootId`.
    public static func bootSession() -> BootSession {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return .unavailable }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return .unavailable }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: bytes, as: UTF8.self)
        return value.isEmpty ? .unavailable : .id(value)
    }

    /// The boot session ID, or nil when it cannot be read.
    public static func bootSessionID() -> String? {
        if case let .id(value) = self.bootSession() { return value }
        return nil
    }
}

/// The current boot, or the fact that it could not be determined. Recovery state is discarded only on a positively
/// different boot.
public enum BootSession: Sendable, Equatable {
    case id(String)
    case unavailable

    public func matches(_ recorded: String) -> Bool? {
        switch self {
        case let .id(current): current == recorded
        case .unavailable: nil
        }
    }
}

public struct LiveProcessLookup: ProcessLookup {
    public init() {}

    public func lookup(_ pid: Int32) -> ProcessLookupResult {
        KernelProcessTable.lookup(pid)
    }
}

// MARK: - Boot clock

/// Seconds since boot, including time asleep (`mach_continuous_time`). Unlike the wall clock it never jumps when the
/// user or the network changes the time, and unlike uptime it keeps counting while the Mac sleeps, so a timed pause
/// lasts exactly its chosen duration. Meaningful only within one boot.
public enum BootClock {
    public static func seconds() -> TimeInterval {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let ticks = Double(mach_continuous_time())
        guard timebase.denom != 0 else { return ticks / 1_000_000_000 }
        return ticks * Double(timebase.numer) / Double(timebase.denom) / 1_000_000_000
    }
}

// MARK: - Signals

/// Sends the two signals pausing uses. Injected so tests can record instead of signalling.
public protocol PauseSignalSending: Sendable {
    /// Returns 0 on success, otherwise the errno `kill(2)` reported.
    func send(_ signal: PauseSignal, to pid: Int32) -> Int32
}

/// The only signals the pause engine and the helper can send. Nothing else is expressible.
public enum PauseSignal: Sendable, Equatable {
    case stop
    case resume

    public var rawSignal: Int32 {
        switch self {
        case .stop: SIGSTOP
        case .resume: SIGCONT
        }
    }
}

/// Signals with `kill(2)`, refusing pid 1 and below (which would mean init or a process group) and this process.
public struct KillSignalSender: PauseSignalSending {
    public init() {}

    public func send(_ signal: PauseSignal, to pid: Int32) -> Int32 {
        guard pid > 1, pid != getpid() else { return EPERM }
        return kill(pid, signal.rawSignal) == 0 ? 0 : errno
    }
}

/// What happened when a process was signalled by identity.
public enum GuardedSignalOutcome: Sendable, Equatable {
    case sent
    /// Positively gone before or after the signal; nothing more to do for it.
    case gone
    /// The pid exists but no longer matches what was expected (parent, state or other checks). Not signalled.
    case mismatch
    /// The kernel could not answer the lookup. Not signalled.
    case unavailable
    /// `kill(2)` failed with this errno.
    case failed(Int32)
}

/// Signals a process by identity rather than by bare pid.
///
/// macOS has no identity-bound signal (no pidfd), so a pid could in theory be reused between the final check and
/// `kill(2)`. This keeps that window as small as the platform allows:
/// - the identity (pid, start time, owner) and, when given, the expected parent are re-read immediately before the
///   signal;
/// - the identity is checked again immediately after it, and a STOP that reached a successor is undone at once;
/// - callers stop parents before children and resume children before parents, so a child's pid cannot be reused while
///   its stopped parent holds it (a child that exits stays a zombie until its parent reaps it).
/// A residual race remains for the first process of each tree, whose parent keeps running. It requires that process to
/// be killed by someone else, reaped, and its pid reissued within microseconds.
public enum GuardedSignal {
    public static func send(
        _ signal: PauseSignal,
        to identity: ProcessIdentity,
        parent: ProcessIdentity?,
        uid: UInt32,
        lookup: some ProcessLookup,
        signals: some PauseSignalSending,
        accept: (KernelProcess) -> Bool = { _ in true })
        -> GuardedSignalOutcome
    {
        guard identity.pid > 1 else { return .mismatch }
        switch lookup.liveness(identity, uid: uid) {
        case .gone: return .gone
        case .unknown: return .unavailable
        case let .alive(process):
            if let parent {
                // The parent may belong to another user (`login` is root's); only its identity matters.
                guard process.ppid == parent.pid else { return .mismatch }
                switch lookup.lookup(parent.pid) {
                case let .found(current) where current.startTime == parent.startTime && !current.isZombie: break
                case .found, .absent: return .mismatch
                case .unavailable: return .unavailable
                }
            }
            guard accept(process) else { return .mismatch }
        }
        let result = signals.send(signal, to: identity.pid)
        if result == ESRCH { return .gone }
        guard result == 0 else { return .failed(result) }
        switch lookup.lookup(identity.pid) {
        case let .found(after) where after.startTime != identity.startTime:
            // The pid was reissued in the gap: undo a stop on the successor.
            if signal == .stop { _ = signals.send(.resume, to: identity.pid) }
            return .mismatch
        case .absent:
            return .gone
        default:
            return .sent
        }
    }
}
