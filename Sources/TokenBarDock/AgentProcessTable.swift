import Darwin
import Foundation
import TokenBarPauseKit

// MARK: - Process table for pausing

/// CPU time and memory of one process, from libproc task info.
struct AgentProcessUsage: Sendable, Equatable {
    /// User plus system CPU time, in nanoseconds.
    var cpuNanoseconds: UInt64
    var residentBytes: UInt64
}

/// Everything the pause engine reads about processes. Injected so tests can supply a synthetic table.
protocol AgentProcessInspecting: Sendable {
    /// The current user's processes, or nil when the kernel could not list them.
    func processes() -> [KernelProcess]?
    func lookup(_ pid: Int32) -> ProcessLookupResult
    /// The executable's path (libproc `proc_pidpath`), never the arguments.
    func executablePath(_ pid: Int32) -> String?
    /// The current working directory (libproc `PROC_PIDVNODEPATHINFO`).
    func workingDirectory(_ pid: Int32) -> String?
    func usage(_ pid: Int32) -> AgentProcessUsage?
}

extension AgentProcessInspecting {
    var processLookup: InspectorLookup { InspectorLookup(inspector: self) }

    func process(_ pid: Int32) -> KernelProcess? {
        self.lookup(pid).process
    }
}

/// Adapts an inspector to the kit's `ProcessLookup`.
struct InspectorLookup: ProcessLookup {
    let inspector: any AgentProcessInspecting

    func lookup(_ pid: Int32) -> ProcessLookupResult {
        self.inspector.lookup(pid)
    }
}

/// Reads the live process table with sysctl and libproc.
struct SystemAgentProcessInspector: AgentProcessInspecting {
    func processes() -> [KernelProcess]? {
        KernelProcessTable.processes(uid: getuid())
    }

    func lookup(_ pid: Int32) -> ProcessLookupResult {
        KernelProcessTable.lookup(pid)
    }

    func executablePath(_ pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))  // PROC_PIDPATHINFO_MAXSIZE
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        return String(decoding: buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }, as: UTF8.self)
    }

    func workingDirectory(_ pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        var path = info.pvi_cdir.vip_path
        let value = withUnsafeBytes(of: &path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return value.isEmpty ? nil : value
    }

    func usage(_ pid: Int32) -> AgentProcessUsage? {
        guard pid > 0 else { return nil }
        var info = proc_taskinfo()
        let size = Int32(MemoryLayout<proc_taskinfo>.stride)
        guard proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, size) == size else { return nil }
        // Task times are in Mach absolute time units (nanoseconds on Intel, ticks on Apple silicon).
        let ticks = info.pti_total_user &+ info.pti_total_system
        return AgentProcessUsage(
            cpuNanoseconds: Self.nanoseconds(fromMachTicks: ticks),
            residentBytes: info.pti_resident_size)
    }

    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    static func nanoseconds(fromMachTicks ticks: UInt64) -> UInt64 {
        let base = self.timebase
        guard base.denom != 0, base.numer != base.denom else { return ticks }
        return UInt64((Double(ticks) * Double(base.numer) / Double(base.denom)).rounded())
    }
}

/// One reading of the user's processes, indexed for walking trees.
struct AgentProcessSnapshot: Sendable {
    let byPID: [Int32: KernelProcess]
    let children: [Int32: [KernelProcess]]

    init(_ processes: [KernelProcess]) {
        var byPID: [Int32: KernelProcess] = [:]
        for process in processes where process.pid > 0 {
            byPID[process.pid] = process
        }
        var children: [Int32: [KernelProcess]] = [:]
        for process in byPID.values where process.ppid != process.pid {
            children[process.ppid, default: []].append(process)
        }
        for key in children.keys {
            children[key]?.sort { $0.pid < $1.pid }
        }
        self.byPID = byPID
        self.children = children
    }

    func process(_ pid: Int32) -> KernelProcess? {
        self.byPID[pid]
    }

    func parent(of process: KernelProcess) -> KernelProcess? {
        guard process.ppid > 0, process.ppid != process.pid else { return nil }
        return self.byPID[process.ppid]
    }

    /// How many ancestors `pid` has below pid 1 (its depth in the tree).
    func depth(of pid: Int32) -> Int {
        self.ancestors(of: pid).count
    }

    /// The ancestors of `pid`, nearest first, stopping before pid 1.
    func ancestors(of pid: Int32) -> [KernelProcess] {
        var result: [KernelProcess] = []
        var seen: Set<Int32> = [pid]
        var current = self.byPID[pid]
        while let process = current, let parent = self.parent(of: process), parent.pid > 1,
              seen.insert(parent.pid).inserted
        {
            result.append(parent)
            current = parent
        }
        return result
    }

    /// `root`'s descendants, breadth-first (parents before children), skipping any process for which `prune` is true
    /// together with everything below it.
    func descendants(of root: KernelProcess, prune: (KernelProcess) -> Bool) -> [KernelProcess] {
        var result: [KernelProcess] = []
        var queue = self.children[root.pid] ?? []
        var seen: Set<Int32> = [root.pid]
        var index = 0
        while index < queue.count {
            let process = queue[index]
            index += 1
            guard seen.insert(process.pid).inserted, !prune(process) else { continue }
            result.append(process)
            queue.append(contentsOf: self.children[process.pid] ?? [])
        }
        return result
    }
}
