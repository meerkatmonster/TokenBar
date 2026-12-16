import Foundation

// MARK: - Localized text for the widget strip and its menu

/// The words the widget strip draws, its hover text and VoiceOver lines, and the widget menu's rows. Settings →
/// Dock's widget names and summaries (`dock_widget_*_title`, `_summary`) live with the Settings pane instead.
///
/// Every string has a catalog key and its English text here. It is looked up in the app's tables through the lookup
/// installed with ``DockAgentsText/install(lookup:locale:)``; without one (tests, the demo) the English is used.
/// `TokenBarWidgetTextTests` keeps the app's English table equal to ``catalog``. Durations reuse the agents plurals
/// ("5 hr 12 min").
public enum DockWidgetText {
    public static func string(_ key: String) -> String {
        DockAgentsText.localized(key) ?? self.catalog[key] ?? key
    }

    /// `key`'s format filled with `arguments`: text already formatted, or whole numbers for `%d`.
    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: self.string(key), arguments: arguments)
    }

    public static let catalog: [String: String] = [
        // The strip, drawn
        "dock_widget_strip_mem": "MEM",
        "dock_widget_strip_temp": "TEMP",
        "dock_widget_strip_disk": "DISK",
        "dock_widget_strip_vol": "VOL",
        "dock_widget_strip_muted": "MUTED",
        "dock_widget_strip_pressure": "PRESSURE",
        "dock_widget_strip_calendar": "CALENDAR",
        "dock_widget_strip_now": "NOW",
        "dock_widget_strip_up_next": "UP NEXT",
        "dock_widget_strip_today": "TODAY",
        "dock_widget_strip_tomorrow": "TOMORROW",
        "dock_widget_strip_all_day": "All day",
        "dock_widget_strip_until": "Until %@",
        "dock_widget_strip_more": "+%d more",
        "dock_widget_strip_allow_access": "Allow access",
        "dock_widget_strip_click_to_allow": "Click to allow",
        "dock_widget_strip_no_access": "No access",
        "dock_widget_strip_click_for_options": "Click for options",
        "dock_widget_strip_not_available": "Not available",
        "dock_widget_strip_click_for_details": "Click for details",
        "dock_widget_strip_no_events": "No events",
        "dock_widget_strip_today_or_tomorrow": "today or tomorrow",
        "dock_widget_strip_charging": "Charging",
        "dock_widget_strip_plugged_in": "Plugged in",
        "dock_widget_strip_charged": "Charged",
        "dock_widget_strip_on_battery": "On battery",
        "dock_widget_strip_time_left": "%@ left",
        "dock_widget_strip_time_to_full": "%@ to full",
        // The strip's hover text and VoiceOver
        "dock_widget_strip_name": "Best Dock Energy widgets",
        "dock_widget_strip_measuring": "measuring",
        "dock_widget_strip_unavailable": "unavailable",
        "dock_widget_strip_cpu_line": "CPU: %@",
        "dock_widget_strip_gpu_line": "GPU: %@",
        "dock_widget_strip_memory_line": "Memory: %@",
        "dock_widget_strip_memory_spoken": "Memory: %1$@ used, pressure %2$@",
        "dock_widget_strip_pressure_normal": "normal",
        "dock_widget_strip_pressure_elevated": "elevated",
        "dock_widget_strip_pressure_critical": "critical",
        "dock_widget_strip_temperature_line": "Temperature: %@",
        "dock_widget_strip_hottest": "%@ hottest",
        "dock_widget_strip_network_line": "Network: %@",
        "dock_widget_strip_network_rates": "%1$@ down, %2$@ up",
        "dock_widget_strip_battery_line": "Battery: %@",
        "dock_widget_strip_battery_spoken": "Battery: %1$@, %2$@",
        "dock_widget_strip_calendar_spoken": "Calendar, %1$@. %2$@: %3$@, %4$@",
        "dock_widget_strip_more_today": "%d more today",
        "dock_widget_strip_time_spoken": "Time: %1$@, %2$@",
        "dock_widget_strip_disk_spoken": "Disk: %1$@ used, %2$@ free of %3$@",
        "dock_widget_strip_disk_line": "Disk: %@",
        "dock_widget_strip_disk_free": "Disk: %@ free",
        "dock_widget_strip_volume_line": "Volume: %@",
        "dock_widget_strip_volume_muted": "Volume: muted",
        // The widget menu
        "dock_widget_menu_capacity": "Is this Mac enough?",
        "dock_widget_menu_capacity_memory": "Memory: %@",
        "dock_widget_menu_capacity_disk": "Disk: %@",
        "dock_widget_menu_turn_on_recording": "Turn On Recording in Settings…",
        "dock_widget_menu_see_evidence": "See the Evidence in Settings…",
        "dock_widget_menu_system": "System",
        "dock_widget_menu_measuring": "measuring…",
        "dock_widget_menu_unavailable": "unavailable",
        "dock_widget_menu_memory": "Memory",
        "dock_widget_menu_memory_pressure": "Memory pressure",
        "dock_widget_menu_temperature": "Temperature",
        "dock_widget_menu_network": "Network",
        "dock_widget_menu_network_peak": "Peak (last 60 s)",
        "dock_widget_menu_battery": "Battery",
        "dock_widget_menu_disk_free": "Disk free",
        "dock_widget_menu_amount_of": "%1$@ of %2$@",
        "dock_widget_menu_amount_of_percent": "%1$@ of %2$@ (%3$@)",
        "dock_widget_menu_pressure_normal": "Normal",
        "dock_widget_menu_pressure_elevated": "Elevated",
        "dock_widget_menu_pressure_critical": "Critical",
        "dock_widget_menu_top_cpu": "Top Processes by CPU",
        "dock_widget_menu_top_memory": "Top Processes by Memory",
        "dock_widget_menu_more_readings": "More Readings",
        "dock_widget_menu_loading": "Loading…",
        "dock_widget_menu_list_unavailable": "Unavailable",
        "dock_widget_menu_cpu_user": "CPU user",
        "dock_widget_menu_cpu_system": "CPU system",
        "dock_widget_menu_memory_apps": "Memory: apps",
        "dock_widget_menu_memory_wired": "Memory: wired",
        "dock_widget_menu_memory_compressed": "Memory: compressed",
        "dock_widget_menu_swap_used": "Swap used",
        "dock_widget_menu_chip_average": "Chip average",
        "dock_widget_menu_battery_temperature": "Battery temperature",
        "dock_widget_menu_thermal_state": "Thermal state",
        "dock_widget_menu_thermal_nominal": "Nominal",
        "dock_widget_menu_thermal_fair": "Fair",
        "dock_widget_menu_thermal_serious": "Serious",
        "dock_widget_menu_thermal_critical": "Critical",
        "dock_widget_menu_thermal_unknown": "Unknown",
        "dock_widget_menu_volume": "Volume",
        "dock_widget_menu_muted": "Muted",
        "dock_widget_menu_uptime": "Uptime",
        "dock_widget_menu_open_activity_monitor": "Open Activity Monitor",
        "dock_widget_menu_calendar": "Calendar",
        "dock_widget_menu_tomorrow_time": "Tomorrow, %@",
        "dock_widget_menu_more_events": "%d more",
        "dock_widget_menu_allow_calendar": "Allow Calendar Access…",
        "dock_widget_menu_calendar_off": "Calendar access is off",
        "dock_widget_menu_open_privacy": "Open Privacy Settings…",
        "dock_widget_menu_calendar_unavailable": "Calendar is unavailable in this build",
        "dock_widget_menu_open_calendar": "Open Calendar",
    ]
}
