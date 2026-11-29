import Darwin
import Foundation
import Testing
@testable import TokenBarDock

struct SystemStatsTests {
    private static func ticks(user: UInt64, system: UInt64, idle: UInt64, nice: UInt64 = 0)
        -> SystemStatsReader.CPUTicks
    {
        SystemStatsReader.CPUTicks(user: user, system: system, idle: idle, nice: nice)
    }

    @Test
    func `CPU usage is the busy share of the ticks between two samples`() throws {
        let usage = try #require(SystemStatsReader.usage(
            from: Self.ticks(user: 1000, system: 500, idle: 8000),
            to: Self.ticks(user: 1300, system: 600, idle: 8600)))
        #expect(usage.total == 40)
        #expect(usage.user == 30)
        #expect(usage.system == 10)
    }

    @Test
    func `niced work counts as user CPU`() throws {
        let usage = try #require(SystemStatsReader.usage(
            from: Self.ticks(user: 0, system: 0, idle: 0, nice: 0),
            to: Self.ticks(user: 100, system: 0, idle: 700, nice: 200)))
        #expect(usage.total == 30)
        #expect(usage.user == 30)
    }

    @Test
    func `a wrapped or idle tick counter yields no reading instead of a wrong one`() {
        #expect(SystemStatsReader.usage(
            from: Self.ticks(user: 4_000_000_000, system: 10, idle: 10),
            to: Self.ticks(user: 5, system: 20, idle: 20)) == nil)
        let same = Self.ticks(user: 10, system: 10, idle: 10)
        #expect(SystemStatsReader.usage(from: same, to: same) == nil)
    }

    @Test
    func `memory usage is the used share of installed memory`() {
        let gigabyte: UInt64 = 1_073_741_824
        let snapshot = SystemStatsSnapshot(memoryUsedBytes: 18 * gigabyte, memoryTotalBytes: 24 * gigabyte)
        #expect(snapshot.memoryUsage == 75)
        #expect(SystemStatsSnapshot(memoryUsedBytes: gigabyte, memoryTotalBytes: 0).memoryUsage == nil)
        #expect(SystemStatsSnapshot(memoryTotalBytes: gigabyte).memoryUsage == nil)
    }

    @Test
    func `CPU turns red above three quarters busy`() {
        #expect(SystemStatsSnapshot(cpuUsage: 40).cpuLevel == .normal)
        #expect(SystemStatsSnapshot(cpuUsage: 75).cpuLevel == .normal)
        #expect(SystemStatsSnapshot(cpuUsage: 75.5).cpuLevel == .critical)
        #expect(SystemStatsSnapshot().cpuLevel == .normal)
    }

    @Test
    func `memory turns red above three quarters full or under critical pressure and amber under warning pressure`() {
        let gigabyte: UInt64 = 1_073_741_824
        func snapshot(usedGigabytes: UInt64, pressure: SystemMemoryPressure = .normal) -> SystemStatsSnapshot {
            SystemStatsSnapshot(
                memoryUsedBytes: usedGigabytes * gigabyte,
                memoryTotalBytes: 24 * gigabyte,
                memoryPressure: pressure)
        }
        #expect(snapshot(usedGigabytes: 12).memoryLevel == .normal)
        #expect(snapshot(usedGigabytes: 18).memoryLevel == .normal) // exactly 75%
        #expect(snapshot(usedGigabytes: 19).memoryLevel == .critical)
        #expect(snapshot(usedGigabytes: 12, pressure: .critical).memoryLevel == .critical)
        // Warning pressure below the usage threshold is what "coloured by memory pressure" promises.
        #expect(snapshot(usedGigabytes: 12, pressure: .warning).memoryLevel == .low)
        #expect(snapshot(usedGigabytes: 19, pressure: .warning).memoryLevel == .critical)
        #expect(SystemMemoryPressure(kernelLevel: 2) == .warning)
        #expect(SystemMemoryPressure(kernelLevel: 99) == .normal)
    }

    @Test
    func `temperature turns red where a fanless M series Air starts to throttle`() {
        #expect(SystemStatsSnapshot.throttlingTemperature == 95)
        #expect(SystemStatsSnapshot(temperature: 62).temperatureLevel == .normal)
        #expect(SystemStatsSnapshot(temperature: 94.9).temperatureLevel == .normal)
        #expect(SystemStatsSnapshot(temperature: 95).temperatureLevel == .critical)
        #expect(SystemStatsSnapshot(temperature: 104).temperatureLevel == .critical)
        // macOS reporting that heat is limiting performance counts whatever the sensor says.
        #expect(SystemStatsSnapshot(temperature: 62, thermalState: .serious).temperatureLevel == .critical)
        #expect(SystemStatsSnapshot(temperature: 62, thermalState: .critical).temperatureLevel == .critical)
        #expect(SystemStatsSnapshot(temperature: 62, thermalState: .fair).temperatureLevel == .normal)
        #expect(SystemStatsSnapshot().temperatureLevel == .normal)
    }

    @Test
    func `the temperature meter spans 30 to 110 degrees Celsius`() {
        #expect(SystemStatsSnapshot.temperatureFraction(30) == 0)
        #expect(SystemStatsSnapshot.temperatureFraction(70) == 0.5)
        #expect(SystemStatsSnapshot.temperatureFraction(110) == 1)
        #expect(SystemStatsSnapshot.temperatureFraction(10) == 0)
        #expect(SystemStatsSnapshot.temperatureFraction(140) == 1)
    }

    @Test
    func `implausible sensor readings are discarded`() {
        #expect(ThermalSensors.isPlausible(48.5))
        #expect(!ThermalSensors.isPlausible(-21.4))
        #expect(!ThermalSensors.isPlausible(0))
        #expect(!ThermalSensors.isPlausible(250))
        #expect(!ThermalSensors.isPlausible(.nan))
    }

    @Test
    func `temperatures follow the unit chosen in System Settings`() throws {
        let suiteName = "SystemStatsTests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("Celsius", forKey: "AppleTemperatureUnit")
        #expect(SystemTemperatureUnit.current(defaults: defaults, locale: Locale(identifier: "en_US")) == .celsius)
        defaults.set("Fahrenheit", forKey: "AppleTemperatureUnit")
        #expect(SystemTemperatureUnit.current(defaults: defaults, locale: Locale(identifier: "de_DE"))
            == .fahrenheit)

        #expect(SystemTemperatureUnit.fahrenheit.value(fromCelsius: 100) == 212)
        #expect(SystemStatsFormatting.temperature(66.4, unit: .celsius) == "66°C")
        #expect(SystemStatsFormatting.temperature(66.4, unit: .fahrenheit) == "152°F")
    }

    @Test
    func `detail lines describe every reading`() {
        let gigabyte: UInt64 = 1_073_741_824
        let snapshot = SystemStatsSnapshot(
            cpuUsage: 65.6,
            cpuUser: 43.2,
            cpuSystem: 22.4,
            memoryUsedBytes: 19 * gigabyte,
            memoryTotalBytes: 24 * gigabyte,
            memoryAppBytes: 7 * gigabyte,
            memoryWiredBytes: 3 * gigabyte,
            memoryCompressedBytes: 9 * gigabyte,
            memoryPressure: .warning,
            temperature: 66.5,
            averageTemperature: 47.1,
            batteryTemperature: 30.2,
            thermalState: .fair)
        #expect(SystemStatsFormatting.detailLines(for: snapshot, unit: .celsius) == [
            "CPU: 66% (user 43%, system 22%)",
            "Memory: 19 GB of 24 GB (79%)",
            "  apps 7.0 GB, wired 3.0 GB, compressed 9.0 GB",
            "  Pressure: elevated",
            "Temperature: 67°C hottest, 47°C average",
            "  Battery: 30°C",
            "  Thermal state: fair",
        ])
    }

    @Test
    func `detail lines say so when readings are missing`() {
        #expect(SystemStatsFormatting.detailLines(for: SystemStatsSnapshot(), unit: .celsius) == [
            "CPU: measuring…",
            "Memory: unavailable",
            "Temperature: unavailable",
            "  Thermal state: nominal",
        ])
    }

    @Test
    func `the live reader returns believable numbers on this machine`() {
        let reader = SystemStatsReader()
        _ = reader.sample()
        let snapshot = reader.sample()
        #expect(snapshot.memoryTotalBytes > 0)
        if let memory = snapshot.memoryUsage {
            #expect((0...100).contains(memory))
        }
        if let cpu = snapshot.cpuUsage {
            #expect((0...100).contains(cpu))
        }
        if let temperature = snapshot.temperature {
            #expect(ThermalSensors.isPlausible(temperature))
        }
    }
}

