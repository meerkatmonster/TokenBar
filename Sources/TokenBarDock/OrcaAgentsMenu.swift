import AppKit

// MARK: - Agents menu

/// What the Agents menu's commands do. The app supplies them; the menu itself never touches Orca or the pause engine.
public struct OrcaAgentsMenuActions {
    /// Opens the agent's exact terminal, or its workspace for a chat.
    public var open: @MainActor (OrcaAgent) -> Void
    /// Shows the pause menu, which lists what would be paused and asks for how long.
    public var pauseAll: @MainActor () -> Void
    public var resumeAll: @MainActor () -> Void
    public var openOrca: @MainActor () -> Void
    public var openSettings: @MainActor () -> Void

    public init(
        open: @escaping @MainActor (OrcaAgent) -> Void,
        pauseAll: @escaping @MainActor () -> Void,
        resumeAll: @escaping @MainActor () -> Void,
        openOrca: @escaping @MainActor () -> Void,
        openSettings: @escaping @MainActor () -> Void)
    {
        self.open = open
        self.pauseAll = pauseAll
        self.resumeAll = resumeAll
        self.openOrca = openOrca
        self.openSettings = openSettings
    }
}

/// Builds the menu shown when the usage panel's AGENTS section is clicked: what is active, what needs the user, and
/// the commands to open Orca or pause every agent.
///
/// Rows are standard menu items, so VoiceOver reads their titles and subtitles. Only workspace and project names,
/// the agent's kind and a state word appear: Token Bar's model has no field for prompts or replies.
@MainActor
public enum OrcaAgentsMenu {
    /// Rows shown per section before the rest move into a "more" submenu, so the menu fits above the Dock.
    static let rowsPerSection = 6

    public static let footer = "Peak counts while Token Bar is running"
    static let opensWorkspace = "Opens the workspace"

    public static func make(
        snapshot: OrcaAgentsSnapshot,
        peak: OrcaAgentsPeak,
        pause: AgentPauseState,
        includesEnded: Bool = true,
        now: Date = Date(),
        actions: OrcaAgentsMenuActions)
        -> NSMenu
    {
        let menu = NSMenu(title: "Orca Agents")
        menu.autoenablesItems = false
        self.fill(
            menu,
            snapshot: snapshot,
            peak: peak,
            pause: pause,
            includesEnded: includesEnded,
            now: now,
            actions: actions)
        return menu
    }

    /// Rebuilds an open menu with newer figures. Callers skip it when nothing shown has changed, so an open submenu is
    /// not closed for nothing.
    public static func update(
        _ menu: NSMenu,
        snapshot: OrcaAgentsSnapshot,
        peak: OrcaAgentsPeak,
        pause: AgentPauseState,
        includesEnded: Bool = true,
        now: Date = Date(),
        actions: OrcaAgentsMenuActions)
    {
        menu.removeAllItems()
        self.fill(
            menu,
            snapshot: snapshot,
            peak: peak,
            pause: pause,
            includesEnded: includesEnded,
            now: now,
            actions: actions)
    }

