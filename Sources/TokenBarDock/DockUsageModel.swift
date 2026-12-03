import AppKit

/// One quota window (session or weekly) for a provider, as shown in the Dock panel.
public struct DockUsageWindow: Equatable, Sendable {
    /// Remaining quota, clamped to `0...100`.
    public var percentLeft: Double
    public var resetsAt: Date?

    public init(percentLeft: Double, resetsAt: Date? = nil) {
        self.percentLeft = min(100, max(0, percentLeft.isFinite ? percentLeft : 0))
        self.resetsAt = resetsAt
    }

    public var percentUsed: Double {
        100 - self.percentLeft
    }

    public var level: DockUsageLevel {
        DockUsageLevel(percentLeft: self.percentLeft)
    }

    func displayPercent(showsUsed: Bool) -> Double {
        showsUsed ? self.percentUsed : self.percentLeft
    }

    /// The figure as drawn: a whole percent, left or used.
    func shownPercent(showsUsed: Bool) -> Int {
        Int(self.displayPercent(showsUsed: showsUsed).rounded())
    }

    /// Judged on the drawn figure, so a "10%" left (or "90%" used) is never drawn as normal.
    func quotaState(showsUsed: Bool) -> DockQuotaState {
        let shown = self.shownPercent(showsUsed: showsUsed)
        let left = Double(showsUsed ? 100 - shown : shown)
        if left <= 0 { return .exhausted }
        return left <= DockUsageLevel.criticalThreshold ? .critical : .normal
    }
}

/// How a quota window is coloured. Unlike the widgets' ``DockUsageLevel``, a merely low window stays normal.
enum DockQuotaState: Equatable {
    case normal
    case critical
    case exhausted

    /// Golden amber, clear of both Claude's terracotta and the exhausted red, darkened on a light appearance.
    static let amber = NSColor(name: nil) { appearance in
        appearance.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            ? NSColor(srgbRed: 1, green: 0.74, blue: 0.18, alpha: 1)
            : NSColor(srgbRed: 0.70, green: 0.44, blue: 0, alpha: 1)
    }

    /// `normal` is the label colour for a figure and the provider's tint for its bar.
    func color(normal: NSColor) -> NSColor {
        switch self {
        case .normal: normal
        case .critical: Self.amber
        case .exhausted: .systemRed
        }
    }
}

/// Remaining-capacity thresholds shared by quota windows and system widgets.
public enum DockUsageLevel: Equatable, Sendable {
    case normal
    case low
    case critical

    public static let lowThreshold: Double = 25
    public static let criticalThreshold: Double = 10

    public init(percentLeft: Double) {
        if percentLeft <= Self.criticalThreshold {
            self = .critical
        } else if percentLeft <= Self.lowThreshold {
            self = .low
        } else {
            self = .normal
        }
    }
}

/// A provider row in the Dock panel. Main-actor data: it carries AppKit colours and images.
public struct DockProviderUsage: Identifiable {
    public var id: String
    public var name: String
    public var tint: NSColor
    /// Template image tinted with the label colour. A tinted dot is drawn when this is nil.
    public var icon: NSImage?
    public var session: DockUsageWindow?
    public var weekly: DockUsageWindow?
    /// True when the last refresh failed, so the figures are whatever the previous one fetched.
    public var isStale: Bool
    /// When the figures were fetched. Nil when unknown; the row then ages only through ``isStale``.
    public var updatedAt: Date?
    /// The provider's own names for its two windows, such as "Session" or "Balance". Nil means session and weekly.
    public var sessionName: String?
    public var weeklyName: String?
    /// This row's own name for the window, for the hover text and VoiceOver to say where its half's title does not
    /// name it: "Spend", "Balance". Said like a title (``DockUsageFormatting``). Nil uses the title.
    public var sessionSpokenName: String?
    public var weeklySpokenName: String?
    /// The model whose week stands in for this row's weekly window, named after it: "weekly (Fable)".
    public var weeklySpokenModel: String?

