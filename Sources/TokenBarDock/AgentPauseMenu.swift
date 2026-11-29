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

    public static let explanation = "Pausing frees CPU at once. Memory is freed as the Mac needs it. "
        + "When agents resume, some work in progress may time out and retry."

    /// - Parameters:
    ///   - plan: What a pause would freeze now. Ignored unless `state` is `.running`.
    public static func make(
        state: AgentPauseState,
        plan: AgentPausePlan,
        now: Date = Date(),
        actions: AgentPauseMenuActions)
        -> NSMenu
    {
        let menu = NSMenu(title: "Pause All Agents")
        menu.autoenablesItems = false
        switch state {
        case .running:
            self.addPlan(plan, to: menu, actions: actions)
        case .paused, .failed:
            self.addResume(state, to: menu, now: now, actions: actions)
        case .pausing, .resuming:
            menu.addItem(AgentMenuParts.note(state == .pausing ? "Pausing agents…" : "Resuming agents…"))
        }
        AgentMenuParts.layOutReadOnlyItems(in: menu)
        return menu
    }

    private static func addPlan(_ plan: AgentPausePlan, to menu: NSMenu, actions: AgentPauseMenuActions) {
        menu.addItem(AgentMenuParts.note(self.header(plan)))
        let canPause = !plan.targets.isEmpty
        if canPause {
            for (label, value) in self.targetRows(plan) {
                menu.addItem(AgentMenuParts.row(label, value, isDetail: true))
            }
        }
        menu.addItem(.separator())
        for (index, duration) in AgentPauseDuration.menuChoices.enumerated() {
            let item = DockMenuItem(title: self.title(for: duration)) {
                actions.pause(duration)
            }
            if index == 0 {
                AgentMenuParts.setSubtitle("Default", of: item)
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
        if case let .paused(since, resumesAt, _) = state {
            if let resumesAt {
                let time = AgentMenuFormatting.time(resumesAt)
                menu.addItem(AgentMenuParts.note("Resumes on its own at \(time)", isDetail: true))
            } else if AgentPauseReminder.isDue(state, now: now) {
                menu.addItem(AgentMenuParts.note(AgentPauseReminder.text(since: since, now: now), isDetail: true))
            }
        }
        menu.addItem(.separator())
        menu.addItem(DockMenuItem(title: "Resume All Agents") {
            actions.resume()
        })
    }

    // MARK: - Text

    /// "Pause 9 agents · 720% CPU · 7.6 GB", or why nothing can be paused.
    static func header(_ plan: AgentPausePlan) -> String {
        guard !plan.targets.isEmpty else { return "No Orca agents are running" }
        let count = plan.targets.count
        return "Pause \(count) \(count == 1 ? "agent" : "agents") · \(AgentMenuFormatting.cpu(plan.totalCPUPercent))"
            + " · \(AgentMenuFormatting.memory(plan.totalResidentBytes))"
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
            rows.append((label: "… \(sorted.count - shown.count) more", value: ""))
        }
        return rows
    }

    static func label(for target: AgentPauseTarget) -> String {
        let kind = switch target.kind {
        case .claude: "Claude"
        case .codex: "Codex"
        case .other: "Agent"
        }
        let surface = target.isTerminalAgent ? "\(kind) in a terminal" : kind
        let workspace = target.workspaceName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return workspace.isEmpty ? surface : "\(workspace) · \(surface)"
    }

    /// "Pause Until I Resume", "Pause for 45 Minutes", "Pause for 1 Hour".
    public static func title(for duration: AgentPauseDuration) -> String {
        switch duration {
        case .untilResumed:
            return "Pause Until I Resume"
        case let .minutes(minutes):
            if minutes >= 60, minutes % 60 == 0 {
                let hours = minutes / 60
                return "Pause for \(hours) \(hours == 1 ? "Hour" : "Hours")"
            }
            return "Pause for \(minutes) \(minutes == 1 ? "Minute" : "Minutes")"
        }
    }

    /// One line on the pause state for the Agents and pause menus: "9 agents paused for 12 min". Nil while running.
    public static func statusLine(_ state: AgentPauseState, now: Date) -> String? {
        switch state {
        case .running:
            return nil
        case .pausing:
            return "Pausing agents…"
        case .resuming:
            return "Resuming agents…"
        case let .paused(since, _, count):
            let agents = count == 1 ? "1 agent" : "\(count) agents"
            return "\(agents) paused for \(AgentMenuFormatting.duration(now.timeIntervalSince(since)))"
        case let .failed(message):
            return message.isEmpty ? "Pausing or resuming did not finish" : message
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
        "Still paused after \(AgentMenuFormatting.duration(now.timeIntervalSince(since))). Resume when you're ready."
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
/// helper does not mistake the quit for a crash and resume them a minute later.
public protocol AgentPauseQuitHandling: AnyObject, Sendable {
    func keepPausedAfterQuit() async
}