    private static func fill(
        _ menu: NSMenu,
        snapshot: OrcaAgentsSnapshot,
        peak: OrcaAgentsPeak,
        pause: AgentPauseState,
        includesEnded: Bool,
        now: Date,
        actions: OrcaAgentsMenuActions)
    {
        menu.addItem(.sectionHeader(title: "Orca Agents"))
        for line in self.statusLines(snapshot: snapshot, peak: peak, now: now) {
            menu.addItem(AgentMenuParts.note(line))
        }
        if let line = AgentPauseMenu.statusLine(pause, now: now) {
            menu.addItem(AgentMenuParts.note(line))
        }

        // A stale reading from before Orca stopped answering is still worth showing; nothing at all is not.
        let showsAgents = snapshot.status == .ready || (snapshot.status == .unreachable && !snapshot.agents.isEmpty)
        if showsAgents {
            let attention = snapshot.attention
            let needsYou = attention.filter(\.state.needsUser)
            let ended = includesEnded ? attention.filter(\.state.endedBadly) : []
            if !needsYou.isEmpty {
                menu.addItem(.separator())
                menu.addItem(.sectionHeader(title: "Needs You (\(needsYou.count))"))
                self.addRows(for: needsYou, to: menu, now: now, actions: actions)
            }
            if !ended.isEmpty {
                menu.addItem(.separator())
                menu.addItem(.sectionHeader(title: "Failed or Stopped (\(ended.count))"))
                self.addRows(for: ended, to: menu, now: now, actions: actions)
            }
            if needsYou.isEmpty, ended.isEmpty, snapshot.status == .ready {
                menu.addItem(AgentMenuParts.note("Nothing needs you", isDetail: true))
            }

            let working = snapshot.agents.filter { $0.state == .working || $0.state == .monitoring }
            menu.addItem(.separator())
            menu.addItem(self.workingItem(working, now: now, actions: actions))
        }

        menu.addItem(.separator())
        for item in self.pauseItems(pause, actions: actions) {
            menu.addItem(item)
        }
        menu.addItem(DockMenuItem(title: "Open Orca") {
            actions.openOrca()
        })
        menu.addItem(DockMenuItem(title: "Agent Settings…") {
            actions.openSettings()
        })
        menu.addItem(.separator())
        let footer = NSMenuItem(title: self.footer, action: nil, keyEquivalent: "")
        footer.isEnabled = false
        menu.addItem(footer)
        AgentMenuParts.layOutReadOnlyItems(in: menu)
    }

    // MARK: - Sections

    /// "7 active now · peak today 12 at 14:05", or why there is no count.
    static func statusLines(snapshot: OrcaAgentsSnapshot, peak: OrcaAgentsPeak, now: Date) -> [String] {
        let peakText = self.peakText(peak)
        switch snapshot.status {
        case .ready:
            return ["\(snapshot.activeCount) active now · \(peakText)"]
        case .unreachable:
            let age = AgentMenuFormatting.ago(since: snapshot.takenAt, now: now)
            return ["Orca is not answering", "Last reading \(age): \(snapshot.activeCount) active · \(peakText)"]
        case .notRunning:
            return ["Orca is not running", peak.count > 0 ? peakText.capitalizedFirst : nil].compactMap(\.self)
        case .formatChanged:
            return ["Orca changed how it reports agents", "Token Bar can't read them until it is updated"]
        case .notInstalled:
            return ["Orca is not installed"]
        }
    }

    static func peakText(_ peak: OrcaAgentsPeak) -> String {
        guard let at = peak.at, peak.count > 0 else { return "peak today \(peak.count)" }
        return "peak today \(peak.count) at \(AgentMenuFormatting.time(at))"
    }

    private static func addRows(
        for agents: [OrcaAgent],
        to menu: NSMenu,
        now: Date,
        actions: OrcaAgentsMenuActions)
    {
        let shown = agents.count > self.rowsPerSection ? Array(agents.prefix(self.rowsPerSection - 1)) : agents
        for agent in shown {
            menu.addItem(self.row(for: agent, now: now, actions: actions))
        }
        let rest = agents.dropFirst(shown.count)
        guard !rest.isEmpty else { return }
        let more = NSMenuItem(title: "\(rest.count) More", action: nil, keyEquivalent: "")
        let submenu = NSMenu(title: more.title)
        submenu.autoenablesItems = false
        for agent in rest {
            submenu.addItem(self.row(for: agent, now: now, actions: actions))
        }
        more.submenu = submenu
        menu.addItem(more)
    }

    /// The Working submenu, its agents grouped under their workspace.
    private static func workingItem(_ agents: [OrcaAgent], now: Date, actions: OrcaAgentsMenuActions) -> NSMenuItem {
        let item = NSMenuItem(title: "Working (\(agents.count))", action: nil, keyEquivalent: "")
        guard !agents.isEmpty else {
            item.isEnabled = false
            return item
        }
        let submenu = NSMenu(title: "Working")
        submenu.autoenablesItems = false
        for group in self.groupedByWorkspace(agents) {
            if submenu.numberOfItems > 0 {
                submenu.addItem(.separator())
            }
            submenu.addItem(.sectionHeader(title: Self.location(group.workspace)))
            for agent in group.agents {
                submenu.addItem(self.row(for: agent, now: now, includesLocation: false, actions: actions))
            }
        }
        item.submenu = submenu
        return item
    }

