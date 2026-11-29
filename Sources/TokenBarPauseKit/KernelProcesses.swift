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
    /// True while the process is stopped (SIGSTOP).
    public var isStopped: Bool

    public init(
        pid: Int32,
        ppid: Int32,
        pgid: Int32 = 0,
        uid: UInt32,
        realUID: UInt32? = nil,
        startTime: Int64,
        name: String,
        isStopped: Bool = false)
    {
        self.pid = pid
        self.ppid = ppid
        self.pgid = pgid
        self.uid = uid
        self.realUID = realUID ?? uid
        self.startTime = startTime
        self.name = name
        self.isStopped = isStopped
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

/// Looks up single processes. Injected so tests can supply a fake table.
public protocol ProcessLookup: Sendable {
    func process(_ pid: Int32) -> KernelProcess?
}

public extension ProcessLookup {
    /// True when `identity` still names a live process owned by `uid`.
    func isAlive(_ identity: ProcessIdentity, uid: UInt32) -> Bool {
        guard let process = self.process(identity.pid) else { return false }
        return process.startTime == identity.startTime && process.uid == uid && process.realUID == uid
    }
}

public enum KernelProcessTable {
    /// The process with `pid`, or nil when there is none (or it is a zombie the kernel no longer describes).
    public static func process(_ pid: Int32) -> KernelProcess? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride
        else { return nil }
        let process = self.convert(info)
        return process.pid == pid ? process : nil
    }

    /// Every process whose effective user is `uid`.
    public static func processes(uid: UInt32 = getuid()) -> [KernelProcess] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_UID, Int32(bitPattern: uid)]
        // The table can grow between the size query and the read; retry with headroom.
        for _ in 0..<5 {
            var size = 0
            guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0 else { return [] }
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
            if errno != ENOMEM { return [] }
        }
        return []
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
            isStopped: info.kp_proc.p_stat == SSTOP)
    }

    /// The current boot's session UUID (`kern.bootsessionuuid`), which Orca also records as `bootId`.
    public static func bootSessionID() -> String? {
        var size = 0
        guard sysctlbyname("kern.bootsessionuuid", nil, &size, nil, 0) == 0, size > 1 else { return nil }
        var buffer = [CChar](repeating: 0, count: size)
        guard sysctlbyname("kern.bootsessionuuid", &buffer, &size, nil, 0) == 0 else { return nil }
        let bytes = buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        let value = String(decoding: bytes, as: UTF8.self)
        return value.isEmpty ? nil : value
    }
}

public struct LiveProcessLookup: ProcessLookup {
    public init() {}

    public func process(_ pid: Int32) -> KernelProcess? {
        KernelProcessTable.process(pid)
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
