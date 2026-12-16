import Foundation
import os

// MARK: - Localized text for the Orca agents UI

/// The words the Orca agents UI shows or speaks: the AGENTS section, its hover previews and VoiceOver text, the
/// Agents and pause menus, and the panel's context-menu items.
///
/// Every string has a catalog key and its English text here. The app installs a lookup into its own string tables
/// (`Localizable.strings` and, for counts, `Localizable.stringsdict`), so the UI follows the app's language. Without
/// a lookup (tests, the demo) the English text is used. `DockAgentsTextCatalogTests` keeps the app's English table
/// equal to ``catalog`` and ``pluralCatalog``.
public enum DockAgentsText {
    /// Looks a key up in the app's tables: the localized format, or nil to use English.
    public typealias Lookup = @Sendable (_ key: String) -> String?

    private struct Configuration {
        var lookup: Lookup?
        var locale: @Sendable () -> Locale
    }

    private static let english = Locale(identifier: "en_US_POSIX")
    private static let configuration = OSAllocatedUnfairLock(
        initialState: Configuration(lookup: nil, locale: { DockAgentsText.english }))

    /// Installs the app's lookup and the locale numbers are formatted in, both asked on every use so a language
    /// change applies at once. Call at launch, before any panel draws; pass nil to go back to English.
    public static func install(lookup: Lookup?, locale: (@Sendable () -> Locale)?) {
        self.configuration.withLock {
            $0 = Configuration(lookup: lookup, locale: locale ?? { DockAgentsText.english })
        }
    }

    /// The text for `key`, from the app's tables, or the English in ``catalog``.
    public static func string(_ key: String) -> String {
        self.localized(key) ?? self.catalog[key] ?? key
    }

    /// The installed lookup's text for `key`; nil without one, or when it has no entry.
    static func localized(_ key: String) -> String? {
        let lookup = self.configuration.withLock(\.lookup)
        guard let localized = lookup?(key), !localized.isEmpty, localized != key else { return nil }
        return localized
    }

    /// The locale numbers are formatted in.
    static var currentLocale: Locale {
        self.configuration.withLock(\.locale)()
    }

    /// `key`'s format filled with `arguments`, in the app's locale.
    public static func format(_ key: String, _ arguments: CVarArg...) -> String {
        let locale = self.configuration.withLock(\.locale)()
        return String(format: self.string(key), locale: locale, arguments: arguments)
    }

    /// A count phrase from the plural table, such as "3 agents paused".
    public static func plural(_ key: String, count: Int) -> String {
        self.plural(key, count: count, english: self.pluralCatalog)
    }

    /// A count phrase whose English forms are in `english`, for the other catalogs.
    static func plural(_ key: String, count: Int, english: [String: (one: String, other: String)]) -> String {
        let (lookup, locale) = self.configuration.withLock { ($0.lookup, $0.locale) }
        let format: String
        if let localized = lookup?(key), !localized.isEmpty, localized != key {
            // The app's plural table picks the form for `count`.
            format = localized
        } else if let forms = english[key] {
            format = count == 1 ? forms.one : forms.other
        } else {
            format = key
        }
        return String(format: format, locale: locale(), arguments: [count])
    }

    // MARK: Pause engine wording

    /// The engine's plain-English failure messages, by the key that translates each. A message not listed (a newer
    /// engine) is shown as it is.
    static let engineMessageKeys: [String: String] = [
        "No agents could be paused.": "dock_agents_engine_none_paused",
        "Some agents could not be paused. Resume restarts the ones that were.": "dock_agents_engine_partial_pause",
        "Some agents could not be resumed. Choose Resume to try again.": "dock_agents_engine_partial_resume",
        "Best Dock Energy is still finishing a pause. Choose Resume again in a moment.":
            "dock_agents_engine_busy_resume",
        AgentPauseEngine.unreadableMessage: "dock_agents_engine_unreadable",
        "Best Dock Energy cannot use its record of paused agents safely.": "dock_agents_engine_unsafe",
    ]

    /// `state` with a failure message in the app's language.
    public static func localized(_ state: AgentPauseState) -> AgentPauseState {
        guard case let .failed(message) = state, let key = self.engineMessageKeys[message] else { return state }
        return .failed(message: self.string(key))
    }