    public init(
        id: String,
        name: String,
        tint: NSColor,
        icon: NSImage? = nil,
        session: DockUsageWindow? = nil,
        weekly: DockUsageWindow? = nil,
        isStale: Bool = false,
        updatedAt: Date? = nil,
        sessionName: String? = nil,
        weeklyName: String? = nil,
        sessionSpokenName: String? = nil,
        weeklySpokenName: String? = nil,
        weeklySpokenModel: String? = nil)
    {
        self.id = id
        self.name = name
        self.tint = tint
        self.icon = icon
        self.session = session
        self.weekly = weekly
        self.isStale = isStale
        self.updatedAt = updatedAt
        self.sessionName = sessionName
        self.weeklyName = weeklyName
        self.sessionSpokenName = sessionSpokenName
        self.weeklySpokenName = weeklySpokenName
        self.weeklySpokenModel = weeklySpokenModel
    }

    /// Whether the row should look out of date: the last refresh failed, or the figures are older than
    /// ``DockUsageFormatting/outdatedAge``. The panel dims such rows and says why in its description.
    public func isOutdated(now: Date = Date()) -> Bool {
        if self.isStale { return true }
        guard let updatedAt else { return false }
        return now.timeIntervalSince(updatedAt) >= DockUsageFormatting.outdatedAge
    }
}

/// Everything the Dock panel draws. The host app rebuilds this whenever usage refreshes.
public struct DockPanelSnapshot {
    public var providers: [DockProviderUsage]
    /// Mirrors CodexBar's "usage bars show used" setting: bars and numbers show used instead of left.
    public var showsUsed: Bool
    public var sessionTitle: String
    public var weeklyTitle: String
    public var emptyText: String
    /// The Orca AGENTS section. Nil hides it (the setting is off, or Orca is not installed).
    public var agents: DockAgentsSummary?

    public init(
        providers: [DockProviderUsage],
        showsUsed: Bool = false,
        sessionTitle: String = "Session",
        weeklyTitle: String = "Weekly",
        emptyText: String? = nil,
        agents: DockAgentsSummary? = nil)
    {
        self.providers = providers
        self.showsUsed = showsUsed
        self.sessionTitle = sessionTitle
        self.weeklyTitle = weeklyTitle
        self.emptyText = emptyText ?? DockUsageText.string("dock_usage_empty")
        self.agents = agents
    }

    public static var empty: DockPanelSnapshot {
        DockPanelSnapshot(providers: [])
    }
}

public enum DockUsageWindowKind: Equatable, Sendable {
    case session
    case weekly
}

/// What one provider's session or weekly position shows.
enum DockUsageCell: Equatable {
    case measured(DockUsageWindow)
    /// A fresh reading reported the other window but not this one, and the windows are a session and a week: the
    /// provider sets no such limit right now.
    case noLimit
    /// Nothing to go on: no reading yet, the one held failed or is out of date, or the missing window is something
    /// like a balance, whose absence does not mean there is no limit.
    case unavailable

    var showsTrack: Bool {
        self != .noLimit
    }
}

extension DockProviderUsage {
    public func window(_ kind: DockUsageWindowKind) -> DockUsageWindow? {
        switch kind {
        case .session: self.session
        case .weekly: self.weekly
        }
    }

    func cell(_ kind: DockUsageWindowKind, now: Date) -> DockUsageCell {
        if let window = self.window(kind) { return .measured(window) }
        return self.omitsWindow(kind, now: now) && self.hasSessionAndWeeklyWindows ? .noLimit : .unavailable
    }

    /// Whether a fresh reading reported the other window and left this one out.
    func omitsWindow(_ kind: DockUsageWindowKind, now: Date) -> Bool {
        self.window(kind) == nil && self.updatedAt != nil && !self.isOutdated(now: now)
            && (self.session != nil || self.weekly != nil)
    }

    /// Whether the two windows are a session and a week by the provider's own names.
    var hasSessionAndWeeklyWindows: Bool {
        ["session", "5-hour"].contains((self.sessionName ?? "Session").lowercased())
            && (self.weeklyName ?? "Weekly").lowercased() == "weekly"
    }
}

public enum DockUsageFormatting {
    /// Figures older than this are dimmed and described as out of date. Providers refresh every few minutes
    /// at most, so ten minutes without one means refreshes are being skipped or failing.
    public static let outdatedAge: TimeInterval = 10 * 60

    // Two duration styles: compact where the panel draws (`2h 14m`), words in hover text and VoiceOver
    // (`2 hr 14 min`).

