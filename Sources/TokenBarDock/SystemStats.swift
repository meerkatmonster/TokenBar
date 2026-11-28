import Foundation

/// Memory pressure as the kernel reports it, the same signal Activity Monitor colours its graph with.
public enum SystemMemoryPressure: Int, Equatable, Sendable {
    case normal = 1
    case warning = 2
    case critical = 4

    public init(kernelLevel: Int32) {
        self = Self(rawValue: Int(kernelLevel)) ?? .normal
    }
}

/// Battery state for the battery widget. Absent on Macs without a battery.
public struct SystemBatteryStatus: Equatable, Sendable {
    /// Charge, `0...100`.
    public var percent: Double
    public var isCharging: Bool
    public var isPluggedIn: Bool
    /// Minutes until empty (on battery) or full (charging), when the system has an estimate.
    public var minutesRemaining: Int?

    public init(percent: Double, isCharging: Bool, isPluggedIn: Bool, minutesRemaining: Int? = nil) {
        self.percent = min(100, max(0, percent))
        self.isCharging = isCharging
        self.isPluggedIn = isPluggedIn
        self.minutesRemaining = minutesRemaining
    }

    public var level: DockUsageLevel {
        // A low battery only matters while it is still draining.
        self.isPluggedIn ? .normal : DockUsageLevel(percentLeft: self.percent)
    }
}

/// One reading of the machine's vital signs for the Dock's system panel.
public struct SystemStatsSnapshot: Equatable, Sendable {
    /// Share of all CPU cores in use, `0...100`. Nil until two samples exist to compare.
    public var cpuUsage: Double?
    public var cpuUser: Double?
    public var cpuSystem: Double?

    public var memoryUsedBytes: UInt64?
    public var memoryTotalBytes: UInt64
    public var memoryAppBytes: UInt64?
    public var memoryWiredBytes: UInt64?
    public var memoryCompressedBytes: UInt64?
    public var memoryPressure: SystemMemoryPressure
    /// Memory pushed out to swap files. Sustained swap means the Mac wants more memory than it has.
    public var swapUsedBytes: UInt64?

    /// Hottest SoC die sensor in °C. Nil when the sensors are unavailable.
    public var temperature: Double?
    public var averageTemperature: Double?
    public var batteryTemperature: Double?
    public var thermalState: ProcessInfo.ThermalState

    /// GPU utilisation, `0...100`.
    public var gpuUsage: Double?
    /// Network throughput in bytes per second. Nil until two samples exist to compare.
    public var networkDownRate: Double?
    public var networkUpRate: Double?
    public var battery: SystemBatteryStatus?
    public var diskTotalBytes: UInt64?
    public var diskAvailableBytes: UInt64?
    /// Output volume, `0...1`.
    public var outputVolume: Double?
    public var isOutputMuted: Bool
    public var uptime: TimeInterval

    public init(
        cpuUsage: Double? = nil,
        cpuUser: Double? = nil,
        cpuSystem: Double? = nil,
        memoryUsedBytes: UInt64? = nil,
        memoryTotalBytes: UInt64 = 0,
        memoryAppBytes: UInt64? = nil,
        memoryWiredBytes: UInt64? = nil,
        memoryCompressedBytes: UInt64? = nil,
        memoryPressure: SystemMemoryPressure = .normal,
        swapUsedBytes: UInt64? = nil,
        temperature: Double? = nil,
        averageTemperature: Double? = nil,
        batteryTemperature: Double? = nil,
        thermalState: ProcessInfo.ThermalState = .nominal,
        gpuUsage: Double? = nil,
        networkDownRate: Double? = nil,
        networkUpRate: Double? = nil,
        battery: SystemBatteryStatus? = nil,
        diskTotalBytes: UInt64? = nil,
        diskAvailableBytes: UInt64? = nil,
        outputVolume: Double? = nil,
        isOutputMuted: Bool = false,
        uptime: TimeInterval = 0)
    {
        self.cpuUsage = cpuUsage
        self.cpuUser = cpuUser
        self.cpuSystem = cpuSystem
        self.memoryUsedBytes = memoryUsedBytes
        self.memoryTotalBytes = memoryTotalBytes
        self.memoryAppBytes = memoryAppBytes
        self.memoryWiredBytes = memoryWiredBytes
        self.memoryCompressedBytes = memoryCompressedBytes
        self.memoryPressure = memoryPressure
        self.swapUsedBytes = swapUsedBytes
        self.temperature = temperature
        self.averageTemperature = averageTemperature
        self.batteryTemperature = batteryTemperature
        self.thermalState = thermalState
        self.gpuUsage = gpuUsage
        self.networkDownRate = networkDownRate
        self.networkUpRate = networkUpRate
        self.battery = battery
        self.diskTotalBytes = diskTotalBytes
        self.diskAvailableBytes = diskAvailableBytes
        self.outputVolume = outputVolume
        self.isOutputMuted = isOutputMuted
        self.uptime = uptime
    }

