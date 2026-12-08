import AppKit
import Foundation
import Testing
@testable import TokenBarDock

/// The CPU temperature comes from an undocumented macOS interface, so a fresh install leaves it off.
struct TemperatureSwitchTests {
    private static func makeDefaults() throws -> (UserDefaults, String) {
        let suiteName = "TemperatureSwitchTests.\(UUID().uuidString)"
        return try (#require(UserDefaults(suiteName: suiteName)), suiteName)
    }

    @Test
    func `a fresh install starts with the temperature off and keeps it off`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }

        #expect(!DockPanelPreferences().showsTemperature)
        DockPanelPreferences.recordWidgetChoices(in: defaults)
        // The first launch of the panels leaves this behind, which must not make the install look older.
        DockAccessibilityRecord().save(to: defaults)

        let loaded = DockPanelPreferences.load(from: defaults)
        #expect(!loaded.showsTemperature)
        #expect(loaded.widgetOrder == DockWidgetKind.defaultOrder)
        #expect(loaded.hiddenWidgets == [.temperature, .worldClock])
    }

    @Test
    func `an earlier install that never changed a widget keeps the temperature`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        DockAccessibilityRecord().save(to: defaults)

        #expect(DockPanelPreferences.load(from: defaults).showsTemperature)
        DockPanelPreferences.recordWidgetChoices(in: defaults)
        let loaded = DockPanelPreferences.load(from: defaults)
        #expect(loaded.showsTemperature)
        #expect(loaded.hiddenWidgets == [.worldClock])
    }

    @Test
    func `an install from before the Accessibility record keeps the temperature too`() throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        // The first builds saved only this, when they asked for Accessibility at their first launch.
        defaults.set(true, forKey: DockAccessibilityRecord.hasAskedKey)

        DockPanelPreferences.recordWidgetChoices(in: defaults)

        #expect(DockPanelPreferences.load(from: defaults).showsTemperature)
    }

    @Test(arguments: [true, false])
    func `saved widget choices are left as they are`(showsTemperature: Bool) throws {
        let (defaults, suiteName) = try Self.makeDefaults()
        defer { defaults.removePersistentDomain(forName: suiteName) }
        var saved = DockPanelPreferences()
        saved.showsTemperature = showsTemperature
        saved.widgetOrder = DockWidgetKind.defaultOrder.reversed()
        saved.save(to: defaults)

        DockPanelPreferences.recordWidgetChoices(in: defaults)

        #expect(DockPanelPreferences.load(from: defaults) == saved)
    }

    @Test
    func `the switch is the temperature widget's own`() {
        var preferences = DockPanelPreferences()
        preferences.showsTemperature = true
        #expect(preferences.enabledWidgets.contains(.temperature))
        preferences.showsTemperature = false
        #expect(preferences.hiddenWidgets.contains(.temperature))
        let enabled = preferences.enabledWidgets
        #expect(!SystemStatsSources.needed(enabled: enabled, visible: enabled).contains(.temperature))
    }

    @Test(arguments: [true, false])
    @MainActor
    func `the widget menu's full reading touches the sensors only while on`(readsTemperature: Bool) async {
        let reads = ThermalReads()
        let monitor = SystemStatsMonitor(reader: SystemStatsReader(sensors: reads.sensors))
        monitor.readsTemperature = readsTemperature

        // A full reading is followed by a second one, which gives the rates a baseline.
        var snapshots: [SystemStatsSnapshot] = []
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            monitor.sampleForMenu { snapshot in
                snapshots.append(snapshot)
                if snapshots.count == 2 { continuation.resume() }
            }
        }

        #expect(reads.count == (readsTemperature ? 2 : 0))
        #expect(snapshots.allSatisfy { $0.sampledSources.contains(.temperature) == readsTemperature })
    }

    @Test
    @MainActor
    func `the widget menu has no temperature row while off`() {
        let snapshot = SystemStatsSnapshot(sampledSources: SystemStatsSources.all.subtracting(.temperature))
        func titles(showsTemperature: Bool) -> [String] {
            SystemStatsMenu.make(snapshot: snapshot, processes: [], showsTemperature: showsTemperature)
                .items
                .map(\.title)
        }
        let label = DockWidgetText.catalog["dock_widget_menu_temperature"] ?? ""

        #expect(!label.isEmpty)
        #expect(titles(showsTemperature: true).contains { $0.hasPrefix(label) })
        #expect(!titles(showsTemperature: false).contains { $0.hasPrefix(label) })
    }
}

private final class ThermalReads: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        self.lock.withLock { self.value }
    }

    var sensors: SystemStatsReader.Sensors {
        SystemStatsReader.Sensors(
            cpuTicks: { SystemStatsReader.CPUTicks(user: 0, system: 0, idle: 0, nice: 0) },
            memory: { (app: 1, wired: 1, compressed: 1) },
            memoryPressure: { .normal },
            swapUsed: { 0 },
            thermal: {
                self.lock.withLock { self.value += 1 }
                return ThermalSensors.Reading(hottestDie: 50)
            },
            thermalState: { .nominal },
            gpu: { 10 },
            network: { [] },
            battery: { nil },
            disk: { (total: 2, available: 1) },
            volume: { (volume: 0.5, isMuted: false) },
            uptime: { 1000 })
    }
}
