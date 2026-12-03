import AppKit

// MARK: - Pause menu

/// What the pause menu's commands do. The app supplies them; the menu never signals anything itself.
public struct AgentPauseMenuActions {
    public var pause: @MainActor (AgentPauseDuration) -> Void
    public var resume: @MainActor () -> Void

    public init(pause: @escaping @MainActor (AgentPauseDuration) -> Void, resume: @escaping @MainActor () -> Void) {
        self.pause = pause
        self.resume = resume
    }
}

/// Builds the menu behind the AGENTS section's pause glyph and "Pause All Agents…". It is the confirmation step: it
/// lists what would be frozen and its cost, then offers the durations. While paused it offers Resume instead.
@MainActor
public enum AgentPauseMenu {
    /// Target rows shown before the rest collapse into "… N more", so the menu fits above the Dock.
    static let maximumTargetRows = 6

    /// The choices as listed: until the user resumes (the default, first by position), then the timed pauses, shortest
    /// first.
    static var durations: [AgentPauseDuration] {
        let minutes = AgentPauseDuration.menuChoices.compactMap { choice -> Int? in
            guard case let .minutes(minutes) = choice else { return nil }
            return minutes
        }
        return [.untilResumed] + minutes.sorted().map { .minutes($0) }
    }

    public static var explanation: String { DockAgentsText.string("dock_agents_pause_explanation") }

    /// - Parameters:
    ///   - plan: What a pause would freeze now. Ignored unless `state` is `.running`. Nil while it is still being
    ///     measured: the menu then opens at once with a "Checking agents…" line and disabled durations, and
    ///     ``update(_:state:plan:now:text:actions:)`` fills it in.
    public static func make(
        state: AgentPauseState,
        plan: AgentPausePlan?,
        now: Date = Date(),
        unavailableReason: String? = nil,
                actions: AgentPauseMenuActions)
        -> NSMenu
    {
        let menu = NSMenu(title: DockAgentsText.string("dock_agents_pause_title"))
        menu.autoenablesItems = false
        self.fill(menu, state: state, plan: plan, now: now, unavailableReason: unavailableReason, actions: actions)
        return menu
    }

    /// Rebuilds an open menu, for example once the plan has been measured.
    public static func update(
        _ menu: NSMenu,
        state: AgentPauseState,
        plan: AgentPausePlan?,
        now: Date = Date(),
        unavailableReason: String? = nil,
                actions: AgentPauseMenuActions)
    {
        menu.removeAllItems()
        self.fill(menu, state: state, plan: plan, now: now, unavailableReason: unavailableReason, actions: actions)
    }

    private static func fill(
        _ menu: NSMenu,
        state: AgentPauseState,
        plan: AgentPausePlan?,
        now: Date,
        unavailableReason: String?,
        actions: AgentPauseMenuActions)
    {
        switch state {
        case .running:
            self.addPlan(plan, to: menu, unavailableReason: unavailableReason, actions: actions)
        case .paused, .failed:
            self.addResume(state, to: menu, now: now, actions: actions)
        case .pausing, .resuming:
            menu.addItem(AgentMenuParts.note(self.statusLine(state, now: now) ?? ""))
        }
        AgentMenuParts.layOutReadOnlyItems(in: menu)
    }

