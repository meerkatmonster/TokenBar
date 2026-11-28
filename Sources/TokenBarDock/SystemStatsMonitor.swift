import Darwin
import IOKit
import Foundation

/// Samples CPU, memory, and temperature on a background queue and delivers snapshots on the main actor.
@MainActor
public final class SystemStatsMonitor {
    public private(set) var snapshot = SystemStatsSnapshot()
    /// Recent readings, for widgets that draw a trend.
    public private(set) var history = SystemStatsHistory()
    public var onUpdate: ((SystemStatsSnapshot) -> Void)?

    private let reader = SystemStatsReader()
    private let queue = DispatchQueue(label: "TokenBarDock.SystemStats", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let interval: TimeInterval

    public init(interval: TimeInterval = 2) {
        self.interval = max(0.5, interval)
    }

    public var isRunning: Bool {
        self.timer != nil
    }

    public func start() {
        guard self.timer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: self.queue)
        timer.schedule(deadline: .now(), repeating: self.interval, leeway: .milliseconds(250))
        timer.setEventHandler(handler: Self.makeSampler(reader: self.reader) { [weak self] snapshot in
            Task { @MainActor [weak self] in
                guard let self, self.timer != nil else { return }
                self.snapshot = snapshot
                self.history.append(snapshot)
                self.onUpdate?(snapshot)
            }
        })
        timer.resume()
        self.timer = timer
    }

    public func stop() {
        self.timer?.cancel()
        self.timer = nil
    }

    /// Builds the timer's handler outside the main actor, since it runs on the sampling queue.
    private nonisolated static func makeSampler(
        reader: SystemStatsReader,
        deliver: @escaping @Sendable (SystemStatsSnapshot) -> Void)
        -> @Sendable () -> Void
    {
        { deliver(reader.sample()) }
    }
}

/// The host port, acquired once for the process.
///
/// Every `mach_host_self()` call adds a user reference to the host send right, and nothing here would
/// release it; calling it per sample leaked a reference several times every two seconds. Readers use
/// this one right instead, which lives as long as the process.
enum MachHost {
    static let port: mach_port_t = mach_host_self()
}

/// Reads the kernel counters and thermal sensors. Confined to the monitor's serial queue.
final class SystemStatsReader: @unchecked Sendable {
    private var previousTicks: CPUTicks?
    private let thermalSensors = ThermalSensors()
    private var previousNetwork: (interfaces: [NetworkCounterSource.InterfaceCounters], time: TimeInterval)?
    private var disk: (total: UInt64, available: UInt64)?
    private var sampleCount = 0

    /// Free disk space moves slowly and is the costliest reading, so it is refreshed less often.
    private static let diskRefreshEverySamples = 15

    struct CPUTicks {
        var user: UInt64
        var system: UInt64
        var idle: UInt64
        var nice: UInt64
    }

