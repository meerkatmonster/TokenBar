import Foundation

/// The usage panel's words, drawn and spoken, looked up in the app's tables like ``DockAgentsText``'s. Durations in
/// words reuse that catalog's, so every sentence counts minutes and hours the same way.
public enum DockUsageText {
    /// The English text by key. A test keeps the app's English table equal to this.
    public static let catalog: [String: String] = [
        "dock_usage_no_limit": "No limit",
        "dock_usage_no_session_limit": "%@ isn't reporting a session limit right now; weekly limits still apply.",
        "dock_usage_no_weekly_limit": "%@ isn't reporting a weekly limit right now; session limits still apply.",
        "dock_usage_no_claude_session_limit": """
        %@ isn't reporting a session (5-hour) limit right now; weekly limits still apply. \
        Verified Ultra plans have no 5-hour limit.
        """,
        "dock_usage_no_named_limit": "%1$@ isn't reporting a “%2$@” limit right now; its other limit still applies.",
        "dock_usage_empty": "No usage yet",
        // Drawn beside a figure, in place of a countdown.
        "dock_usage_now": "now",
        "dock_usage_reset_passed": "reset",
        // Hover text and VoiceOver.
        "dock_usage_resets_in": "resets in %@",
        "dock_usage_resets_now": "resets now",
        "dock_usage_reset_ago": "reset %@ ago",
        "dock_usage_window_session": "session",
        "dock_usage_window_five_hour": "5-hour",
        "dock_usage_window_weekly": "weekly",
        "dock_usage_left": "%1$@ %2$d%% left",
        "dock_usage_used": "%1$@ %2$d%% used",
        "dock_usage_with_reset": "%1$@ (%2$@)",
        "dock_usage_list": "%1$@, %2$@",
        "dock_usage_reading": "%1$@: %2$@",
        "dock_usage_sentences": "%1$@. %2$@",
        "dock_usage_no_data": "no data",
        "dock_usage_updated": "Updated %@.",
        "dock_usage_outdated": "Out of date: updated %@.",
        "dock_usage_refresh_failed": "Couldn't refresh. Showing figures from %@.",
        "dock_usage_refresh_failed_unknown": "Couldn't refresh. Figures may be out of date.",
    ]

    /// Count phrases in English, singular and general. The app's plural table holds each language's forms.
    public static let pluralCatalog: [String: (one: String, other: String)] = [
        "dock_usage_more_providers": ("%d more provider in the usage menu", "%d more providers in the usage menu"),
    ]

    static func plural(_ key: String, count: Int) -> String {
        DockAgentsText.plural(key, count: count, english: self.pluralCatalog)
    }

    static func string(_ key: String) -> String {
        DockAgentsText.localized(key) ?? self.catalog[key] ?? key
    }

    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: self.string(key), locale: DockAgentsText.currentLocale, arguments: arguments)
    }
}
