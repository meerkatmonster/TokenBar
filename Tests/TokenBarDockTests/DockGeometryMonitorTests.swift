import CoreGraphics
import Foundation
import Testing
@testable import TokenBarDock

@MainActor
struct DockGeometryMonitorTests {
    /// Thread-safe record of the reads a fake Dock answered.
    private final class ReadLog: @unchecked Sendable {
        private let lock = NSLock()
        private var reads: [Bool] = []
        var bar = CGRect(x: 100, y: 5, width: 800, height: 72)

        func record(onMainThread: Bool) -> CGRect {
            self.lock.withLock {
                self.reads.append(onMainThread)
                return self.bar
            }
        }

        var count: Int {
            self.lock.withLock { self.reads.count }
        }

        var anyOnMainThread: Bool {
            self.lock.withLock { self.reads.contains(true) }
        }

        func setBar(_ bar: CGRect) {
            self.lock.withLock { self.bar = bar }
        }
    }

    private static func makeMonitor(log: ReadLog, gate: DispatchSemaphore? = nil) -> DockGeometryMonitor {
        DockGeometryMonitor(
            read: {
                gate?.wait()
                return DockGeometryMonitor.Reading(
                    topLeftBar: log.record(onMainThread: Thread.isMainThread),
                    preferences: DockPreferences())
            },
            resolve: { reading in
                DockGeometry(
                    screenFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                    visibleFrame: CGRect(x: 0, y: 80, width: 1000, height: 695),
                    preferences: reading.preferences,
                    dockBarFrame: reading.topLeftBar)
            })
    }

    private static func waitUntil(_ condition: @MainActor () -> Bool) async {
        for _ in 0..<400 where !condition() {
            try? await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test
    func `the Dock is read off the main thread and delivered on the main actor`() async {
        let log = ReadLog()
        let monitor = Self.makeMonitor(log: log)
        var deliveries = 0
        let token = monitor.addObserver {
            MainActor.preconditionIsolated()
            deliveries += 1
        }
        defer { monitor.removeObserver(token) }

        await Self.waitUntil { deliveries > 0 }
        #expect(deliveries == 1)
        #expect(log.count >= 1)
        #expect(!log.anyOnMainThread)
        #expect(monitor.geometry?.dockBarFrame == log.bar)
    }

    @Test
    func `two panels share one reader and one poll`() async {
        let log = ReadLog()
        let gate = DispatchSemaphore(value: 0)
        let monitor = Self.makeMonitor(log: log, gate: gate)
        var first = 0
        var second = 0
        let firstToken = monitor.addObserver { first += 1 }
        // Joining while the first read is still in flight queues one follow-up read, not a second reader.
        let secondToken = monitor.addObserver { second += 1 }
        defer {
            monitor.removeObserver(firstToken)
            monitor.removeObserver(secondToken)
        }
        gate.signal()
        gate.signal()

        await Self.waitUntil { log.count == 2 && first == 1 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(log.count == 2)
        #expect(first == 1)
        #expect(second == 1)
    }

    @Test
    func `refresh requests during a slow read fold into one more read`() async {
        let log = ReadLog()
        let gate = DispatchSemaphore(value: 0)
        let monitor = Self.makeMonitor(log: log, gate: gate)
        let token = monitor.addObserver {}
        defer { monitor.removeObserver(token) }
        for _ in 0..<5 {
            monitor.refresh()
        }
        gate.signal()
        gate.signal()
        await Self.waitUntil { log.count == 2 }
        try? await Task.sleep(for: .milliseconds(50))
        #expect(log.count == 2)
    }

    @Test
    func `observers hear about changes, not about every read`() async {
        let log = ReadLog()
        let monitor = Self.makeMonitor(log: log)
        var deliveries = 0
        let token = monitor.addObserver { deliveries += 1 }
        defer { monitor.removeObserver(token) }
        await Self.waitUntil { deliveries == 1 }

        monitor.refresh()
        await Self.waitUntil { log.count == 2 }
        try? await Task.sleep(for: .milliseconds(20))
        #expect(deliveries == 1)

        log.setBar(CGRect(x: 60, y: 5, width: 880, height: 72))
        monitor.refresh()
        await Self.waitUntil { deliveries == 2 }
        #expect(deliveries == 2)
        #expect(monitor.geometry?.dockBarFrame?.width == 880)
    }

    @Test
    func `watching stops with the last observer`() {
        let monitor = Self.makeMonitor(log: ReadLog())
        let first = monitor.addObserver {}
        let second = monitor.addObserver {}
        #expect(monitor.isWatching)
        monitor.removeObserver(first)
        #expect(monitor.isWatching)
        monitor.removeObserver(second)
        #expect(!monitor.isWatching)
    }
}