    func sample() -> SystemStatsSnapshot {
        var snapshot = SystemStatsSnapshot(memoryTotalBytes: ProcessInfo.processInfo.physicalMemory)

        if let ticks = Self.readCPUTicks() {
            if let previous = self.previousTicks, let usage = Self.usage(from: previous, to: ticks) {
                snapshot.cpuUsage = usage.total
                snapshot.cpuUser = usage.user
                snapshot.cpuSystem = usage.system
            }
            self.previousTicks = ticks
        }

        if let memory = Self.readMemory() {
            snapshot.memoryAppBytes = memory.app
            snapshot.memoryWiredBytes = memory.wired
            snapshot.memoryCompressedBytes = memory.compressed
            snapshot.memoryUsedBytes = memory.app + memory.wired + memory.compressed
        }
        snapshot.memoryPressure = Self.readMemoryPressure()
        snapshot.swapUsedBytes = Self.readSwapUsed()

        let thermal = self.thermalSensors.read()
        snapshot.temperature = thermal.hottestDie
        snapshot.averageTemperature = thermal.averageDie
        snapshot.batteryTemperature = thermal.battery
        snapshot.thermalState = ProcessInfo.processInfo.thermalState

        snapshot.gpuUsage = GPUUsageSource.read()
        let now = ProcessInfo.processInfo.systemUptime
        snapshot.uptime = now
        if let interfaces = NetworkCounterSource.read() {
            if let previous = self.previousNetwork {
                let interval = now - previous.time
                let moved = NetworkCounterSource.transferred(from: previous.interfaces, to: interfaces)
                snapshot.networkDownRate = NetworkCounterSource.rate(bytes: moved.received, interval: interval)
                snapshot.networkUpRate = NetworkCounterSource.rate(bytes: moved.sent, interval: interval)
            }
            self.previousNetwork = (interfaces, now)
        }
        snapshot.battery = BatterySource.read()
        if self.sampleCount % Self.diskRefreshEverySamples == 0 {
            self.disk = DiskSource.read()
        }
        self.sampleCount += 1
        snapshot.diskTotalBytes = self.disk?.total
        snapshot.diskAvailableBytes = self.disk?.available
        if let output = OutputVolumeSource.read() {
            snapshot.outputVolume = output.volume
            snapshot.isOutputMuted = output.isMuted
        }
        return snapshot
    }

    // MARK: - CPU

    static func usage(from previous: CPUTicks, to current: CPUTicks) -> (total: Double, user: Double, system: Double)? {
        // Counters are 32-bit in the kernel and wrap; a wrapped interval is skipped rather than misread.
        guard current.user >= previous.user, current.system >= previous.system,
              current.idle >= previous.idle, current.nice >= previous.nice
        else { return nil }
        let user = Double(current.user - previous.user) + Double(current.nice - previous.nice)
        let system = Double(current.system - previous.system)
        let idle = Double(current.idle - previous.idle)
        let total = user + system + idle
        guard total > 0 else { return nil }
        return ((user + system) / total * 100, user / total * 100, system / total * 100)
    }

    private static func readCPUTicks() -> CPUTicks? {
        var info = host_cpu_load_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics(MachHost.port, HOST_CPU_LOAD_INFO, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        // cpu_ticks is indexed by CPU_STATE_USER, _SYSTEM, _IDLE, _NICE.
        return CPUTicks(
            user: UInt64(info.cpu_ticks.0),
            system: UInt64(info.cpu_ticks.1),
            idle: UInt64(info.cpu_ticks.2),
            nice: UInt64(info.cpu_ticks.3))
    }

    // MARK: - Memory

    /// Activity Monitor's "Memory Used": app memory + wired + compressed.
    static func readMemory() -> (app: UInt64, wired: UInt64, compressed: UInt64)? {
        var statistics = vm_statistics64_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &statistics) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(MachHost.port, HOST_VM_INFO64, $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return nil }
        var pageSize: vm_size_t = 0
        guard host_page_size(MachHost.port, &pageSize) == KERN_SUCCESS else { return nil }
        let page = UInt64(pageSize)
        let internalPages = UInt64(statistics.internal_page_count)
        let purgeablePages = UInt64(statistics.purgeable_count)
        return (
            app: (internalPages > purgeablePages ? internalPages - purgeablePages : 0) * page,
            wired: UInt64(statistics.wire_count) * page,
            compressed: UInt64(statistics.compressor_page_count) * page)
    }

    /// Bytes of memory currently pushed out to swap files on disk.
    static func readSwapUsed() -> UInt64? {
        var usage = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &usage, &size, nil, 0) == 0 else { return nil }
        return usage.xsu_used
    }

    static func readMemoryPressure() -> SystemMemoryPressure {
        var level: Int32 = 0
        var size = MemoryLayout<Int32>.size
        guard sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0 else {
            return .normal
        }
        return SystemMemoryPressure(kernelLevel: level)
    }
}