    /// - Parameter unavailableReason: Why pausing cannot start at all (a build without the crash helper); the plan
    ///   still shows, and the durations stay disabled.
    private static func addPlan(
        _ plan: AgentPausePlan?,
        to menu: NSMenu,
        unavailableReason: String?,
        actions: AgentPauseMenuActions)
    {
        menu.addItem(AgentMenuParts.note(plan.map(self.header) ?? DockAgentsText.string("dock_agents_pause_checking")))
        if let unavailableReason {
            menu.addItem(AgentMenuParts.note(unavailableReason, isDetail: true))
        }
        let canPause = !(plan?.targets.isEmpty ?? true) && unavailableReason == nil
        if let plan, canPause {
            for (label, value) in self.targetRows(plan) {
                menu.addItem(AgentMenuParts.row(label, value, isDetail: true))
            }
            if plan.midTurnCount > 0 {
                menu.addItem(AgentMenuParts.note(self.midTurnWarning(plan.midTurnCount), isDetail: true))
            }
        }
        menu.addItem(.separator())
        for duration in self.durations {
            let item = DockMenuItem(title: self.title(for: duration)) {
                actions.pause(duration)
            }
            item.isEnabled = canPause
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(AgentMenuParts.note(self.explanation, isDetail: true))
    }

    private static func addResume(
        _ state: AgentPauseState,
        to menu: NSMenu,
        now: Date,
        actions: AgentPauseMenuActions)
    {
        if let line = self.statusLine(state, now: now) {
            menu.addItem(AgentMenuParts.note(line))
        }
        // An untimed pause needs no reminder line here: the status line above already says how long it has lasted.
        if case let .paused(_, resumesAt?, _) = state {
            let time = AgentMenuFormatting.time(resumesAt)
            menu.addItem(AgentMenuParts.note(
                DockAgentsText.format("dock_agents_pause_resumes_at", time), isDetail: true))
        }
        menu.addItem(.separator())
        menu.addItem(DockMenuItem(title: DockAgentsText.string("dock_agents_menu_resume_all")) {
            actions.resume()
        })
    }

    // MARK: - Text

    /// "Pause 9 agents · 720% CPU · 7.6 GB", or why nothing can be paused.
    static func header(_ plan: AgentPausePlan) -> String {
        guard !plan.targets.isEmpty else { return DockAgentsText.string("dock_agents_pause_none") }
        return DockAgentsText.format(
            "dock_agents_pause_header",
            DockAgentsText.plural("dock_agents_pause_count", count: plan.targets.count),
            AgentMenuFormatting.cpu(plan.totalCPUPercent),
            AgentMenuFormatting.memory(plan.totalResidentBytes))
    }

    /// Shown when some targets look mid-reply (`AgentPausePlan.midTurnCount`): freezing a streaming reply for more
    /// than a few minutes can end it with an API error once resumed, and Orca then marks the agent failed.
    static func midTurnWarning(_ count: Int) -> String {
        DockAgentsText.plural("dock_agents_mid_reply", count: count)
    }

    /// The busiest trees first: "Workspace · Claude" with "330% CPU · 3.0 GB". More than the limit collapse into a
    /// final "… N more" row, so the list never takes more than `maximumTargetRows` lines.
    static func targetRows(_ plan: AgentPausePlan) -> [(label: String, value: String)] {
        let sorted = plan.targets.sorted { lhs, rhs in
            if lhs.cpuPercent != rhs.cpuPercent { return lhs.cpuPercent > rhs.cpuPercent }
            return lhs.residentBytes > rhs.residentBytes
        }
        let limit = self.maximumTargetRows
        let shown = sorted.count > limit ? Array(sorted.prefix(limit - 1)) : sorted
        var rows = shown.map { target in
            (label: self.label(for: target),
             value: AgentMenuFormatting.cpu(target.cpuPercent) + " · "
                 + AgentMenuFormatting.memory(target.residentBytes))
        }
        if sorted.count > shown.count {
            rows.append((label: DockAgentsText.format("dock_agents_pause_more_targets", sorted.count - shown.count),
                         value: ""))
        }
        return rows
    }

    static func label(for target: AgentPauseTarget) -> String {
        let kind = DockAgentsFormatting.kindName(target.kind)
        let surface = target.isTerminalAgent ? DockAgentsText.format("dock_agents_kind_in_terminal", kind) : kind
        let workspace = target.workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return workspace.isEmpty ? surface : "\(workspace) · \(surface)"
    }

    /// "Pause Until I Resume", "Pause for 45 Minutes", "Pause for 1 Hour".
    public static func title(for duration: AgentPauseDuration) -> String {
        switch duration {
        case .untilResumed:
            return DockAgentsText.string("dock_agents_pause_until_resumed")
        case let .minutes(minutes):
            if minutes >= 60, minutes % 60 == 0 {
                return DockAgentsText.plural("dock_agents_pause_for_hours", count: minutes / 60)
            }
            return DockAgentsText.plural("dock_agents_pause_for_minutes", count: minutes)
        }
    }

    /// One line on the pause state for the Agents and pause menus: "9 agents paused for 12 min". Nil while running.
    public static func statusLine(_ state: AgentPauseState, now: Date) -> String? {
        switch state {
        case .running:
            return nil
        case .pausing:
            return DockAgentsText.string("dock_agents_pausing_sentence")
        case .resuming:
            return DockAgentsText.string("dock_agents_resuming_sentence")
        case let .paused(since, _, count):
            return DockAgentsText.format(
                "dock_agents_paused_for",
                DockAgentsText.plural("dock_agents_paused_count", count: count),
                AgentMenuFormatting.duration(now.timeIntervalSince(since)))
        case let .failed(message):
            return message.isEmpty ? DockAgentsText.string("dock_agents_pause_did_not_finish") : message
        }
    }
}

// MARK: - Reminder

/// The gentle reminder an untimed pause earns after `AgentPauseDuration.reminderAfter`. Timed pauses end on their
/// own, so they never remind.
public enum AgentPauseReminder {
    public static func isDue(_ state: AgentPauseState, now: Date) -> Bool {
        guard case let .paused(since, resumesAt, _) = state, resumesAt == nil else { return false }
        return now.timeIntervalSince(since) >= AgentPauseDuration.reminderAfter
    }

    /// When the reminder becomes due, or nil when this state never reminds.
    public static func dueDate(_ state: AgentPauseState) -> Date? {
        guard case let .paused(since, resumesAt, _) = state, resumesAt == nil else { return nil }
        return since.addingTimeInterval(AgentPauseDuration.reminderAfter)
    }

    public static func text(since: Date, now: Date) -> String {
        DockAgentsText.format("dock_agents_pause_reminder", AgentMenuFormatting.duration(now.timeIntervalSince(since)))
    }
}

// MARK: - Quitting while paused

/// What a deliberate quit does while agents may be frozen. Agents must never stay frozen without the panel saying
/// so, so Token Bar asks first whenever a pause could still hold anything.
public enum AgentQuitPrompt {
    public enum Choice: Equatable, Sendable {
        case resumeAndQuit
        case keepPausedAndQuit
        case cancel
    }

    /// True when quitting could leave agents frozen: paused, part-way through pausing, or after a pause or resume
    /// that did not finish.
    public static func isNeeded(for state: AgentPauseState) -> Bool {
        switch state {
        case .paused, .pausing, .failed: true
        case .running, .resuming: false
        }
    }

    /// The alert's buttons are Resume and Quit, Keep Paused and Quit, then Cancel, in that order.
    public static func choice(for response: NSApplication.ModalResponse) -> Choice {
        switch response {
        case .alertFirstButtonReturn: .resumeAndQuit
        case .alertSecondButtonReturn: .keepPausedAndQuit
        default: .cancel
        }
    }
}

/// Optional for a pause engine: told when the user quits Token Bar on purpose and keeps agents paused, so its crash
/// helper does not mistake the quit for a crash and resume them a minute later. It returns false when that choice
/// could not be recorded; the app then asks before quitting, because the helper would resume the agents.
public protocol AgentPauseQuitHandling: AnyObject, Sendable {
    func keepPausedForQuit() async -> Bool
}
