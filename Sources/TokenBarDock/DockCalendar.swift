import EventKit
import Foundation

/// One calendar event, reduced to what the calendar widget shows.
public struct DockCalendarEvent: Equatable, Sendable {
    public var title: String
    public var start: Date
    public var end: Date
    public var isAllDay: Bool

    public init(title: String, start: Date, end: Date, isAllDay: Bool = false) {
        self.title = title
        self.start = start
        self.end = end
        self.isAllDay = isAllDay
    }
}

public enum DockCalendarAccess: Equatable, Sendable {
    /// The user has not been asked yet.
    case notDetermined
    case granted
    /// The user declined, or a policy forbids access.
    case denied
    /// This build cannot ask (it carries no calendar usage description).
    case unavailable
}

/// What the calendar widget draws: access state and the events still ahead.
public struct DockCalendarSnapshot: Equatable, Sendable {
    public var access: DockCalendarAccess
    /// Events that have not ended yet, soonest first, through the end of tomorrow.
    public var events: [DockCalendarEvent]

    public init(access: DockCalendarAccess = .notDetermined, events: [DockCalendarEvent] = []) {
        self.access = access
        self.events = events
    }

    /// The event to feature: one in progress, else the next to start. Timed events win over all-day
    /// ones, which describe the day rather than a moment in it.
    public func nextEvent(now: Date = Date()) -> DockCalendarEvent? {
        let upcoming = self.events.filter { $0.end > now }
        return upcoming.first { !$0.isAllDay } ?? upcoming.first
    }

    /// Timed events still to come today, for the "N more" count.
    public func remainingTodayCount(now: Date = Date(), calendar: Calendar = .current) -> Int {
        self.events.count { !$0.isAllDay && $0.end > now && calendar.isDate($0.start, inSameDayAs: now) }
    }
}

public enum DockCalendarFormatting {
    /// Short caption above the event title: `NOW`, `UP NEXT`, `TOMORROW`.
    public static func caption(for event: DockCalendarEvent, now: Date = Date(), calendar: Calendar = .current)
        -> String
    {
        if event.isAllDay {
            return calendar.isDate(event.start, inSameDayAs: now) || event.start < now ? "TODAY" : "TOMORROW"
        }
        if event.start <= now {
            return "NOW"
        }
        return calendar.isDate(event.start, inSameDayAs: now) ? "UP NEXT" : "TOMORROW"
    }

    /// `11:00 – 11:45 AM`, or `All day`. The day period is written once when both times share it.
    public static func timeRange(for event: DockCalendarEvent, locale: Locale = .current, timeZone: TimeZone = .current)
        -> String
    {
        guard !event.isAllDay else { return "All day" }
        let formatter = DateIntervalFormatter()
        formatter.locale = locale
        formatter.timeZone = timeZone
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: event.start, to: event.end)
    }
}

/// Watches the user's calendars and publishes the events still ahead.
@MainActor
public final class DockCalendarMonitor {
    public private(set) var snapshot = DockCalendarSnapshot()
    public var onUpdate: ((DockCalendarSnapshot) -> Void)?

    private let store = EKEventStore()
    private var changeObserver: NSObjectProtocol?
    private var timer: Timer?

    /// macOS terminates an app that asks for calendar access without declaring why.
    private static let usageDescriptionKey = "NSCalendarsFullAccessUsageDescription"
    private static let refreshInterval: TimeInterval = 60

    public init() {}

    public var isRunning: Bool {
        self.timer != nil
    }

    public func start() {
        guard self.timer == nil else { return }
        self.changeObserver = NotificationCenter.default.addObserver(
            forName: .EKEventStoreChanged,
            object: self.store,
            queue: .main)
        { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
        // Events also age out as time passes, with no notification.
        let timer = Timer(timeInterval: Self.refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.refresh()
            }
        }
        timer.tolerance = 10
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
        self.refresh()
    }

    public func stop() {
        self.timer?.invalidate()
        self.timer = nil
        if let changeObserver {
            NotificationCenter.default.removeObserver(changeObserver)
        }
        self.changeObserver = nil
    }

    /// Shows the system's calendar permission prompt if the user has not answered it yet.
    public func requestAccess() {
        guard Self.currentAccess() == .notDetermined else {
            self.refresh()
            return
        }
        self.store.requestFullAccessToEvents { [weak self] _, _ in
            Task { @MainActor [weak self] in
                self?.refresh()
            }
        }
    }

    public func refresh() {
        let access = Self.currentAccess()
        var events: [DockCalendarEvent] = []
        if access == .granted {
            let now = Date()
            let calendar = Calendar.current
            let startOfToday = calendar.startOfDay(for: now)
            let endOfTomorrow = calendar.date(byAdding: .day, value: 2, to: startOfToday) ?? now.addingTimeInterval(172_800)
            let predicate = self.store.predicateForEvents(withStart: startOfToday, end: endOfTomorrow, calendars: nil)
            events = self.store.events(matching: predicate)
                .filter { $0.endDate > now && $0.status != .canceled }
                .sorted { $0.startDate < $1.startDate }
                .map { event in
                    DockCalendarEvent(
                        title: event.title?.trimmingCharacters(in: .whitespacesAndNewlines).nonEmpty ?? "Untitled event",
                        start: event.startDate,
                        end: event.endDate,
                        isAllDay: event.isAllDay)
                }
        }
        let updated = DockCalendarSnapshot(access: access, events: events)
        guard updated != self.snapshot else { return }
        self.snapshot = updated
        self.onUpdate?(updated)
    }

    static func currentAccess(bundle: Bundle = .main) -> DockCalendarAccess {
        guard bundle.object(forInfoDictionaryKey: self.usageDescriptionKey) != nil else { return .unavailable }
        switch EKEventStore.authorizationStatus(for: .event) {
        case .fullAccess: return .granted
        case .notDetermined: return .notDetermined
        case .denied, .restricted, .writeOnly: return .denied
        @unknown default: return .denied
        }
    }
}

extension String {
    fileprivate var nonEmpty: String? {
        self.isEmpty ? nil : self
    }
}
