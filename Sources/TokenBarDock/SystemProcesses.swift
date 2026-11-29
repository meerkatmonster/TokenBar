import Darwin
import Foundation

/// One row of the "top processes" lists in the system stats menu.
public struct SystemProcessUsage: Equatable, Sendable {
    public var name: String
    /// Recent CPU use as `ps` reports it: 100 is one full core.
    public var cpuPercent: Double
    public var memoryBytes: UInt64
    /// Process ID, used to look up the full executable name; 0 when unknown.
    public var pid: Int32

    public init(name: String, cpuPercent: Double, memoryBytes: UInt64, pid: Int32 = 0) {
        self.name = name
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
        self.pid = pid
    }
}

/// Lists the busiest processes, read on demand when the system stats menu opens.
public enum SystemProcessSampler {
    /// Runs `ps` once (tens of milliseconds) and returns every process it lists, named by `ucomm`.
    ///
    /// `ucomm` is the kernel's own process name. Unlike `comm`, it never makes `ps` fetch a process's
    /// argument buffer, which can hold secrets. The kernel truncates it to 16 characters ("Wispr Flow
    /// Helper (Renderer)" reads as "Wispr Flow Helpe"); `topLists` restores full names for the rows shown.
    ///
    /// This waits for `ps`; never call it on the main thread. The menu uses ``sample(timeout:completion:)``.
    public static func sample() -> [SystemProcessUsage] {
        self.run(timeout: nil) ?? []
    }

    /// Runs `ps` on a background queue and passes what it found to `completion`, also on a background queue:
    /// nil when `ps` failed or was still running after `timeout` seconds, in which case it is stopped.
    public static func sample(
        timeout: TimeInterval,
        completion: @escaping @Sendable ([SystemProcessUsage]?) -> Void)
    {
        DispatchQueue.global(qos: .userInitiated).async {
            completion(self.run(timeout: timeout))
        }
    }

    private static func run(timeout: TimeInterval?) -> [SystemProcessUsage]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        process.arguments = ["-Ao", "pid=,pcpu=,rss=,ucomm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let deadline = timeout.map { timeout in
            let box = RunningProcess(process)
            let item = DispatchWorkItem { box.stop() }
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: item)
            return item
        }
        // Ends when `ps` exits or is stopped, either of which closes its end of the pipe.
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        deadline?.cancel()
        guard process.terminationReason == .exit, process.terminationStatus == 0,
              let output = String(data: data, encoding: .utf8)
        else { return nil }
        return self.parse(output)
    }

    /// Parses `ps -Ao pid=,pcpu=,rss=,ucomm=` output: process ID, CPU percent, resident kilobytes, then
    /// the name, which may contain spaces and is padded with trailing spaces to 16 characters.
    static func parse(_ output: String) -> [SystemProcessUsage] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 3, omittingEmptySubsequences: true)
            guard fields.count == 4,
                  let pid = Int32(fields[0]),
                  // `ps` prints a decimal comma in some locales.
                  let cpu = Double(fields[1].replacingOccurrences(of: ",", with: ".")),
                  // "nan", "inf" and negative numbers parse, but are not readings; they would break sorting.
                  cpu.isFinite, cpu >= 0,
                  let kilobytes = UInt64(fields[2])
            else { return nil }
            let name = fields[3].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return SystemProcessUsage(name: name, cpuPercent: cpu, memoryBytes: kilobytes * 1024, pid: pid)
        }
    }

    public static func topByCPU(_ processes: [SystemProcessUsage], limit: Int = 5) -> [SystemProcessUsage] {
        Array(processes.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(limit))
    }

    public static func topByMemory(_ processes: [SystemProcessUsage], limit: Int = 5) -> [SystemProcessUsage] {
        Array(processes.sorted { $0.memoryBytes > $1.memoryBytes }.prefix(limit))
    }

    /// The busiest processes by CPU (at or above `minimumCPU`) and by memory, with full executable
    /// names looked up for those rows only, each process at most once.
    public static func topLists(
        _ processes: [SystemProcessUsage],
        limit: Int,
        minimumCPU: Double = 0)
        -> (cpu: [SystemProcessUsage], memory: [SystemProcessUsage])
    {
        self.topLists(processes, limit: limit, minimumCPU: minimumCPU, executableName: self.executableName(pid:))
    }

    static func topLists(
        _ processes: [SystemProcessUsage],
        limit: Int,
        minimumCPU: Double,
        executableName: (Int32) -> String?)
        -> (cpu: [SystemProcessUsage], memory: [SystemProcessUsage])
    {
        let cpu = self.topByCPU(processes, limit: limit).filter { $0.cpuPercent >= minimumCPU }
        let memory = self.topByMemory(processes, limit: limit)
        var names: [Int32: String] = [:]
        for process in cpu + memory where process.pid > 0 && names[process.pid] == nil {
            names[process.pid] = self.fullName(of: process, executableName: executableName)
        }
        func named(_ process: SystemProcessUsage) -> SystemProcessUsage {
            var copy = process
            copy.name = names[process.pid] ?? process.name
            return copy
        }
        return (cpu.map(named), memory.map(named))
    }

    /// The process's full executable name, or its `ucomm` name when the path is unavailable.
    ///
    /// The kernel derives `ucomm` from the executable's file name, so a path whose file name does not start
    /// with it belongs to another process: the PID was reused between `ps` and the lookup.
    static func fullName(of process: SystemProcessUsage, executableName: (Int32) -> String?) -> String {
        guard let full = executableName(process.pid), full.hasPrefix(process.name) else { return process.name }
        return full
    }

    /// The last path component of the process's executable, via `proc_pidpath`.
    ///
    /// `proc_pidpath` asks the kernel for the path of the process's executable file (PROC_PIDPATHINFO, built
    /// from the process's text vnode); it does not read the process's arguments or environment. It often
    /// fails for processes owned by other users, which then keep their `ucomm` name.
    static func executableName(pid: Int32) -> String? {
        guard pid > 0 else { return nil }
        var buffer = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))  // PROC_PIDPATHINFO_MAXSIZE
        let length = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard length > 0 else { return nil }
        let bytes = buffer.prefix(Int(length)).map { UInt8(bitPattern: $0) }
        let name = (String(decoding: bytes, as: UTF8.self) as NSString).lastPathComponent
        return name.isEmpty || name == "/" ? nil : name
    }
}

/// A `ps` run the deadline may stop from another queue.
private final class RunningProcess: @unchecked Sendable {
    private let process: Process

    init(_ process: Process) {
        self.process = process
    }

    func stop() {
        if self.process.isRunning {
            self.process.terminate()
        }
    }
}
