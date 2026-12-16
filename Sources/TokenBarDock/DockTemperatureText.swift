import Foundation

// MARK: - Localized text for the temperature history

/// The words the temperature history shows or speaks: the widget menu's rows and the strip's hover text. The
/// Settings pane uses the same keys.
///
/// Every string has a catalog key and its English text here. It is looked up in the app's tables through the lookup
/// installed with ``DockAgentsText/install(lookup:locale:)``; without one (tests, the demo) the English is used.
/// `TokenBarTemperatureTextTests` keeps the app's English table equal to ``catalog``. Durations reuse the agents
/// plurals ("12 min", "1 hr").
public enum DockTemperatureText {
    public static func string(_ key: String) -> String {
        DockAgentsText.localized(key) ?? self.catalog[key] ?? key
    }

    /// `key`'s format filled with `arguments`. They are all text, already formatted.
    static func format(_ key: String, _ arguments: String...) -> String {
        String(format: self.string(key), arguments: arguments)
    }

    public static let catalog: [String: String] = [
        // Settings → Dock
        "dock_temp_history_title": "Temperature History",
        "dock_temp_record_title": "Record temperature history",
        "dock_temp_record_subtitle": "Keeps each day's peak chip temperature and time spent hot on this Mac for up to "
            + "90 days. Turning this off keeps what is already stored.",
        "dock_temp_clear_confirm_title": "Clear temperature history?",
        "dock_temp_clear_confirm_message": "This deletes every daily temperature record Best Dock Energy has stored "
            + "on this Mac. This cannot be undone.",
        // Settings and the widget menu
        "dock_temp_throttle_note": "Fanless MacBook Airs slow down when hot.",
        "dock_temp_visible_note": "Recorded only while the temperature widget is on screen.",
        "dock_temp_off_note": "Temperature history is off.",
        // Widget menu
        "dock_temp_peak_today": "Peak today",
        "dock_temp_peak_at": "%1$@ at %2$@",
        "dock_temp_no_readings_today": "No readings yet",
        "dock_temp_no_readings_day": "No readings",
        "dock_temp_time_hot_today": "Time at %@ or hotter today",
        "dock_temp_time_hot": "Time at %@ or hotter",
        "dock_temp_today": "Today",
        "dock_temp_yesterday": "Yesterday",
        // Hover text and VoiceOver
        "dock_temp_hover_peak": "peak today %@",
    ]
}

// MARK: - Formatting

/// How recorded temperatures read. Times and dates follow the system's formats, like the strip's clock.
struct TemperatureFormatting {
    var unit: SystemTemperatureUnit
    var calendar: Calendar
    var locale: Locale = .autoupdatingCurrent

    func temperature(_ celsius: Double) -> String {
        SystemStatsFormatting.temperature(celsius, unit: self.unit)
    }

    /// "98°C at 2:05 PM". A time later than `now` (the clock was turned back since) is impossible, so it is left out.
    func peak(_ day: TemperatureDay, now: Date) -> String {
        let temperature = self.temperature(day.peak)
        guard day.at <= now else { return temperature }
        return DockTemperatureText.format("dock_temp_peak_at", temperature, self.time(day.at))
    }

    func time(_ date: Date) -> String {
        let formatter = self.formatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    /// "Today", "Yesterday", then "Mon, Nov 30".
    func dayName(_ date: Date, now: Date) -> String {
        if self.calendar.isDate(date, inSameDayAs: now) { return DockTemperatureText.string("dock_temp_today") }
        if let yesterday = self.calendar.date(byAdding: .day, value: -1, to: now),
           self.calendar.isDate(date, inSameDayAs: yesterday)
        {
            return DockTemperatureText.string("dock_temp_yesterday")
        }
        let formatter = self.formatter()
        formatter.setLocalizedDateFormatFromTemplate("EEEMMMd")
        return formatter.string(from: date)
    }

    /// "0 min", "<1 min", "12 min", "1 hr", "1 hr 5 min".
    static func duration(seconds: Double) -> String {
        let seconds = seconds.isFinite ? max(0, seconds) : 0
        if seconds > 0, seconds < 60 {
            return "<" + DockAgentsText.plural("dock_agents_minutes", count: 1)
        }
        let minutes = Int(seconds) / 60
        guard minutes >= 60 else { return DockAgentsText.plural("dock_agents_minutes", count: minutes) }
        let hours = DockAgentsText.plural("dock_agents_hours", count: minutes / 60)
        guard minutes % 60 != 0 else { return hours }
        return "\(hours) \(DockAgentsText.plural("dock_agents_minutes", count: minutes % 60))"
    }

    /// "peak today 98°C at 2:05 PM" for the hover text and VoiceOver; nil while off or before today's first reading.
    func hoverPeak(_ overview: TemperatureOverview?, now: Date) -> String? {
        guard let day = overview?.today(now: now, calendar: self.calendar) else { return nil }
        return DockTemperatureText.format("dock_temp_hover_peak", self.peak(day, now: now))
    }

    private func formatter() -> DateFormatter {
        let formatter = DateFormatter()
        formatter.calendar = self.calendar
        formatter.locale = self.locale
        formatter.timeZone = self.calendar.timeZone
        return formatter
    }
}

// MARK: - The gauge's peak marker

/// Where the temperature gauge marks today's peak on its ring.
enum TemperatureGaugeMarker {
    /// Below this scale (a Dock set very small with "Match Dock Size") the ring is too small for a second mark.
    static let minimumScale: CGFloat = 0.7

    /// The ring fraction to mark, or nil for no mark: recording off, no reading today, a record from another day,
    /// an impossible figure, or a gauge too small.
    static func fraction(overview: TemperatureOverview?, now: Date, calendar: Calendar, scale: CGFloat) -> Double? {
        guard scale >= self.minimumScale,
              let day = overview?.today(now: now, calendar: calendar),
              day.peak.isFinite, TemperatureHistory.plausibleCelsius.contains(day.peak)
        else { return nil }
        return SystemStatsSnapshot.temperatureFraction(day.peak)
    }
}
