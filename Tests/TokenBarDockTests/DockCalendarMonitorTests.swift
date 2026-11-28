import Foundation
import Testing
@testable import TokenBarDock

@MainActor
struct DockCalendarMonitorTests {
    /// A calendar with fictitious events and a permission prompt the test answers by hand.
    @MainActor
    private final class FakeCalendar {
        var access = DockCalendarAccess.granted
        var events = [
            DockCalendarEvent(
                title: "Sample event",
                start: Date().addingTimeInterval(600),
                end: Date().addingTimeInterval(1200)),
        ]
        var pendingReply: (@Sendable () -> Void)?

        var source: DockCalendarSource {
            DockCalendarSource(
                access: { [unowned self] in self.access },
                events: { [unowned self] _ in self.events },
                requestAccess: { [unowned self] completion in self.pendingReply = completion },
                changeNotificationObject: nil)
        }
    }

    private static func settle() async {
        // The permission reply hops to the main actor through a Task.
        for _ in 0..<20 {
            await Task.yield()
        }
        try? await Task.sleep(for: .milliseconds(20))
    }

    @Test
    func `stopping clears the events and publishes the cleared snapshot`() {
        let calendar = FakeCalendar()
        let monitor = DockCalendarMonitor(source: calendar.source)
        var published: [DockCalendarSnapshot] = []
        monitor.onUpdate = { published.append($0) }

        monitor.start()
        #expect(monitor.snapshot.events.count == 1)

        monitor.stop()
        #expect(monitor.snapshot.events.isEmpty)
        #expect(published.last == DockCalendarSnapshot(access: .granted, events: []))
        #expect(!monitor.isRunning)
    }

    @Test
    func `a stopped monitor ignores refreshes`() {
        let calendar = FakeCalendar()
        let monitor = DockCalendarMonitor(source: calendar.source)
        monitor.refresh()
        #expect(monitor.snapshot.events.isEmpty)
    }

    @Test
    func `a permission reply after stop does not bring the events back`() async {
        let calendar = FakeCalendar()
        calendar.access = .notDetermined
        let monitor = DockCalendarMonitor(source: calendar.source)
        var published: [DockCalendarSnapshot] = []
        monitor.onUpdate = { published.append($0) }

        monitor.start()
        monitor.requestAccess()
        let reply = calendar.pendingReply
        #expect(reply != nil)
        monitor.stop()
        let countAfterStop = published.count

        calendar.access = .granted
        reply?()
        await Self.settle()
        #expect(monitor.snapshot.events.isEmpty)
        #expect(published.count == countAfterStop)
    }

    @Test
    func `a permission reply from an earlier run is ignored after a restart`() async {
        let calendar = FakeCalendar()
        calendar.access = .notDetermined
        let monitor = DockCalendarMonitor(source: calendar.source)

        monitor.start()
        monitor.requestAccess()
        let staleReply = calendar.pendingReply
        monitor.stop()
        monitor.start()

        calendar.access = .granted
        staleReply?()
        await Self.settle()
        #expect(monitor.snapshot.events.isEmpty)
    }

    @Test
    func `a permission reply while running loads the events`() async {
        let calendar = FakeCalendar()
        calendar.access = .notDetermined
        let monitor = DockCalendarMonitor(source: calendar.source)

        monitor.start()
        monitor.requestAccess()
        calendar.access = .granted
        calendar.pendingReply?()
        await Self.settle()
        #expect(monitor.snapshot.access == .granted)
        #expect(monitor.snapshot.events.count == 1)
        monitor.stop()
    }
}