    /// Share of the startup disk in use, `0...100`.
    public var diskUsage: Double? {
        guard let total = self.diskTotalBytes, let available = self.diskAvailableBytes, total > 0 else { return nil }
        return min(100, max(0, Double(total - min(total, available)) / Double(total) * 100))
    }

    public var diskLevel: DockUsageLevel {
        guard let usage = self.diskUsage else { return .normal }
        return DockUsageLevel(percentLeft: 100 - usage)
    }

    /// Memory in use as a share of installed memory, `0...100`.
    public var memoryUsage: Double? {
        guard let used = self.memoryUsedBytes, self.memoryTotalBytes > 0 else { return nil }
        return min(100, Double(used) / Double(self.memoryTotalBytes) * 100)
    }

    /// CPU or memory use above this share turns its gauge from blue to red.
    public static let highUsageThreshold: Double = 75

    public var cpuLevel: DockUsageLevel {
        (self.cpuUsage ?? 0) > Self.highUsageThreshold ? .critical : .normal
    }

    /// Red above the usage threshold, and whenever the kernel reports critical memory pressure.
    public var memoryLevel: DockUsageLevel {
        if (self.memoryUsage ?? 0) > Self.highUsageThreshold || self.memoryPressure == .critical {
            return .critical
        }
        return .normal
    }

    /// Red once the chip is hot enough to start slowing itself down, or when macOS already reports
    /// that heat is limiting performance.
    public var temperatureLevel: DockUsageLevel {
        if (self.temperature ?? 0) >= Self.throttlingTemperature
            || self.thermalState == .serious || self.thermalState == .critical
        {
            return .critical
        }
        return .normal
    }

    /// Die temperature at which Apple silicon in a fanless MacBook Air begins to throttle.
    ///
    /// Apple publishes no figure. Stress tests of fanless M-series Airs show the chip climbing past
    /// 100°C, peaking near 110°C, then settling around 100°C once it has cut its clock speed; user
    /// reports put the onset of throttling at 90–100°C. 95°C marks the start of that band, so the
    /// gauge turns red as throttling begins rather than after performance has already dropped.
    public static let throttlingTemperature: Double = 95

    /// Where a temperature falls on the panel's meter: 30°C reads empty, 110°C full.
    public static func temperatureFraction(_ celsius: Double) -> Double {
        min(1, max(0, (celsius - 30) / 80))
    }
}

public enum SystemTemperatureUnit: String, Equatable, Sendable {
    case celsius
    case fahrenheit

    /// The unit chosen in System Settings > Language & Region, else the locale's convention.
    public static func current(
        defaults: UserDefaults = .standard,
        locale: Locale = .current)
        -> SystemTemperatureUnit
    {
        switch defaults.string(forKey: "AppleTemperatureUnit") {
        case "Celsius": return .celsius
        case "Fahrenheit": return .fahrenheit
        default: return locale.measurementSystem == .us ? .fahrenheit : .celsius
        }
    }

    public func value(fromCelsius celsius: Double) -> Double {
        switch self {
        case .celsius: celsius
        case .fahrenheit: celsius * 9 / 5 + 32
        }
    }

    public var symbol: String {
        switch self {
        case .celsius: "°C"
        case .fahrenheit: "°F"
        }
    }
}

public enum SystemStatsFormatting {
    public static func gigabytes(_ bytes: UInt64) -> String {
        let value = Double(bytes) / 1_073_741_824
        return value >= 10 ? String(format: "%.0f GB", value) : String(format: "%.1f GB", value)
    }

    /// A transfer rate as a short number and unit: `("1.2", "MB/s")`.
    public static func rateParts(_ bytesPerSecond: Double) -> (value: String, unit: String) {
        let rate = max(0, bytesPerSecond.isFinite ? bytesPerSecond : 0)
        let units = ["KB/s", "MB/s", "GB/s"]
        var scaled = rate / 1024
        var index = 0
        while scaled >= 999.5, index < units.count - 1 {
            scaled /= 1024
            index += 1
        }
        // Whole kilobytes; one decimal for megabytes and up until the number reaches two digits.
        let value = index == 0 || scaled >= 9.95 ? String(format: "%.0f", scaled) : String(format: "%.1f", scaled)
        return (value, units[index])
    }