struct SystemProcessSamplerTests {
    @Test
    func `ps output parses into IDs, names, CPU, and memory`() {
        // `ucomm` pads names to 16 characters and the kernel truncates longer ones.
        let output = [
            "  812  98.6 2328224 swift-frontend  ",
            "  401  30.7  96336 WindowServer    ",
            "91234   7.2 221664 Wispr Flow Helpe",
            " 2210   4.0 216832 Google Chrome   ",
            "    7   0,5   1024 localized       ",
            "garbage line",
            "   98   1.0    100                 ",
            "  1.0   100 no-pid",
        ].joined(separator: "\n")
        #expect(SystemProcessSampler.parse(output) == [
            SystemProcessUsage(name: "swift-frontend", cpuPercent: 98.6, memoryBytes: 2_328_224 * 1024, pid: 812),
            SystemProcessUsage(name: "WindowServer", cpuPercent: 30.7, memoryBytes: 96336 * 1024, pid: 401),
            SystemProcessUsage(name: "Wispr Flow Helpe", cpuPercent: 7.2, memoryBytes: 221_664 * 1024, pid: 91234),
            SystemProcessUsage(name: "Google Chrome", cpuPercent: 4.0, memoryBytes: 216_832 * 1024, pid: 2210),
            SystemProcessUsage(name: "localized", cpuPercent: 0.5, memoryBytes: 1024 * 1024, pid: 7),
        ])
    }

    @Test
    func `the live process list parses`() {
        let processes = SystemProcessSampler.sample()
        #expect(!processes.isEmpty)
        #expect(processes.contains { $0.pid == getpid() })
        for process in processes {
            #expect(!process.name.isEmpty)
            #expect(process.name.count <= 16)
            #expect(process.name == process.name.trimmingCharacters(in: .whitespaces))
        }
    }

    @Test
    func `top lists show full executable names and resolve only the rows shown`() {
        let processes = [
            SystemProcessUsage(name: "Wispr Flow Helpe", cpuPercent: 50, memoryBytes: 100, pid: 11),
            SystemProcessUsage(name: "Google Chrome He", cpuPercent: 30, memoryBytes: 900, pid: 12),
            SystemProcessUsage(name: "root-daemon", cpuPercent: 20, memoryBytes: 800, pid: 13),
            SystemProcessUsage(name: "quiet", cpuPercent: 0.05, memoryBytes: 1, pid: 14),
            SystemProcessUsage(name: "hidden", cpuPercent: 0, memoryBytes: 0, pid: 15),
        ]
        let paths: [Int32: String] = [
            11: "Wispr Flow Helper (Renderer)",
            12: "Google Chrome Helper (GPU)",
            // 13: another user's process, whose path is unavailable.
            14: "quiet",
            15: "hidden",
        ]
        var asked: [Int32] = []
        let top = SystemProcessSampler.topLists(processes, limit: 3, minimumCPU: 0.1) { pid in
            asked.append(pid)
            return paths[pid]
        }
        #expect(top.cpu.map(\.name) == ["Wispr Flow Helper (Renderer)", "Google Chrome Helper (GPU)", "root-daemon"])
        #expect(top.memory.map(\.name) == ["Google Chrome Helper (GPU)", "root-daemon", "Wispr Flow Helper (Renderer)"])
        // Each shown process is looked up once; processes not shown are never looked up.
        #expect(asked.sorted() == [11, 12, 13])
    }

    @Test
    func `a reused process ID keeps the ps name`() {
        let process = SystemProcessUsage(name: "Wispr Flow Helpe", cpuPercent: 5, memoryBytes: 1, pid: 40)
        #expect(SystemProcessSampler.fullName(of: process) { _ in "Wispr Flow Helper" } == "Wispr Flow Helper")
        // The PID now belongs to a different program.
        #expect(SystemProcessSampler.fullName(of: process) { _ in "mdworker_shared" } == "Wispr Flow Helpe")
        #expect(SystemProcessSampler.fullName(of: process) { _ in nil } == "Wispr Flow Helpe")
    }

    @Test
    func `the executable name comes from the process's own path`() {
        let own = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().lastPathComponent
        #expect(SystemProcessSampler.executableName(pid: getpid()) == own)
        #expect(SystemProcessSampler.executableName(pid: 0) == nil)
        #expect(SystemProcessSampler.executableName(pid: -1) == nil)
    }

    @Test
    func `top lists rank by CPU and by memory independently`() {
        let processes = [
            SystemProcessUsage(name: "small-busy", cpuPercent: 90, memoryBytes: 10),
            SystemProcessUsage(name: "big-idle", cpuPercent: 1, memoryBytes: 900),
            SystemProcessUsage(name: "middling", cpuPercent: 40, memoryBytes: 400),
        ]
        #expect(SystemProcessSampler.topByCPU(processes, limit: 2).map(\.name) == ["small-busy", "middling"])
        #expect(SystemProcessSampler.topByMemory(processes, limit: 2).map(\.name) == ["big-idle", "middling"])
    }

    @Test
    func `the live sampler lists running processes`() {
        let processes = SystemProcessSampler.sample()
        #expect(processes.count > 5)
        #expect(processes.allSatisfy { !$0.name.isEmpty && $0.cpuPercent >= 0 })
    }

    @MainActor
    @Test
    func `the stats menu shows one row per reading and keeps the long lists in submenus`() throws {
        let snapshot = SystemStatsSnapshot(
            cpuUsage: 26,
            cpuUser: 18,
            cpuSystem: 8,
            memoryUsedBytes: 18 * 1_073_741_824,
            memoryTotalBytes: 24 * 1_073_741_824,
            temperature: 43)
        let menu = SystemStatsMenu.make(
            snapshot: snapshot,
            processes: [
                SystemProcessUsage(name: "Xcode", cpuPercent: 55.5, memoryBytes: 3 * 1_073_741_824),
                SystemProcessUsage(name: "idle-helper", cpuPercent: 0, memoryBytes: 200 * 1_048_576),
            ],
            unit: .celsius)
        // Rows separate the label from its right-aligned value with a tab.
        let titles = menu.items.map(\.title)
        #expect(titles.contains("CPU\t26%"))
        #expect(titles.contains("Memory\t18 GB of 24 GB (75%)"))
        #expect(titles.contains("Temperature\t43°C"))
        #expect(titles.last == "Open Activity Monitor")
        // Short enough to fit above the Dock on a laptop screen.
        #expect(menu.items.count <= 16)

        let byCPU = try #require(menu.items.first { $0.title == "Top Processes by CPU" }?.submenu)
        #expect(byCPU.items.map(\.title) == ["Xcode\t55.5%"])
        let byMemory = try #require(menu.items.first { $0.title == "Top Processes by Memory" }?.submenu)
        #expect(byMemory.items.map(\.title) == ["Xcode\t3.0 GB", "idle-helper\t200 MB"])
        let more = try #require(menu.items.first { $0.title == "More Readings" }?.submenu)
        #expect(more.items.map(\.title).contains("CPU user\t18%"))
    }
}