    /// Compact countdown such as `2h 14m`, `3d 4h`, or `now`.
    public static func countdown(to date: Date, now: Date = Date()) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded())
        guard seconds > 59 else { return DockUsageText.string("dock_usage_now") }
        let minutes = seconds / 60
        let hours = minutes / 60
        let days = hours / 24
        if days > 0 {
            let remainingHours = hours % 24
            return remainingHours > 0 ? "\(days)d \(remainingHours)h" : "\(days)d"
        }
        if hours > 0 {
            let remainingMinutes = minutes % 60
            return remainingMinutes > 0 ? "\(hours)h \(remainingMinutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    /// The same span in words: `14 min`, `2 hr 14 min`, `3 days 4 hr`. At least a minute.
    static func wordCountdown(_ interval: TimeInterval) -> String {
        let minutes = max(1, Int(interval.rounded()) / 60)
        let hours = minutes / 60
        guard hours >= 24 else { return DockAgentsFormatting.wordDuration(TimeInterval(minutes * 60)) }
        let days = DockAgentsText.plural("dock_agents_days", count: hours / 24)
        guard hours % 24 > 0 else { return days }
        return DockAgentsText.format(
            "dock_agents_hours_minutes", days, DockAgentsText.plural("dock_agents_hours", count: hours % 24))
    }

    /// The reset as drawn beside a number: the countdown while it is ahead, `reset` once it has passed (the
    /// figure then predates the reset and waits for the next refresh).
    public static func compactReset(at date: Date, now: Date = Date()) -> String {
        self.hasPassed(date, now: now)
            ? DockUsageText.string("dock_usage_reset_passed") : self.countdown(to: date, now: now)
    }

    /// The reset in words: `resets in 2 hr`, `resets now`, or `reset 1 hr ago` for one already past.
    public static func resetDescription(at date: Date, now: Date = Date()) -> String {
        let ahead = date.timeIntervalSince(now).rounded()
        if self.hasPassed(date, now: now) {
            return DockUsageText.format("dock_usage_reset_ago", self.wordCountdown(-ahead))
        }
        guard ahead > 59 else { return DockUsageText.string("dock_usage_resets_now") }
        return DockUsageText.format("dock_usage_resets_in", self.wordCountdown(ahead))
    }

    /// A reset counts as passed once it is a minute behind; within a minute either side it reads `now`.
    private static func hasPassed(_ date: Date, now: Date) -> Bool {
        date.timeIntervalSince(now).rounded() < -59
    }

    /// How long ago the figures were fetched: `just now`, `4 min ago`, `2 hr ago`, `3 days ago`.
    public static func age(since date: Date, now: Date = Date()) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        if minutes < 1 { return DockAgentsText.string("dock_agents_just_now") }
        let span = if minutes < 60 {
            DockAgentsText.plural("dock_agents_minutes", count: minutes)
        } else if minutes < 24 * 60 {
            DockAgentsText.plural("dock_agents_hours", count: minutes / 60)
        } else {
            DockAgentsText.plural("dock_agents_days", count: minutes / (24 * 60))
        }
        return DockAgentsText.format("dock_agents_ago", span)
    }

    /// How fresh a provider's figures are, as a sentence for the description. Empty when nothing is known.
    public static func freshness(of provider: DockProviderUsage, now: Date = Date()) -> String {
        let age = provider.updatedAt.map { self.age(since: $0, now: now) }
        if provider.isStale {
            return age.map { DockUsageText.format("dock_usage_refresh_failed", $0) }
                ?? DockUsageText.string("dock_usage_refresh_failed_unknown")
        }
        guard let age else { return "" }
        let key = provider.isOutdated(now: now) ? "dock_usage_outdated" : "dock_usage_updated"
        return DockUsageText.format(key, age)
    }

    /// A window's title as a sentence says it. The names the panel knows are translated; others (a provider's own,
    /// such as "Balance") are said as they are.
    static func spokenTitle(_ title: String) -> String {
        switch title.lowercased() {
        case "session": DockUsageText.string("dock_usage_window_session")
        case "5-hour": DockUsageText.string("dock_usage_window_five_hour")
        case "weekly": DockUsageText.string("dock_usage_window_weekly")
        default: DockAgentsText.currentLocale.language.languageCode == .english ? title.lowercased() : title
        }
    }

    /// One line per provider for the tooltip and the accessibility value.
    public static func summary(for snapshot: DockPanelSnapshot, now: Date = Date()) -> String {
        guard !snapshot.providers.isEmpty else { return snapshot.emptyText }
        let amountKey = snapshot.showsUsed ? "dock_usage_used" : "dock_usage_left"
        return snapshot.providers.map { provider in
            let columns: [(DockUsageWindowKind, String)] = [
                (.session, snapshot.sessionTitle),
                (.weekly, snapshot.weeklyTitle),
            ]
            var limits: [String] = []
            var omissions: [String] = []
            for (kind, title) in columns {
                switch provider.cell(kind, now: now) {
                case let .measured(window):
                    let value = window.displayPercent(showsUsed: snapshot.showsUsed)
                    let ownName = kind == .session ? provider.sessionSpokenName : provider.weeklySpokenName
                    var name = Self.spokenTitle(ownName ?? title)
                    if kind == .weekly, let model = provider.weeklySpokenModel {
                        // "weekly (Fable)", the model's name as written.
                        name = DockUsageText.format("dock_usage_with_reset", name, model)
                    }
                    var text = DockUsageText.format(amountKey, name, Int(value.rounded()))
                    if let resetsAt = window.resetsAt {
                        text = DockUsageText.format(
                            "dock_usage_with_reset", text, Self.resetDescription(at: resetsAt, now: now))
                    }
                    limits.append(text)
                case .noLimit, .unavailable:
                    if provider.omitsWindow(kind, now: now) {
                        omissions.append(Self.noLimitDescription(kind, provider: provider))
                    }
                }
            }
            let detail = limits.dropFirst().reduce(limits.first) { list, next in
                list.map { DockUsageText.format("dock_usage_list", $0, next) }
            } ?? DockUsageText.string("dock_usage_no_data")
            let freshness = Self.freshness(of: provider, now: now)
            let notes = omissions + [freshness].filter { !$0.isEmpty }
            let reading = DockUsageText.format("dock_usage_reading", provider.name, detail)
            return notes.isEmpty ? reading
                : DockUsageText.format("dock_usage_sentences", reading, notes.joined(separator: " "))
        }.joined(separator: "\n")
    }

    /// Why a window a fresh reading left out is missing. The session and weekly sentences are only used for windows
    /// that are called that; a provider with other windows ("Balance", "Spend") has the missing one named.
    static func noLimitDescription(_ kind: DockUsageWindowKind, provider: DockProviderUsage) -> String {
        guard provider.hasSessionAndWeeklyWindows else {
            let missing = kind == .session ? provider.sessionName ?? "Session" : provider.weeklyName ?? "Weekly"
            return DockUsageText.format("dock_usage_no_named_limit", provider.name, missing)
        }
        let key = switch kind {
        case .session where provider.id == "claude": "dock_usage_no_claude_session_limit"
        case .session: "dock_usage_no_session_limit"
        case .weekly: "dock_usage_no_weekly_limit"
        }
        return DockUsageText.format(key, provider.name)
    }
}