    public static func rate(_ bytesPerSecond: Double) -> String {
        let parts = self.rateParts(bytesPerSecond)
        return "\(parts.value) \(parts.unit)"
    }

    /// `3:20` for 200 minutes.
    public static func duration(minutes: Int) -> String {
        "\(minutes / 60):" + String(format: "%02d", minutes % 60)
    }

    public static func uptime(_ seconds: TimeInterval) -> String {
        let minutes = Int(seconds) / 60
        let hours = minutes / 60
        let days = hours / 24
        if days > 0 { return "\(days)d \(hours % 24)h" }
        if hours > 0 { return "\(hours)h \(minutes % 60)m" }
        return "\(minutes)m"
    }

    public static func batteryStatus(_ battery: SystemBatteryStatus) -> String {
        if battery.isCharging {
            return battery.minutesRemaining.map { "\(Self.duration(minutes: $0)) to full" } ?? "Charging"
        }
        if battery.isPluggedIn {
            return battery.percent >= 99.5 ? "Charged" : "Plugged in"
        }
        return battery.minutesRemaining.map { "\(Self.duration(minutes: $0)) left" } ?? "On battery"
    }

    public static func temperature(_ celsius: Double, unit: SystemTemperatureUnit) -> String {
        "\(Int(unit.value(fromCelsius: celsius).rounded()))\(unit.symbol)"
    }

    /// Detail lines for the click-through menu, tooltip, and accessibility value.
    public static func detailLines(
        for snapshot: SystemStatsSnapshot,
        unit: SystemTemperatureUnit = .current())
        -> [String]
    {
        var lines: [String] = []

        if let cpu = snapshot.cpuUsage {
            var line = "CPU: \(Int(cpu.rounded()))%"
            if let user = snapshot.cpuUser, let system = snapshot.cpuSystem {
                line += " (user \(Int(user.rounded()))%, system \(Int(system.rounded()))%)"
            }
            lines.append(line)
        } else {
            lines.append("CPU: measuring…")
        }

        if let used = snapshot.memoryUsedBytes, let usage = snapshot.memoryUsage {
            lines.append(
                "Memory: \(Self.gigabytes(used)) of \(Self.gigabytes(snapshot.memoryTotalBytes)) "
                    + "(\(Int(usage.rounded()))%)")
            let parts = [
                snapshot.memoryAppBytes.map { "apps \(Self.gigabytes($0))" },
                snapshot.memoryWiredBytes.map { "wired \(Self.gigabytes($0))" },
                snapshot.memoryCompressedBytes.map { "compressed \(Self.gigabytes($0))" },
            ].compactMap(\.self)
            if !parts.isEmpty {
                lines.append("  " + parts.joined(separator: ", "))
            }
            let pressure = switch snapshot.memoryPressure {
            case .normal: "normal"
            case .warning: "elevated"
            case .critical: "critical"
            }
            lines.append("  Pressure: \(pressure)")
        } else {
            lines.append("Memory: unavailable")
        }

        if let hottest = snapshot.temperature {
            var line = "Temperature: \(Self.temperature(hottest, unit: unit)) hottest"
            if let average = snapshot.averageTemperature {
                line += ", \(Self.temperature(average, unit: unit)) average"
            }
            lines.append(line)
            if let battery = snapshot.batteryTemperature {
                lines.append("  Battery: \(Self.temperature(battery, unit: unit))")
            }
        } else {
            lines.append("Temperature: unavailable")
        }
        let thermal = switch snapshot.thermalState {
        case .nominal: "nominal"
        case .fair: "fair"
        case .serious: "serious"
        case .critical: "critical"
        @unknown default: "unknown"
        }
        lines.append("  Thermal state: \(thermal)")

        if let gpu = snapshot.gpuUsage {
            lines.append("GPU: \(Int(gpu.rounded()))%")
        }
        if let down = snapshot.networkDownRate, let up = snapshot.networkUpRate {
            lines.append("Network: \(Self.rate(down)) down, \(Self.rate(up)) up")
        }
        if let battery = snapshot.battery {
            lines.append("Battery: \(Int(battery.percent.rounded()))% (\(Self.batteryStatus(battery)))")
        }
        if let total = snapshot.diskTotalBytes, let available = snapshot.diskAvailableBytes {
            lines.append("Disk: \(Self.gigabytes(available)) free of \(Self.gigabytes(total))")
        }
        return lines
    }
}