struct DockPanelPreferencesTests {
    private static func makeDefaults() throws -> (defaults: UserDefaults, suiteName: String) {
        let suiteName = "DockPanelPreferencesTests.\(UUID().uuidString)"
        return try (#require(UserDefaults(suiteName: suiteName)), suiteName)
    }

    @Test
    func `fresh defaults give the standard two panel setup`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = DockPanelPreferences.load(from: defaults)
        #expect(preferences == DockPanelPreferences())
        #expect(preferences.showsUsagePanel)
        #expect(preferences.showsSystemStatsPanel)
        #expect(preferences.usageWidthInTiles == 2)
        #expect(preferences.usagePlacement == .dockTrailing)
        #expect(preferences.systemStatsPlacement == .dockLeading)
    }

    @Test
    func `saved preferences load back unchanged`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let saved = DockPanelPreferences(
            showsUsagePanel: true,
            showsSystemStatsPanel: false,
            usageWidthInTiles: 4,
            usagePlacement: .free(fraction: 0.25),
            style: .dark,
            showsOverFullScreenApps: true,
            shrinksWhenCrowded: false,
            matchesDockSize: true)
        saved.save(to: defaults)
        #expect(DockPanelPreferences.load(from: defaults) == saved)
    }

    @Test
    func `capacity recording is on by default and its setting round trips`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(DockPanelPreferences().recordsCapacityHistory)
        #expect(DockPanelPreferences.load(from: defaults).recordsCapacityHistory)

        var preferences = DockPanelPreferences.load(from: defaults)
        preferences.recordsCapacityHistory = false
        preferences.save(to: defaults)
        #expect(defaults.object(forKey: "tokenBarDockRecordsCapacityHistory") as? Bool == false)
        #expect(DockPanelPreferences.load(from: defaults) == preferences)
        #expect(!DockPanelPreferences.load(from: defaults).recordsCapacityHistory)

        preferences.recordsCapacityHistory = true
        preferences.save(to: defaults)
        #expect(DockPanelPreferences.load(from: defaults).recordsCapacityHistory)
    }

    @Test
    func `out of range and unreadable stored values fall back safely`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set(40, forKey: "tokenBarDockUsageWidthInTiles")
        defaults.set("sideways", forKey: "tokenBarDockUsagePlacement")
        defaults.set("neon", forKey: "tokenBarDockStyle")
        let preferences = DockPanelPreferences.load(from: defaults)
        #expect(preferences.usageWidthInTiles == DockPanelConfiguration.widthRange.upperBound)
        #expect(preferences.usagePlacement == .dockTrailing)
        #expect(preferences.style == .glass)
    }

    @Test
    func `panels stay readable beside a small Dock unless asked to match it`() {
        #expect(DockPanelPreferences().usageConfiguration.minimumTileSize == 48)
        #expect(DockPanelPreferences().widgetConfiguration.minimumTileSize == 48)
        #expect(DockPanelPreferences(matchesDockSize: true).usageConfiguration.minimumTileSize == 0)
    }

    @Test
    func `two panels keep to their own ends of the Dock`() {
        let both = DockPanelPreferences()
        #expect(!both.usageConfiguration.allowsAlternateEnd)
        #expect(!both.widgetConfiguration.allowsAlternateEnd)
        #expect(both.widgetConfiguration.placement == .dockLeading)

        let usageOnly = DockPanelPreferences(showsSystemStatsPanel: false)
        #expect(usageOnly.usageConfiguration.allowsAlternateEnd)

        let flipped = DockPanelPreferences(usagePlacement: .dockLeading)
        #expect(flipped.widgetConfiguration.placement == .dockTrailing)
    }
}

