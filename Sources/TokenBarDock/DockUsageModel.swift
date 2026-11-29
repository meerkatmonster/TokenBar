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
}

/// How urgently a quota window needs attention. Drives the warning colours in the panel.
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

    public init(
        id: String,
        name: String,
        tint: NSColor,
        icon: NSImage? = nil,
        session: DockUsageWindow? = nil,
        weekly: DockUsageWindow? = nil,
        isStale: Bool = false,
        updatedAt: Date? = nil)
    {
        self.id = id
        self.name = name
        self.tint = tint
        self.icon = icon
        self.session = session
        self.weekly = weekly
        self.isStale = isStale
        self.updatedAt = updatedAt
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
        emptyText: String = "No usage yet",
        agents: DockAgentsSummary? = nil)
    {
        self.providers = providers
        self.showsUsed = showsUsed
        self.sessionTitle = sessionTitle
        self.weeklyTitle = weeklyTitle
        self.emptyText = emptyText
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

extension DockProviderUsage {
    public func window(_ kind: DockUsageWindowKind) -> DockUsageWindow? {
        switch kind {
        case .session: self.session
        case .weekly: self.weekly
        }
    }
}

public enum DockUsageFormatting {
    /// Figures older than this are dimmed and described as out of date. Providers refresh every few minutes
    /// at most, so ten minutes without one means refreshes are being skipped or failing.
    public static let outdatedAge: TimeInterval = 10 * 60

    /// Compact countdown such as `2h 14m`, `3d 4h`, or `now`.
    public static func countdown(to date: Date, now: Date = Date()) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded())
        guard seconds > 59 else { return "now" }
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

    /// The reset as drawn beside a number: the countdown while it is ahead, `reset` once it has passed (the
    /// figure then predates the reset and waits for the next refresh).
    public static func compactReset(at date: Date, now: Date = Date()) -> String {
        self.hasPassed(date, now: now) ? "reset" : self.countdown(to: date, now: now)
    }

    /// The reset in words: `resets in 2h`, `resets now`, or `reset 1h ago` for one already past.
    public static func resetDescription(at date: Date, now: Date = Date()) -> String {
        if self.hasPassed(date, now: now) {
            return "reset \(self.countdown(to: now, now: date)) ago"
        }
        let countdown = self.countdown(to: date, now: now)
        return countdown == "now" ? "resets now" : "resets in \(countdown)"
    }

    /// A reset counts as passed once it is a minute behind; within a minute either side it reads `now`.
    private static func hasPassed(_ date: Date, now: Date) -> Bool {
        date.timeIntervalSince(now).rounded() < -59
    }

    /// How long ago the figures were fetched: `just now`, `4 min ago`, `2 hr ago`, `3 days ago`.
    public static func age(since date: Date, now: Date = Date()) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes) min ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) hr ago" }
        let days = hours / 24
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }

    /// How fresh a provider's figures are, as a sentence for the description. Empty when nothing is known.
    public static func freshness(of provider: DockProviderUsage, now: Date = Date()) -> String {
        let age = provider.updatedAt.map { self.age(since: $0, now: now) }
        if provider.isStale {
            return age.map { "Last refresh failed; updated \($0)." }
                ?? "Last refresh failed; figures may be out of date."
        }
        guard let age else { return "" }
        return provider.isOutdated(now: now) ? "Out of date: updated \(age)." : "Updated \(age)."
    }

    /// One line per provider for the tooltip and the accessibility value.
    public static func summary(for snapshot: DockPanelSnapshot, now: Date = Date()) -> String {
        guard !snapshot.providers.isEmpty else { return snapshot.emptyText }
        let suffix = snapshot.showsUsed ? "used" : "left"
        return snapshot.providers.map { provider in
            let parts = [
                (snapshot.sessionTitle, provider.session),
                (snapshot.weeklyTitle, provider.weekly),
            ].compactMap { title, window -> String? in
                guard let window else { return nil }
                let value = snapshot.showsUsed ? window.percentUsed : window.percentLeft
                var text = "\(title.lowercased()) \(Int(value.rounded()))% \(suffix)"
                if let resetsAt = window.resetsAt {
                    text += " (\(Self.resetDescription(at: resetsAt, now: now)))"
                }
                return text
            }
            let detail = parts.isEmpty ? "no data" : parts.joined(separator: ", ")
            let freshness = Self.freshness(of: provider, now: now)
            return freshness.isEmpty ? "\(provider.name): \(detail)" : "\(provider.name): \(detail). \(freshness)"
        }.joined(separator: "\n")
    }
}