// MARK: - Orca agents

/// Words and sentences for the usage panel's AGENTS section: what it draws, its hover previews and what VoiceOver
/// reads. Workspace names appear only in the previews and the spoken text, never in what is drawn.
public enum DockAgentsFormatting {
    /// How many attention items the section's summary names before it says "and N more".
    public static let summaryItemLimit = 3

    private static func text(_ key: String) -> String {
        DockAgentsText.string(key)
    }

    /// The agent kind as drawn and spoken.
    public static func kindName(_ kind: OrcaAgentKind) -> String {
        switch kind {
        case .claude: self.text("dock_agents_kind_claude")
        case .codex: self.text("dock_agents_kind_codex")
        case .other: self.text("dock_agents_kind_other")
        }
    }

    /// The single word drawn on an attention row. Empty for states that never need attention.
    public static func stateWord(_ state: OrcaAgentState) -> String {
        switch state {
        case .needsAnswer: self.text("dock_agents_word_asks")
        case .needsApproval: self.text("dock_agents_word_approve")
        case .failed: self.text("dock_agents_word_failed")
        case .stopped: self.text("dock_agents_word_stopped")
        case .working, .monitoring, .finished, .unknown: ""
        }
    }

    /// The state in words, after the agent kind: "Claude asks a question".
    public static func statePhrase(_ state: OrcaAgentState) -> String {
        switch state {
        case .needsAnswer: self.text("dock_agents_state_asks")
        case .needsApproval: self.text("dock_agents_state_approval")
        case .failed: self.text("dock_agents_state_failed")
        case .stopped: self.text("dock_agents_state_stopped")
        case .working: self.text("dock_agents_state_working")
        case .monitoring: self.text("dock_agents_state_monitoring")
        case .finished: self.text("dock_agents_state_finished")
        case .unknown: self.text("dock_agents_state_unknown")
        }
    }