struct MachHostPortTests {
    private static func sendRights(_ port: mach_port_t) -> mach_port_urefs_t {
        var references: mach_port_urefs_t = 0
        _ = mach_port_get_refs(mach_task_self_, port, MACH_PORT_RIGHT_SEND, &references)
        return references
    }

    @Test
    func `sampling does not take a new host port reference each time`() {
        let reader = SystemStatsReader()
        _ = reader.sample()
        _ = SystemStatsReader.readMemory()
        let before = Self.sendRights(MachHost.port)
        #expect(before > 0)
        for _ in 0..<20 {
            _ = reader.sample()
            _ = SystemStatsReader.readMemory()
            _ = CapacityRecorder.sampleNow()
        }
        #expect(Self.sendRights(MachHost.port) == before)
    }
}

struct ThermalSensorTests {
    @Test
    func `private IOKit symbols resolve only from the IOKit image`() {
        // Both exist in IOKit on every supported macOS; a public one checks the image test itself.
        #expect(IOKitSymbols.resolve("IOServiceGetMatchingServices") != nil)
        #expect(IOKitSymbols.resolve("IOHIDEventGetTypeID") != nil)
        // Reachable through IOKit's dependencies, but defined elsewhere.
        #expect(IOKitSymbols.resolve("CFRetain") == nil)
        #expect(IOKitSymbols.resolve("malloc") == nil)
        #expect(IOKitSymbols.resolve("TokenBarNoSuchFunction") == nil)
    }

    @Test
    func `sensor readings are believable or absent`() {
        let sensors = ThermalSensors()
        _ = sensors.read()
        let reading = sensors.read()
        for value in [reading.hottestDie, reading.averageDie, reading.battery].compactMap(\.self) {
            #expect(ThermalSensors.isPlausible(value))
        }
        if let hottest = reading.hottestDie, let average = reading.averageDie {
            #expect(average <= hottest)
        }
    }
}