    /// Workspaces in name order; agents within one keep the order they started in their current state.
    static func groupedByWorkspace(_ agents: [OrcaAgent]) -> [(workspace: OrcaWorkspaceRef, agents: [OrcaAgent])] {
        var order: [OrcaWorkspaceRef] = []
        var groups: [OrcaWorkspaceRef: [OrcaAgent]] = [:]
        for agent in agents {
            if groups[agent.workspace] == nil {
                order.append(agent.workspace)
            }
            groups[agent.workspace, default: []].append(agent)
        }
        return order
            .sorted { self.location($0).localizedStandardCompare(self.location($1)) == .orderedAscending }
            .map { workspace in
                let agents = (groups[workspace] ?? []).sorted {
                    ($0.since ?? .distantFuture) < ($1.since ?? .distantFuture)
                }
                return (workspace, agents)
            }
    }

    private static func pauseItems(_ pause: AgentPauseState, actions: OrcaAgentsMenuActions) -> [NSMenuItem] {
        switch pause {
        case .running:
            return [DockMenuItem(title: "Pause All Agents…") { actions.pauseAll() }]
        case .paused, .failed:
            // A failed pause or resume may have left some agents frozen; resuming is always safe.
            return [DockMenuItem(title: "Resume All Agents") { actions.resumeAll() }]
        case .pausing, .resuming:
            let item = NSMenuItem(
                title: pause == .pausing ? "Pausing Agents…" : "Resuming Agents…",
                action: nil,
                keyEquivalent: "")
            item.isEnabled = false
            return [item]
        }
    }

    // MARK: - Rows

    /// One agent: where it runs as the title, then its kind, state and how long ago that began. A chat also says
    /// that the click opens its workspace, since Orca has no external route to the chat tab itself yet.
    static func row(
        for agent: OrcaAgent,
        now: Date,
        includesLocation: Bool = true,
        actions: OrcaAgentsMenuActions)
        -> NSMenuItem
    {
        let detail = self.detail(for: agent, now: now)
        let title = includesLocation ? self.location(agent.workspace) : detail
        let item = DockMenuItem(title: title) {
            actions.open(agent)
        }
        let opensWorkspace = agent.surface == .chat ? [Self.opensWorkspace] : []
        let subtitle = (includesLocation ? [detail] : []) + opensWorkspace
        AgentMenuParts.setSubtitle(subtitle.joined(separator: "\n"), of: item)
        item.image = self.marker(for: agent.state)
        item.toolTip = ([self.location(agent.workspace), detail] + opensWorkspace).joined(separator: " — ")
        item.representedObject = agent.id
        return item
    }

    /// "Claude asks a question · 3 min ago".
    static func detail(for agent: OrcaAgent, now: Date) -> String {
        var text = "\(self.kindName(agent)) \(self.stateWords(agent.state))"
        if let since = agent.since {
            text += " · \(AgentMenuFormatting.ago(since: since, now: now))"
        }
        return text
    }

    /// "Project / workspace", or just one of them when they are the same (a project's main checkout).
    static func location(_ workspace: OrcaWorkspaceRef) -> String {
        let project = workspace.projectName.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = workspace.displayName.trimmingCharacters(in: .whitespacesAndNewlines)
        if project.isEmpty || project == name { return name.isEmpty ? "Workspace" : name }
        if name.isEmpty { return project }
        return "\(project) / \(name)"
    }

    static func kindName(_ agent: OrcaAgent) -> String {
        let kind = switch agent.kind {
        case .claude: "Claude"
        case .codex: "Codex"
        case .other: "Agent"
        }
        return agent.isOrchestrationWorker ? "\(kind) worker" : kind
    }

    static func stateWords(_ state: OrcaAgentState) -> String {
        switch state {
        case .working: "working"
        case .monitoring: "waiting on a job"
        case .needsApproval: "wants approval"
        case .needsAnswer: "asks a question"
        case .failed: "failed"
        case .stopped: "stopped"
        case .finished: "finished"
        case .unknown: "in an unknown state"
        }
    }

