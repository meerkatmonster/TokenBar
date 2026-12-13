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

/// The readers a sample runs. Each widget needs only some of them, so a strip that shows a clock reads none.
public struct SystemStatsSources: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let cpu = Self(rawValue: 1 << 0)
    public static let memory = Self(rawValue: 1 << 1)
    public static let temperature = Self(rawValue: 1 << 2)
    public static let gpu = Self(rawValue: 1 << 3)
    public static let network = Self(rawValue: 1 << 4)
    public static let battery = Self(rawValue: 1 << 5)
    public static let disk = Self(rawValue: 1 << 6)
    public static let volume = Self(rawValue: 1 << 7)

    public static let all: Self = [.cpu, .memory, .temperature, .gpu, .network, .battery, .disk, .volume]

    /// What one widget draws from. Calendars and clocks need no sensor.
    public init(for kind: DockWidgetKind) {
        self = switch kind {
        case .cpu: .cpu
        case .memory: .memory
        case .gpu: .gpu
        case .temperature: .temperature
        case .network: .network
        case .battery: .battery
        case .disk: .disk
        case .volume: .volume
        case .calendar, .clock, .worldClock: []
        }
    }

    /// The readers a strip needs: those of the widgets on screen, plus the battery while it is waiting for a
    /// place. The panel lays a battery out only once a reading has found one, and the strip drops widgets from
    /// the end of the priority list, so the battery is in line for a place when it is enabled and every enabled
    /// widget ranked above it is on screen. Reading it then lets a battery that was briefly unavailable, or not
    /// read yet, come back.
    public static func needed(enabled: [DockWidgetKind], visible: [DockWidgetKind]) -> Self {
        var sources = visible.reduce(into: Self()) { $0.formUnion(Self(for: $1)) }
        if let rank = enabled.firstIndex(of: .battery), enabled[..<rank].allSatisfy(visible.contains) {
            sources.insert(.battery)
        }
        return sources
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
    /// Highest sampled rates over the last 60 seconds of this uninterrupted run, in bytes per second.
    public var networkDownPeak: Double?
    public var networkUpPeak: Double?
    /// The interface counters for this direction stopped counting while traffic moved the other way, so the
    /// rate is unknown rather than zero. Some Wi-Fi drivers never count received bytes.
    public var isNetworkDownUnavailable: Bool
    public var isNetworkUpUnavailable: Bool
    public var battery: SystemBatteryStatus?
    public var diskTotalBytes: UInt64?
    public var diskAvailableBytes: UInt64?
    /// Output volume, `0...1`.
    public var outputVolume: Double?
    public var isOutputMuted: Bool
    public var uptime: TimeInterval
    /// The readers this sample ran. A reading outside them is not missing, just not taken.
    public var sampledSources: SystemStatsSources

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
        isNetworkDownUnavailable: Bool = false,
        isNetworkUpUnavailable: Bool = false,
        battery: SystemBatteryStatus? = nil,
        diskTotalBytes: UInt64? = nil,
        diskAvailableBytes: UInt64? = nil,
        outputVolume: Double? = nil,
        isOutputMuted: Bool = false,
        uptime: TimeInterval = 0,
        sampledSources: SystemStatsSources = .all)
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
        self.isNetworkDownUnavailable = isNetworkDownUnavailable
        self.isNetworkUpUnavailable = isNetworkUpUnavailable
        self.battery = battery
        self.diskTotalBytes = diskTotalBytes
        self.diskAvailableBytes = diskAvailableBytes
        self.outputVolume = outputVolume
        self.isOutputMuted = isOutputMuted
        self.uptime = uptime
        self.sampledSources = sampledSources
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

    /// Red above the usage threshold and at critical memory pressure; amber at warning pressure, when macOS has
    /// started compressing and swapping hard even though less memory may be in use.
    public var memoryLevel: DockUsageLevel {
        if (self.memoryUsage ?? 0) > Self.highUsageThreshold || self.memoryPressure == .critical {
            return .critical
        }
        return self.memoryPressure == .warning ? .low : .normal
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
    /// Memory sizes, in the binary units Activity Monitor uses.
    public static func gigabytes(_ bytes: UInt64) -> String {
        let value = Double(bytes) / 1_073_741_824
        return value >= 10 ? String(format: "%.0f GB", value) : String(format: "%.1f GB", value)
    }

    /// Disk sizes, in the decimal units Finder and About This Mac use, so the same drive reads the same here.
    public static func diskSize(_ bytes: UInt64) -> String {
        let gigabytes = Double(bytes) / 1_000_000_000
        // Rounded first, so 999.6 GB reads "1.0 TB" rather than "1000 GB".
        if gigabytes.rounded() >= 1000 {
            let terabytes = gigabytes / 1000
            return terabytes >= 9.95 ? String(format: "%.0f TB", terabytes) : String(format: "%.1f TB", terabytes)
        }
        return gigabytes >= 9.95 ? String(format: "%.0f GB", gigabytes) : String(format: "%.1f GB", gigabytes)
    }

    /// One direction of network traffic: a rate, "unavailable", or nil while the first interval is measured.
    public static func networkRate(_ rate: Double?, unavailable: Bool) -> String? {
        if let rate { return self.rate(rate) }
        return unavailable ? DockWidgetText.string("dock_widget_strip_unavailable") : nil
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

    /// How a duration is written. The strip and the usage panel draw ``compact`` (`2h 14m`); menus, hover text and
    /// VoiceOver use ``words`` (`2 hr 14 min`), so nothing reads like a clock time.
    public enum DurationStyle: Sendable {
        case compact
        case words
    }

    /// `5h 12m`, `52m`, `3d 4h`; or in words `5 hr 12 min`, `52 min`, `3 days 4 hr`. Two units at most.
    public static func duration(minutes: Int, style: DurationStyle) -> String {
        let minutes = max(0, minutes)
        let hours = minutes / 60
        let days = hours / 24
        switch style {
        case .compact:
            if days > 0 { return hours % 24 > 0 ? "\(days)d \(hours % 24)h" : "\(days)d" }
            if hours > 0 { return minutes % 60 > 0 ? "\(hours)h \(minutes % 60)m" : "\(hours)h" }
            return "\(minutes)m"
        case .words:
            func pair(_ large: String, _ small: String?) -> String {
                small.map { DockAgentsText.format("dock_agents_hours_minutes", large, $0) } ?? large
            }
            if days > 0 {
                return pair(
                    DockAgentsText.plural("dock_agents_days", count: days),
                    hours % 24 > 0 ? DockAgentsText.plural("dock_agents_hours", count: hours % 24) : nil)
            }
            if hours > 0 {
                return pair(
                    DockAgentsText.plural("dock_agents_hours", count: hours),
                    minutes % 60 > 0 ? DockAgentsText.plural("dock_agents_minutes", count: minutes % 60) : nil)
            }
            return DockAgentsText.plural("dock_agents_minutes", count: minutes)
        }
    }

    /// Time since startup, in words: `3 days 4 hr`.
    public static func uptime(_ seconds: TimeInterval) -> String {
        self.duration(minutes: Int(max(0, seconds)) / 60, style: .words)
    }

    /// What the battery is doing: `5h 12m left` on the strip, `5 hr 12 min left` in words.
    public static func batteryStatus(_ battery: SystemBatteryStatus, style: DurationStyle = .words) -> String {
        if battery.isCharging {
            return battery.minutesRemaining.map {
                DockWidgetText.format("dock_widget_strip_time_to_full", self.duration(minutes: $0, style: style))
            } ?? DockWidgetText.string("dock_widget_strip_charging")
        }
        if battery.isPluggedIn {
            return DockWidgetText.string(
                battery.percent >= 99.5 ? "dock_widget_strip_charged" : "dock_widget_strip_plugged_in")
        }
        return battery.minutesRemaining.map {
            DockWidgetText.format("dock_widget_strip_time_left", self.duration(minutes: $0, style: style))
        } ?? DockWidgetText.string("dock_widget_strip_on_battery")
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
        if let network = Self.networkDescription(snapshot) {
            lines.append("Network: \(network)")
        }
        if let battery = snapshot.battery {
            lines.append("Battery: \(Int(battery.percent.rounded()))% (\(Self.batteryStatus(battery)))")
        }
        if let total = snapshot.diskTotalBytes, let available = snapshot.diskAvailableBytes {
            lines.append("Disk: \(Self.diskSize(available)) free of \(Self.diskSize(total))")
        }
        return lines
    }

    /// "1.2 MB/s down, 61 KB/s up", with "unavailable" for a direction whose counter is stuck. Nil until both
    /// directions have a reading or are known to be unavailable.
    public static func networkDescription(_ snapshot: SystemStatsSnapshot) -> String? {
        guard let down = self.networkRate(snapshot.networkDownRate, unavailable: snapshot.isNetworkDownUnavailable),
              let up = self.networkRate(snapshot.networkUpRate, unavailable: snapshot.isNetworkUpUnavailable)
        else { return nil }
        return DockWidgetText.format("dock_widget_strip_network_rates", down, up)
    }
}
