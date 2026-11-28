import Foundation

/// One row of the "top processes" lists in the system stats menu.
public struct SystemProcessUsage: Equatable, Sendable {
    public var name: String
    /// Recent CPU use as `ps` reports it: 100 is one full core.
    public var cpuPercent: Double
    public var memoryBytes: UInt64

    public init(name: String, cpuPercent: Double, memoryBytes: UInt64) {
        self.name = name
        self.cpuPercent = cpuPercent
        self.memoryBytes = memoryBytes
    }
}

/// Lists the busiest processes, read on demand when the system stats menu opens.
public enum SystemProcessSampler {
    /// Runs `ps` once (tens of milliseconds) and returns every process it lists.
    public static func sample() -> [SystemProcessUsage] {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/ps")
        // `ucomm` is the kernel's own process name. Unlike `comm`, it never makes `ps` fetch a process's
        // argument buffer, which can hold secrets. The kernel truncates it to 16 characters, so a long
        // name such as "Wispr Flow Helper (Renderer)" reads as "Wispr Flow Helpe".
        process.arguments = ["-Ao", "pcpu=,rss=,ucomm="]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return []
        }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0, let output = String(data: data, encoding: .utf8) else { return [] }
        return self.parse(output)
    }

    /// Parses `ps -Ao pcpu=,rss=,ucomm=` output: CPU percent, resident kilobytes, then the name, which
    /// may contain spaces and is padded with trailing spaces to 16 characters.
    static func parse(_ output: String) -> [SystemProcessUsage] {
        output.split(separator: "\n").compactMap { line in
            let fields = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard fields.count == 3,
                  // `ps` prints a decimal comma in some locales.
                  let cpu = Double(fields[0].replacingOccurrences(of: ",", with: ".")),
                  let kilobytes = UInt64(fields[1])
            else { return nil }
            let name = fields[2].trimmingCharacters(in: .whitespaces)
            guard !name.isEmpty else { return nil }
            return SystemProcessUsage(name: name, cpuPercent: cpu, memoryBytes: kilobytes * 1024)
        }
    }

    public static func topByCPU(_ processes: [SystemProcessUsage], limit: Int = 5) -> [SystemProcessUsage] {
        Array(processes.sorted { $0.cpuPercent > $1.cpuPercent }.prefix(limit))
    }

    public static func topByMemory(_ processes: [SystemProcessUsage], limit: Int = 5) -> [SystemProcessUsage] {
        Array(processes.sorted { $0.memoryBytes > $1.memoryBytes }.prefix(limit))
    }
}