    /// A small dot in the panel's colours. The row's words carry the meaning, so the dot is decoration only.
    private static func marker(for state: OrcaAgentState) -> NSImage? {
        let color: NSColor = switch state {
        case .needsApproval, .needsAnswer: .systemOrange
        case .failed: .systemRed
        case .stopped, .finished, .unknown: .tertiaryLabelColor
        case .working, .monitoring: .systemGreen
        }
        let configuration = NSImage.SymbolConfiguration(pointSize: 8, weight: .regular)
            .applying(NSImage.SymbolConfiguration(paletteColors: [color]))
        return NSImage(systemSymbolName: "circle.fill", accessibilityDescription: nil)?
            .withSymbolConfiguration(configuration)
    }
}

// MARK: - Shared menu parts

/// Read-only lines drawn at full contrast, shared by the Agents and pause menus. They reuse the widget menu's
/// read-only items, so both menus look the same as the one beside the widgets.
@MainActor
enum AgentMenuParts {
    /// A full-width line of text, wrapped so a sentence does not stretch the menu.
    static func note(_ text: String, isDetail: Bool = false) -> NSMenuItem {
        SystemStatsReadOnlyItem(.note(SystemStatsMenu.wrapped(text), isDetail: isDetail))
    }

    /// A label with its value right-aligned in the menu's value column.
    static func row(_ label: String, _ value: String, isDetail: Bool = false) -> NSMenuItem {
        SystemStatsReadOnlyItem(.row(SystemStatsMenuRow(label: label, value: value, isDetail: isDetail)))
    }

    /// The second line of a command row. Before macOS 14.4, which has no menu subtitles, it joins the title.
    static func setSubtitle(_ subtitle: String, of item: NSMenuItem) {
        guard !subtitle.isEmpty else { return }
        if #available(macOS 14.4, *) {
            item.subtitle = subtitle
        } else {
            item.title += " — " + subtitle.replacingOccurrences(of: "\n", with: " · ")
        }
    }

    static func layOutReadOnlyItems(in menu: NSMenu) {
        let items = menu.items.compactMap { $0 as? SystemStatsReadOnlyItem }
        let layout = SystemStatsRowLayout(rows: items.compactMap(\.row))
        for item in items {
            item.view = switch item.content {
            case let .row(row): SystemStatsReadOnlyView(row: row, layout: layout)
            case let .note(text, isDetail): SystemStatsReadOnlyView(note: text, isDetail: isDetail)
            }
        }
    }
}

// MARK: - Formatting

enum AgentMenuFormatting {
    /// "just now", "3 min ago", "2 hr ago", "3 days ago". Spelled out, so VoiceOver does not read "3m" as metres.
    static func ago(since: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(since))
        if seconds < 60 { return "just now" }
        return "\(self.duration(seconds)) ago"
    }

    /// "less than a minute", "12 min", "1 hr 5 min", "2 hr", "3 days".
    static func duration(_ seconds: TimeInterval) -> String {
        let minutes = Int(max(0, seconds) / 60)
        if minutes < 1 { return "less than a minute" }
        if minutes < 60 { return "\(minutes) min" }
        let hours = minutes / 60
        if hours < 24 {
            let rest = minutes % 60
            return rest == 0 ? "\(hours) hr" : "\(hours) hr \(rest) min"
        }
        let days = hours / 24
        return days == 1 ? "1 day" : "\(days) days"
    }

    /// The user's own short time format, such as "14:05" or "2:05 PM".
    static func time(_ date: Date, timeZone: TimeZone = .current) -> String {
        var style = Date.FormatStyle(date: .omitted, time: .shortened)
        style.timeZone = timeZone
        return date.formatted(style)
    }

    /// "720% CPU", "3.0 GB".
    static func cpu(_ percent: Double) -> String {
        "\(Int(max(0, percent).rounded()))% CPU"
    }

    static func memory(_ bytes: UInt64) -> String {
        let megabytes = Double(bytes) / 1_048_576
        if megabytes >= 1024 { return String(format: "%.1f GB", megabytes / 1024) }
        return String(format: "%.0f MB", megabytes)
    }
}

extension String {
    fileprivate var capitalizedFirst: String {
        guard let first else { return self }
        return first.uppercased() + self.dropFirst()
    }
}