// MARK: - Orca agents

/// Words and sentences for the usage panel's AGENTS section: what it draws, its hover previews and what VoiceOver
/// reads. Workspace names appear only in the previews and the spoken text, never in what is drawn.
public enum DockAgentsFormatting {
    /// How many attention items the section's summary names before it says "and N more".
    public static let summaryItemLimit = 3

    /// The agent kind as drawn and spoken.
    public static func kindName(_ kind: OrcaAgentKind) -> String {
        switch kind {
        case .claude: "Claude"
        case .codex: "Codex"
        case .other: "Agent"
        }
    }

    /// The single word drawn on an attention row. Empty for states that never need attention.
    public static func stateWord(_ state: OrcaAgentState) -> String {
        switch state {
        case .needsAnswer: "asks"
        case .needsApproval: "approve"
        case .failed: "failed"
        case .stopped: "stopped"
        case .working, .monitoring, .finished, .unknown: ""
        }
    }

    /// The state in words, after the agent kind: "Claude asks a question".
    public static func statePhrase(_ state: OrcaAgentState) -> String {
        switch state {
        case .needsAnswer: "asks a question"
        case .needsApproval: "wants approval"
        case .failed: "failed"
        case .stopped: "stopped"
        case .working: "is working"
        case .monitoring: "is monitoring a job"
        case .finished: "finished"
        case .unknown: "is in a state Token Bar does not know"
        }
    }

    /// "Workspace (Project)", or just the workspace when the two names match.
    public static func workspaceLabel(_ workspace: OrcaWorkspaceRef) -> String {
        let name = workspace.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        let project = workspace.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        if name.isEmpty { return project.isEmpty ? "an unnamed workspace" : project }
        if project.isEmpty || project.caseInsensitiveCompare(name) == .orderedSame { return name }
        return "\(name) (\(project))"
    }

    /// A short duration for drawing: `<1m`, `12m`, `1h 5m`, `2d 3h`.
    public static func shortDuration(_ interval: TimeInterval) -> String {
        guard interval >= 60 else { return "<1m" }
        let now = Date(timeIntervalSinceReferenceDate: 0)
        return DockUsageFormatting.countdown(to: now.addingTimeInterval(interval), now: now)
    }

    /// A duration in words: `under a minute`, `3 min`, `1 hr 5 min`, `2 days`.
    public static func spokenDuration(_ interval: TimeInterval) -> String {
        let minutes = Int(max(0, interval) / 60)
        if minutes < 1 { return "under a minute" }
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        if hours < 24 {
            let rest = minutes % 60
            return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
        }
        let days = hours / 24
        return days == 1 ? "1 day" : "\(days) days"
    }

    /// How long the agent has been in its state: "waiting 3 min", "failed 12 min ago". Nil when unknown.
    public static func waitDescription(for agent: OrcaAgent, now: Date = Date()) -> String? {
        guard let since = agent.since else { return nil }
        let interval = now.timeIntervalSince(since)
        switch agent.state {
        case .needsAnswer, .needsApproval: return "waiting \(self.spokenDuration(interval))"
        case .failed: return "failed \(self.spokenAgo(interval))"
        case .stopped: return "stopped \(self.spokenAgo(interval))"
        case .working, .monitoring, .finished, .unknown: return "for \(self.spokenDuration(interval))"
        }
    }

    private static func spokenAgo(_ interval: TimeInterval) -> String {
        interval < 60 ? "just now" : "\(self.spokenDuration(interval)) ago"
    }

    /// One attention item in a sentence: "Claude asks a question in Alpha (Project), waiting 3 min".
    public static func attentionSentence(for agent: OrcaAgent, now: Date = Date()) -> String {
        var text = "\(self.kindName(agent.kind)) \(self.statePhrase(agent.state)) in "
            + self.workspaceLabel(agent.workspace)
        if let wait = self.waitDescription(for: agent, now: now) {
            text += ", \(wait)"
        }
        return text
    }