    /// "Claude asks a question".
    public static func kindAndState(_ kind: OrcaAgentKind, _ state: OrcaAgentState) -> String {
        DockAgentsText.format("dock_agents_kind_state", self.kindName(kind), self.statePhrase(state))
    }

    /// "Workspace (Project)", or just the workspace when the two names match.
    public static func workspaceLabel(_ workspace: OrcaWorkspaceRef) -> String {
        let name = workspace.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = workspace.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return project.isEmpty ? self.text("dock_agents_unnamed_workspace") : project }
        if project.isEmpty || project.caseInsensitiveCompare(name) == .orderedSame { return name }
        return "\(name) (\(project))"
    }

    /// A short duration for drawing: `<1m`, `12m`, `1h 5m`, `2d 3h`.
    public static func shortDuration(_ interval: TimeInterval) -> String {
        guard interval >= 60 else { return self.text("dock_agents_short_under_minute") }
        let now = Date(timeIntervalSinceReferenceDate: 0)
        return DockUsageFormatting.countdown(to: now.addingTimeInterval(interval), now: now)
    }

    /// A duration of at least a minute in words: `3 min`, `1 hr 5 min`, `2 hr`, `3 days`.
    public static func wordDuration(_ interval: TimeInterval) -> String {
        let minutes = max(1, Int(max(0, interval) / 60))
        if minutes < 60 { return DockAgentsText.plural("dock_agents_minutes", count: minutes) }
        let hours = minutes / 60
        if hours < 24 {
            let rest = minutes % 60
            let hoursText = DockAgentsText.plural("dock_agents_hours", count: hours)
            guard rest > 0 else { return hoursText }
            return DockAgentsText.format(
                "dock_agents_hours_minutes",
                hoursText,
                DockAgentsText.plural("dock_agents_minutes", count: rest))
        }
        return DockAgentsText.plural("dock_agents_days", count: hours / 24)
    }

    /// A duration in words: `under a minute`, `3 min`, `1 hr 5 min`, `2 days`.
    public static func spokenDuration(_ interval: TimeInterval) -> String {
        interval < 60 ? self.text("dock_agents_under_a_minute") : self.wordDuration(interval)
    }

    /// How long the agent has been in its state: "waiting 3 min", "failed 12 min ago". Nil when unknown.
    public static func waitDescription(for agent: OrcaAgent, now: Date = Date()) -> String? {
        guard let since = agent.since else { return nil }
        let interval = now.timeIntervalSince(since)
        switch agent.state {
        case .needsAnswer, .needsApproval:
            return DockAgentsText.format("dock_agents_waiting_for", self.spokenDuration(interval))
        case .failed:
            return DockAgentsText.format("dock_agents_failed_ago", self.spokenAgo(interval))
        case .stopped:
            return DockAgentsText.format("dock_agents_stopped_ago", self.spokenAgo(interval))
        case .working, .monitoring, .finished, .unknown:
            return DockAgentsText.format("dock_agents_for_duration", self.spokenDuration(interval))
        }
    }

    private static func spokenAgo(_ interval: TimeInterval) -> String {
        interval < 60 ? self.text("dock_agents_just_now")
            : DockAgentsText.format("dock_agents_ago", self.spokenDuration(interval))
    }

    /// One attention item in a sentence: "Claude asks a question in Alpha (Project), waiting 3 min".
    public static func attentionSentence(for agent: OrcaAgent, now: Date = Date()) -> String {
        var text = DockAgentsText.format(
            "dock_agents_attention_in",
            self.kindAndState(agent.kind, agent.state),
            self.workspaceLabel(agent.workspace))
        if let wait = self.waitDescription(for: agent, now: now) {
            text += ", \(wait)"
        }
        return text
    }

    /// The hover preview for one attention row: what, where, and for how long.
    public static func attentionPreview(for agent: OrcaAgent, now: Date = Date()) -> String {
        var lines = [self.kindAndState(agent.kind, agent.state)]
        lines.append(self.workspaceLabel(agent.workspace))
        if let wait = self.waitDescription(for: agent, now: now) {
            lines.append(wait.prefix(1).uppercased() + wait.dropFirst())
        }
        if case .chat = agent.surface, agent.state.needsUser {
            lines.append(self.text("dock_agents_opens_workspace_in_orca"))
        }
        return lines.joined(separator: "\n")
    }

    /// "2 need you" when every item waits on the user, otherwise "2 need attention".
    public static func attentionCount(for agents: [OrcaAgent]) -> String {
        agents.allSatisfy(\.state.needsUser)
            ? DockAgentsText.plural("dock_agents_need_you_count", count: agents.count)
            : DockAgentsText.plural("dock_agents_need_attention_count", count: agents.count)
    }

    /// "3 more need you" or "3 more need attention", for the items past the rows.
    public static func moreCount(for hidden: [OrcaAgent]) -> String {
        hidden.allSatisfy(\.state.needsUser)
            ? DockAgentsText.plural("dock_agents_more_need_you", count: hidden.count)
            : DockAgentsText.plural("dock_agents_more_need_attention", count: hidden.count)
    }

    /// The hover preview for the "+N more" row: the items it stands for.
    public static func morePreview(for hidden: [OrcaAgent], now: Date = Date()) -> String {
        guard !hidden.isEmpty else { return "" }
        let limit = 5
        var lines = ["\(self.moreCount(for: hidden)):"]
        lines += hidden.prefix(limit).map { self.attentionSentence(for: $0, now: now) }
        if hidden.count > limit {
            lines.append(DockAgentsText.format("dock_agents_and_more", hidden.count - limit))
        }
        return lines.joined(separator: "\n")
    }

    /// True once an untimed pause has lasted ``AgentPauseDuration/reminderAfter``.
    public static func isPauseReminderDue(_ pause: AgentPauseState, now: Date = Date()) -> Bool {
        guard case let .paused(since, resumesAt, _) = pause, resumesAt == nil else { return false }
        return now.timeIntervalSince(since) >= AgentPauseDuration.reminderAfter
    }

    /// The time drawn beside PAUSED: elapsed for an untimed pause, what is left for a timed one.
    /// The second element is a shorter form for tight spaces.
    public static func pauseTime(_ pause: AgentPauseState, now: Date = Date()) -> (full: String, short: String)? {
        guard case let .paused(since, resumesAt, _) = pause else { return nil }
        if let resumesAt {
            let left = resumesAt.timeIntervalSince(now)
            guard left > 0 else { return (self.text("dock_agents_resuming_word"), "…") }
            let text = self.shortDuration(max(60, left))
            return (DockAgentsText.format("dock_agents_time_left", text), text)
        }
        let text = self.shortDuration(now.timeIntervalSince(since))
        return (text, text)
    }

    /// The pause in a sentence, or nil while agents run normally.
    public static func pauseSentence(_ pause: AgentPauseState, now: Date = Date()) -> String? {
        switch pause {
        case .running:
            return nil
        case .pausing:
            return self.text("dock_agents_pausing_sentence")
        case .resuming:
            return self.text("dock_agents_resuming_sentence")
        case let .failed(message):
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? self.text("dock_agents_pause_problem")
                : DockAgentsText.format("dock_agents_pause_problem_detail", detail)
        case let .paused(since, resumesAt, agentCount):
            let frozen = DockAgentsText.plural("dock_agents_frozen_count", count: agentCount)
            let elapsed = self.spokenDuration(now.timeIntervalSince(since))
            if let resumesAt {
                let left = resumesAt.timeIntervalSince(now)
                let resume = left > 0
                    ? DockAgentsText.format("dock_agents_resumes_in", self.spokenDuration(max(60, left)))
                    : self.text("dock_agents_resuming_now")
                return DockAgentsText.format("dock_agents_paused_timed_sentence", elapsed, frozen, resume)
            }
            if self.isPauseReminderDue(pause, now: now) {
                return DockAgentsText.format("dock_agents_paused_reminder_sentence", elapsed, frozen)
            }
            return DockAgentsText.format("dock_agents_paused_untimed_sentence", elapsed, frozen)
        }
    }

    /// Active count and today's peak in a sentence: "7 agents active, peak 12 today."
    public static func countsSentence(active: Int, peak: Int) -> String {
        let activeText = active == 0 ? self.text("dock_agents_no_agents_active")
            : DockAgentsText.plural("dock_agents_active_count", count: active)
        return peak > 0 ? DockAgentsText.format("dock_agents_counts_peak", activeText, peak)
            : DockAgentsText.format("dock_agents_counts", activeText)
    }

    /// The section's hover preview and spoken text: the pause, the counts, and the first few attention items
    /// with their workspaces. While paused it leaves out how many agents are active: Orca still counts the paused
    /// ones as working, which would contradict the sentence above.
    public static func summary(for agents: DockAgentsSummary, now: Date = Date()) -> String {
        var lines: [String] = []
        if let pause = self.pauseSentence(agents.pause, now: now) {
            lines.append(pause)
        }
        let peakText = agents.peakToday > 0
            ? " " + DockAgentsText.format("dock_agents_peak_sentence", agents.peakToday) : ""
        switch agents.status {
        case .notInstalled:
            lines.append(self.text("dock_agents_not_installed_sentence"))
            return lines.joined(separator: "\n")
        case .notRunning:
            lines.append(self.text("dock_agents_not_running_sentence") + peakText)
            return lines.joined(separator: "\n")
        case .formatChanged:
            lines.append(self.text("dock_agents_format_changed_sentence") + peakText)
            return lines.joined(separator: "\n")
        case .unreachable where agents.pause.isPaused:
            lines.append(DockAgentsText.format(
                "dock_agents_unreachable_unknown_sentence",
                self.spokenAgo(now.timeIntervalSince(agents.takenAt))) + peakText)
        case .ready where agents.pause.isPaused:
            if agents.peakToday > 0 {
                lines.append(DockAgentsText.format("dock_agents_peak_sentence", agents.peakToday))
            }
        case .unreachable:
            let age = self.spokenAgo(now.timeIntervalSince(agents.takenAt))
            // A timeout while the last list still stands is a busy Orca, not a gone one.
            lines.append(DockAgentsText.format(
                agents.isSlow ? "dock_agents_slow_sentence" : "dock_agents_unreachable_sentence",
                age,
                self.countsSentence(active: agents.activeCount, peak: agents.peakToday)))
        case .ready:
            lines.append(DockAgentsText.format(
                "dock_agents_ready_sentence",
                self.countsSentence(active: agents.activeCount, peak: agents.peakToday)))
        }

        if agents.pause.isPaused {
            // No counts to qualify.
        } else if !agents.isCountKnown {
            lines[lines.count - 1] = DockAgentsText.format(
                "dock_agents_unreachable_unknown_sentence",
                self.spokenAgo(now.timeIntervalSince(agents.takenAt)))
        } else if agents.isHeldOver, agents.status == .ready {
            lines.append(DockAgentsText.format(
                "dock_agents_updated_sentence",
                self.spokenAgo(now.timeIntervalSince(agents.takenAt))))
        }
        if let gap = agents.gap, agents.isCountKnown, !agents.pause.isPaused {
            lines.append(self.text(gap == .agents ? "dock_agents_partial_agents_sentence"
                : "dock_agents_partial_sentence"))
        }

        let attention = agents.attention
        if !attention.isEmpty {
            var items = attention.prefix(self.summaryItemLimit).map { self.attentionSentence(for: $0, now: now) }
            if attention.count > self.summaryItemLimit {
                items.append(DockAgentsText.format("dock_agents_and_more", attention.count - self.summaryItemLimit))
            }
            lines.append(DockAgentsText.format(
                "dock_agents_attention_list",
                self.attentionCount(for: attention),
                items.joined(separator: "; ")))
        }
        return lines.joined(separator: "\n")
    }
}