    /// Why a pause was refused, in the app's language.
    public static func message(for error: AgentPauseError) -> String {
        switch error {
        case .alreadyPaused: self.string("dock_agents_error_already_paused")
        case .nothingToPause: self.string("dock_agents_error_nothing")
        case .journalUnavailable: self.string("dock_agents_error_journal")
        case .recoveryUnavailable: self.string("dock_agents_error_recovery")
        case .busy: self.string("dock_agents_error_busy")
        }
    }

    // MARK: Catalog

    /// Every plain string, by key, in English. Formats use `%@` for text and `%d` for numbers.
    public static let catalog: [String: String] = [
        // Agent kinds and states
        "dock_agents_kind_claude": "Claude",
        "dock_agents_kind_codex": "Codex",
        "dock_agents_kind_other": "Agent",
        "dock_agents_kind_worker": "%@ worker",
        "dock_agents_kind_in_terminal": "%@ in a terminal",
        "dock_agents_word_asks": "question",
        "dock_agents_word_approve": "approval",
        "dock_agents_word_failed": "failed",
        "dock_agents_word_stopped": "stopped",
        "dock_agents_state_asks": "asks a question",
        "dock_agents_state_approval": "wants approval",
        "dock_agents_state_failed": "failed",
        "dock_agents_state_stopped": "stopped",
        "dock_agents_state_working": "is working",
        "dock_agents_state_monitoring": "is monitoring a job",
        "dock_agents_state_finished": "finished",
        "dock_agents_state_unknown": "is in a state Best Dock Energy does not know",
        "dock_agents_menu_state_working": "working",
        "dock_agents_menu_state_monitoring": "waiting on a job",
        "dock_agents_menu_state_unknown": "in an unknown state",
        "dock_agents_kind_state": "%1$@ %2$@",
        "dock_agents_unnamed_workspace": "an unnamed workspace",
        "dock_agents_workspace": "Workspace",

        // Durations and times
        "dock_agents_under_a_minute": "under a minute",
        "dock_agents_less_than_a_minute": "less than a minute",
        "dock_agents_just_now": "just now",
        "dock_agents_ago": "%@ ago",
        "dock_agents_hours_minutes": "%1$@ %2$@",
        "dock_agents_waiting_for": "waiting %@",
        "dock_agents_failed_ago": "failed %@",
        "dock_agents_stopped_ago": "stopped %@",
        "dock_agents_for_duration": "for %@",
        "dock_agents_short_under_minute": "<1m",
        "dock_agents_time_left": "%@ left",
        "dock_agents_resuming_word": "resuming",

        // The AGENTS section as drawn
        "dock_agents_header": "Agents",
        "dock_agents_header_paused": "Paused",
        "dock_agents_header_still_paused": "Still paused",
        "dock_agents_header_pause_problem": "Pause problem",
        "dock_agents_header_problem": "Problem",
        "dock_agents_header_pausing": "Pausing…",
        "dock_agents_header_resuming": "Resuming…",
        "dock_agents_header_active_count": "%@ active",
        "dock_agents_row_active": "active",
        "dock_agents_row_peak_today": "peak today",
        "dock_agents_row_peak": "peak",
        "dock_agents_row_agents_frozen": "agents",
        "dock_agents_row_paused": "paused",
        "dock_agents_row_still_paused": "still paused",
        "dock_agents_row_paused_for": "paused for",
        "dock_agents_row_for": "for",
        "dock_agents_row_resumes_in": "resumes in",
        "dock_agents_row_left": "left",
        "dock_agents_row_more": "more",
        "dock_agents_row_need_you": "need you",
        "dock_agents_row_need_attention": "need attention",
        "dock_agents_row_orca_closed": "Orca closed",
        "dock_agents_resume_button": "Resume",

        // Hover previews and VoiceOver
        "dock_agents_label_usage": "Best Dock Energy usage",
        "dock_agents_label_usage_and_agents": "Best Dock Energy usage and Orca agents",
        "dock_agents_opens_workspace_in_orca": "Opens its workspace in Orca",
        "dock_agents_attention_in": "%1$@ in %2$@",
        "dock_agents_and_more": "and %d more",
        "dock_agents_pause_problem": "Pause problem.",
        "dock_agents_pause_problem_detail": "Pause problem: %@",
        "dock_agents_pausing_sentence": "Pausing agents…",
        "dock_agents_resuming_sentence": "Resuming agents…",
        "dock_agents_resumes_in": "resumes in %@",
        "dock_agents_resuming_now": "resuming now",
        "dock_agents_paused_timed_sentence": "Paused %1$@ · %2$@ · %3$@",
        "dock_agents_paused_reminder_sentence": "Still paused %1$@ · %2$@ · resume when you are ready",
        "dock_agents_paused_untimed_sentence": "Paused %1$@ · %2$@ · until you resume",
        "dock_agents_counts_peak": "%1$@, peak %2$d today.",
        "dock_agents_counts": "%@.",
        "dock_agents_not_installed_sentence": "Orca is not installed.",
        "dock_agents_not_running_sentence": "Orca is not running.",
        "dock_agents_format_changed_sentence": "Orca changed its data format, so agent activity cannot be read.",
        "dock_agents_peak_sentence": "Peak %d today.",
        "dock_agents_unreachable_sentence": "Orca is not responding. As of %1$@: %2$@",
        "dock_agents_slow_sentence": "Orca was slow to answer. As of %1$@: %2$@",
        "dock_agents_ready_sentence": "Orca: %@",
        "dock_agents_attention_list": "%1$@: %2$@.",
        "dock_agents_tip_pause": "Pause all agents…",
        "dock_agents_tip_resume": "Resume all agents now",
        "dock_agents_action_show": "Show Orca agents",
        "dock_agents_action_resume": "Resume agents",
        "dock_agents_action_pause": "Pause agents…",
        "dock_agents_action_pause_options": "Pause options",

        // Agents menu
        "dock_agents_menu_title": "Orca Agents",
        "dock_agents_menu_footer": "Peaks are counted only while Best Dock Energy is running.",
        "dock_agents_menu_opens_workspace": "Opens the workspace",
        "dock_agents_menu_needs_you": "Needs You (%d)",
        "dock_agents_menu_ended": "Failed or Stopped (%d)",
        "dock_agents_menu_working": "Working (%d)",
        "dock_agents_menu_working_title": "Working",
        "dock_agents_menu_nothing_needs_you": "Nothing needs you",
        "dock_agents_menu_more": "%d More",
        "dock_agents_menu_open_orca": "Open Orca",
        "dock_agents_menu_settings": "Agent Settings…",
        "dock_agents_menu_not_answering": "Orca is not answering",
        "dock_agents_menu_slow": "Orca was slow to answer",
        "dock_agents_menu_last_reading": "Last reading %1$@: %2$d active · %3$@",
        "dock_agents_menu_not_running": "Orca is not running",
        "dock_agents_menu_format_changed": "Orca changed how it reports agents",
        "dock_agents_menu_format_changed_detail": "Best Dock Energy can't read them until it is updated",
        "dock_agents_menu_not_installed": "Orca is not installed",
        "dock_agents_menu_peak": "peak today %d",
        "dock_agents_menu_peak_at": "peak today %1$d at %2$@",
        "dock_agents_menu_active_now": "%1$d active now · %2$@",
        "dock_agents_menu_pause_all": "Pause All Agents…",
        "dock_agents_menu_resume_all": "Resume All Agents",
        "dock_agents_menu_pausing": "Pausing Agents…",
        "dock_agents_menu_resuming": "Resuming Agents…",
        "dock_agents_menu_show_agents": "Show Orca Agents",

        // Pause menu
        "dock_agents_pause_title": "Pause All Agents",
        "dock_agents_pause_checking": "Checking agents…",
        "dock_agents_pause_none": "No Orca agents are running",
        "dock_agents_pause_explanation": "Frees CPU now and memory as macOS needs it. A long pause can interrupt a "
            + "streaming reply or time out a command.",
        "dock_agents_pause_until_resumed": "Pause Until I Resume",
        "dock_agents_pause_resumes_at": "Resumes on its own at %@",
        "dock_agents_pause_did_not_finish": "Pausing or resuming did not finish",
        "dock_agents_pause_reminder": "Still paused after %@. Resume when you're ready.",
        "dock_agents_pause_cpu": "%d%% CPU",
        "dock_agents_pause_failed": "Agents could not be paused.",
        "dock_agents_pause_header": "%1$@ · %2$@ · %3$@",
        "dock_agents_pause_more_targets": "… %d more",
        "dock_agents_gb": "%.1f GB",
        "dock_agents_mb": "%.0f MB",
        "dock_agents_paused_for": "%1$@ for %2$@",
        "dock_agents_no_agents_active": "no agents active",

        // Freshness of Orca's answer
        "dock_agents_partial_sentence": "Partial list: some workspaces could not be read, so the counts may be higher.",
        "dock_agents_partial_agents_sentence": "Partial list: some agents could not be read, so the counts may be "
            + "higher.",
        "dock_agents_updated_sentence": "Last updated %@.",
        "dock_agents_unreachable_unknown_sentence": "Orca is not responding; its last answer was %@.",
        "dock_agents_menu_partial": "Partial list: some workspaces could not be read",
        "dock_agents_menu_partial_agents": "Partial list: some agents could not be read",
        "dock_agents_menu_updated": "Updated %@",

        // Pause engine messages and errors
        "dock_agents_engine_none_paused": "No agents could be paused.",
        "dock_agents_engine_partial_pause": "Some agents could not be paused. Resume restarts the ones that were.",
        "dock_agents_engine_partial_resume": "Some agents could not be resumed. Choose Resume to try again.",
        "dock_agents_engine_busy_resume": "Best Dock Energy is still finishing a pause. "
            + "Choose Resume again in a moment.",
        "dock_agents_engine_unreadable": "Best Dock Energy cannot read its record of paused agents, "
            + "so it cannot tell which to resume. Restarting the Mac resumes them.",
        "dock_agents_engine_unsafe": "Best Dock Energy cannot use its record of paused agents safely.",
        "dock_agents_error_already_paused": "Agents are already paused. Resume them first.",
        "dock_agents_error_nothing": "No running agents were found to pause.",
        "dock_agents_error_journal": "Best Dock Energy could not save its record of paused agents, "
            + "so nothing was paused.",
        "dock_agents_error_recovery": "Best Dock Energy could not start its safety helper, so nothing was paused. "
            + "Reinstalling Best Dock Energy may fix this.",
        "dock_agents_error_busy": "Best Dock Energy is still finishing a previous pause or resume. "
            + "Try again in a moment.",
        "dock_agents_pause_error_title": "Agents were not paused",
        "dock_agents_pause_no_helper": "This build has no safety helper, so it cannot pause agents. "
            + "Package Best Dock Energy to use Pause All Agents.",
    ]

