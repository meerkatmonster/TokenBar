import Foundation

/// The usage figures' words, looked up in the app's tables like ``DockAgentsText``'s.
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
        String(format: self.string(key), arguments: arguments)
    }
}