    /// The hover preview for one attention row: what, where, and for how long.
    public static func attentionPreview(for agent: OrcaAgent, now: Date = Date()) -> String {
        var lines = ["\(self.kindName(agent.kind)) \(self.statePhrase(agent.state))"]
        lines.append(self.workspaceLabel(agent.workspace))
        if let wait = self.waitDescription(for: agent, now: now) {
            lines.append(wait.prefix(1).uppercased() + wait.dropFirst())
        }
        if case .chat = agent.surface, agent.state.needsUser {
            lines.append("Opens its workspace in Orca")
        }
        return lines.joined(separator: "\n")
    }

    /// "need you" when every item waits on the user, otherwise "need attention"; singular for one.
    public static func attentionVerb(for agents: [OrcaAgent]) -> String {
        let one = agents.count == 1
        if agents.allSatisfy(\.state.needsUser) {
            return one ? "needs you" : "need you"
        }
        return one ? "needs attention" : "need attention"
    }

    /// The hover preview for the "+N more" row: the items it stands for.
    public static func morePreview(for hidden: [OrcaAgent], now: Date = Date()) -> String {
        guard !hidden.isEmpty else { return "" }
        let limit = 5
        var lines = ["\(hidden.count) more \(self.attentionVerb(for: hidden)):"]
        lines += hidden.prefix(limit).map { self.attentionSentence(for: $0, now: now) }
        if hidden.count > limit {
            lines.append("and \(hidden.count - limit) more")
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
            guard left > 0 else { return ("resuming", "…") }
            let text = self.shortDuration(max(60, left))
            return ("\(text) left", text)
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
            return "Pausing agents…"
        case .resuming:
            return "Resuming agents…"
        case let .failed(message):
            let detail = message.trimmingCharacters(in: .whitespacesAndNewlines)
            return detail.isEmpty ? "Pause problem." : "Pause problem: \(detail)"
        case let .paused(since, resumesAt, agentCount):
            let frozen = agentCount == 1 ? "1 agent frozen" : "\(agentCount) agents frozen"
            let elapsed = self.spokenDuration(now.timeIntervalSince(since))
            if let resumesAt {
                let left = resumesAt.timeIntervalSince(now)
                let resume = left > 0 ? "resumes in \(self.spokenDuration(max(60, left)))" : "resuming now"
                return "Agents paused for \(elapsed): \(frozen); \(resume)."
            }
            if self.isPauseReminderDue(pause, now: now) {
                return "Agents still paused after \(elapsed): \(frozen). Resume when you are ready."
            }
            return "Agents paused for \(elapsed): \(frozen), until you resume."
        }
    }

    /// Active count and today's peak in a sentence: "7 agents active, peak 12 today."
    public static func countsSentence(active: Int, peak: Int) -> String {
        let activeText = switch active {
        case 0: "no agents active"
        case 1: "1 agent active"
        default: "\(active) agents active"
        }
        return peak > 0 ? "\(activeText), peak \(peak) today." : "\(activeText)."
    }

    /// The section's hover preview and spoken text: the pause, the counts, and the first few attention items
    /// with their workspaces.
    public static func summary(for agents: DockAgentsSummary, now: Date = Date()) -> String {
        var lines: [String] = []
        if let pause = self.pauseSentence(agents.pause, now: now) {
            lines.append(pause)
        }
        let peakText = agents.peakToday > 0 ? " Peak \(agents.peakToday) today." : ""
        switch agents.status {
        case .notInstalled:
            lines.append("Orca is not installed.")
            return lines.joined(separator: "\n")
        case .notRunning:
            lines.append("Orca is not running.\(peakText)")
            return lines.joined(separator: "\n")
        case .formatChanged:
            lines.append("Orca changed its data format, so agent activity cannot be read.\(peakText)")
            return lines.joined(separator: "\n")
        case .unreachable:
            let age = DockUsageFormatting.age(since: agents.takenAt, now: now)
            lines.append("Orca is not responding. As of \(age): "
                + self.countsSentence(active: agents.activeCount, peak: agents.peakToday))
        case .ready:
            lines.append("Orca: " + self.countsSentence(active: agents.activeCount, peak: agents.peakToday))
        }

        let attention = agents.attention
        if !attention.isEmpty {
            var items = attention.prefix(self.summaryItemLimit).map { self.attentionSentence(for: $0, now: now) }
            if attention.count > self.summaryItemLimit {
                items.append("and \(attention.count - self.summaryItemLimit) more")
            }
            lines.append("\(attention.count) \(self.attentionVerb(for: attention)): " + items.joined(separator: "; ")
                + ".")
        }
        return lines.joined(separator: "\n")
    }
}