    /// Count phrases, in English: the singular and the general form. The count is the only argument; the app's
    /// plural table holds each language's forms.
    public static let pluralCatalog: [String: (one: String, other: String)] = [
        "dock_agents_minutes": ("%d min", "%d min"),
        "dock_agents_hours": ("%d hr", "%d hr"),
        "dock_agents_days": ("%d day", "%d days"),
        "dock_agents_active_count": ("%d agent active", "%d agents active"),
        "dock_agents_frozen_count": ("%d agent", "%d agents"),
        "dock_agents_paused_count": ("%d agent paused", "%d agents paused"),
        "dock_agents_more_need_you": ("%d more needs you", "%d more need you"),
        "dock_agents_more_need_attention": ("%d more needs attention", "%d more need attention"),
        "dock_agents_need_you_count": ("%d needs you", "%d need you"),
        "dock_agents_need_attention_count": ("%d needs attention", "%d need attention"),
        "dock_agents_pause_count": ("Pause %d agent", "Pause %d agents"),
        "dock_agents_pause_for_minutes": ("Pause for %d Minute", "Pause for %d Minutes"),
        "dock_agents_pause_for_hours": ("Pause for %d Hour", "Pause for %d Hours"),
        "dock_agents_mid_reply": (
            "%d agent is mid-reply: its current reply may end with an error after resuming and need another prompt.",
            "%d agents are mid-reply: their current replies may end with an error after resuming and need another "
                + "prompt."),
    ]
}
