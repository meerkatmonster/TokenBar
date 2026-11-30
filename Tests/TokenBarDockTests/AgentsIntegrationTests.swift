import AppKit
import Foundation
import Testing
@testable import TokenBarDock

/// The pieces the app's integration adds around the feed, the panel and the pause engine: workspace folders for
/// naming paused agents, the pause menu that opens before its plan is measured, the panel's rules for unreadable
/// feeds and failed pauses, and the localized text catalog. Names and paths are made up.
@MainActor
struct AgentsIntegrationTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)
    static let repo = "0f1e2d3c-4b5a-4968-8776-655443322110"

    static func worktree(path: Any?, worktreeId: String?, name: String = "Quiet Meadow") -> [String: Any] {
        var row: [String: Any] = [
            "workspaceKind": "git",
            "repoId": Self.repo,
            "repo": "sample-repo",
            "displayName": name,
            "agents": [["state": "working", "orcaSessionId": "aaaaaaaa-0000-4000-8000-000000000001"]],
        ]
        if let path { row["path"] = path }
        if let worktreeId { row["worktreeId"] = worktreeId }
        return row
    }

    static func parse(_ worktrees: [[String: Any]]) throws -> [OrcaAgent] {
        let data = try JSONSerialization.data(withJSONObject: ["worktrees": worktrees])
        guard case let .agents(agents, _) = OrcaPsParser.parse(data) else {
            Issue.record("expected agents")
            return []
        }
        return agents
    }

    static func agent(_ name: String, folder: String?) -> OrcaAgent {
        OrcaAgent(
            id: name,
            kind: .claude,
            state: .working,
            since: nil,
            unread: false,
            surface: .chat,
            isOrchestrationWorker: false,
            workspace: OrcaWorkspaceRef(
                displayName: name,
                projectName: "Sample",
                activationSelector: nil,
                isFolderWorkspace: false,
                path: folder.map(OrcaWorkspaceFolder.init)))
    }

    static func lines(_ menu: NSMenu) -> [String] {
        menu.items.compactMap { item in
            guard let readOnly = item as? SystemStatsReadOnlyItem, case let .note(text, _) = readOnly.content else {
                return nil
            }
            return text.replacingOccurrences(of: "\n", with: " ")
        }
    }

    static func target(_ id: String, leaderCPU: Double) -> AgentPauseTarget {
        AgentPauseTarget(
            id: id,
            kind: .claude,
            workspaceName: "Quiet Meadow",
            isTerminalAgent: false,
            processCount: 3,
            cpuPercent: 40,
            residentBytes: 1_073_741_824,
            leaderCPUPercent: leaderCPU)
    }

    static let actions = AgentPauseMenuActions(pause: { _ in }, resume: {})

    // MARK: - Workspace folders

    @Test
    func `the parser keeps a valid workspace folder and falls back to the worktree ID`() throws {
        let meadow = try Self.parse([Self.worktree(
            path: "/Users/example/meadow",
            worktreeId: "\(Self.repo)::/Users/example/other")])
        #expect(meadow.first?.workspace.path?.path == "/Users/example/meadow")
        let fromID = try Self.parse([Self.worktree(path: nil, worktreeId: "\(Self.repo)::/Users/example/from-id")])
        #expect(fromID.first?.workspace.path?.path == "/Users/example/from-id")
        for bad: Any in ["relative/path", "/Users/example/../escape", "/Users/example/", "/", 42, "/a\u{0007}b"] {
            let parsed = try Self.parse([Self.worktree(path: bad, worktreeId: nil)])
            #expect(parsed.first?.workspace.path == nil, "\(bad)")
        }
    }

    @Test
    func `a workspace folder never prints`() {
        let agent = Self.agent("Quiet Meadow", folder: "/Users/example/secret-name")
        for text in [String(describing: agent), String(reflecting: agent), "\(agent.workspace)"] {
            #expect(!text.contains("secret-name"))
        }
    }

    @Test
    func `working directories map to the most specific workspace`() {
        let directory = OrcaWorkspaceDirectory()
        directory.update(from: OrcaAgentsSnapshot(
            status: .ready,
            agents: [
                Self.agent("Project Root", folder: "/Users/example/project"),
                Self.agent("Nested Tree", folder: "/Users/example/project/worktrees/nested"),
                Self.agent("Scratch", folder: "/tmp/scratch"),
                Self.agent("No Folder", folder: nil),
            ],
            takenAt: Self.now))

        #expect(directory.name(forWorkingDirectory: "/Users/example/project") == "Project Root")
        #expect(directory.name(forWorkingDirectory: "/Users/example/project/Sources") == "Project Root")
        #expect(directory.name(forWorkingDirectory: "/Users/example/project/worktrees/nested/a") == "Nested Tree")
        // Whole components only.
        #expect(directory.name(forWorkingDirectory: "/Users/example/projectile") == nil)
        // The kernel reports /tmp as /private/tmp.
        #expect(directory.name(forWorkingDirectory: "/private/tmp/scratch/build") == "Scratch")
        #expect(directory.name(forWorkingDirectory: "/Users/example/project/") == "Project Root")
        #expect(directory.name(forWorkingDirectory: "/Users/elsewhere") == nil)

        // A reading without agents keeps what was known; a ready one replaces it.
        directory.update(from: .unavailable(.unreachable, at: Self.now))
        #expect(directory.name(forWorkingDirectory: "/Users/example/project") == "Project Root")
        directory.update(from: OrcaAgentsSnapshot(status: .ready, agents: [], takenAt: Self.now))
        #expect(directory.name(forWorkingDirectory: "/Users/example/project") == nil)
    }

    // MARK: - Pause menu

    @Test
    func `the pause menu opens before its plan with a checking line and disabled durations`() {
        let menu = AgentPauseMenu.make(state: .running, plan: nil, now: Self.now, actions: Self.actions)
        #expect(Self.lines(menu).first == "Checking agents…")
        let durations = menu.items.filter { $0.title.hasPrefix("Pause ") && !($0 is SystemStatsReadOnlyItem) }
        #expect(durations.count == AgentPauseDuration.menuChoices.count)
        #expect(durations.allSatisfy { !$0.isEnabled })

        let plan = AgentPausePlan(targets: [Self.target("1-1", leaderCPU: 0.2)], takenAt: Self.now)
        AgentPauseMenu.update(menu, state: .running, plan: plan, now: Self.now, actions: Self.actions)
        #expect(Self.lines(menu).first == "Pause 1 agent · 40% CPU · 1.0 GB")
        let enabled = menu.items.filter { $0.title.hasPrefix("Pause ") && !($0 is SystemStatsReadOnlyItem) }
        #expect(enabled.allSatisfy { $0.isEnabled })
        #expect(!Self.lines(menu).contains { $0.contains("mid-reply") })
    }

    @Test
    func `agents that look mid-reply get a warning above the durations`() {
        let plan = AgentPausePlan(
            targets: [
                Self.target("1-1", leaderCPU: 8),
                Self.target("2-2", leaderCPU: 3),
                Self.target("3-3", leaderCPU: 0.1),
            ],
            takenAt: Self.now)
        #expect(plan.midTurnCount == 2)
        let menu = AgentPauseMenu.make(state: .running, plan: plan, now: Self.now, actions: Self.actions)
        let lines = Self.lines(menu)
        let warning = "2 agents are mid-reply: their current replies may end with an error after resuming and need "
            + "another prompt."
        #expect(lines.contains(warning))
        // The memory note stays, last.
        #expect(lines.last == AgentPauseMenu.explanation)
        let warningIndex = menu.items.firstIndex { $0.title.replacingOccurrences(of: "\n", with: " ") == warning }
        let firstDuration = menu.items.firstIndex { $0.title == "Pause Until I Resume" }
        #expect((warningIndex ?? .max) < (firstDuration ?? .min))

        let one = AgentPausePlan(targets: [Self.target("1-1", leaderCPU: 5)], takenAt: Self.now)
        #expect(AgentPauseMenu.midTurnWarning(one.midTurnCount).hasPrefix("1 agent is mid-reply: its current reply"))
    }

    // MARK: - Panel

    static func summary(
        _ status: OrcaFeedStatus,
        pause: AgentPauseState = .running,
        attention: [OrcaAgent] = []) -> DockAgentsSummary
    {
        DockAgentsSummary(
            status: status,
            activeCount: 7,
            peakToday: 12,
            peakAt: nil,
            attention: attention,
            pause: pause,
            takenAt: Self.now)
    }

    static func view(tiles: Int, edge: DockEdge = .bottom, tileSize: CGFloat = 48,
                     agents: DockAgentsSummary?) -> DockUsageContentView
    {
        let metrics = DockPanelMetrics(tileSize: tileSize)
        let view = DockUsageContentView(frame: CGRect(origin: .zero, size: metrics.size(tiles: tiles, edge: edge)))
        view.now = { Self.now }
        view.metrics = metrics
        view.edge = edge
        view.snapshot = DockPanelSnapshot(
            providers: [DockProviderUsage(
                id: "sample",
                name: "Example",
                tint: .systemBlue,
                session: DockUsageWindow(percentLeft: 80),
                weekly: DockUsageWindow(percentLeft: 40))],
            agents: agents)
        return view
    }

    @Test(arguments: [DockEdge.bottom, .left])
    func `an unreachable feed keeps its last counts, dimmed, at every width`(edge: DockEdge) throws {
        let unreachable = Self.summary(.unreachable)
        for tiles in 1...6 {
            for tileSize: CGFloat in [30, 38, 48, 64] {
                let view = Self.view(tiles: tiles, edge: edge, tileSize: tileSize, agents: unreachable)
                let layout = try #require(view.sectionLayout)
                #expect(view.agentsCountText(7, summary: unreachable) == "7")
                if layout.agentsStyle == .badge {
                    #expect(view.agentsBadgeContent(for: unreachable).text?.string == "7", "tiles=\(tiles)")
                } else {
                    let inner = try #require(view.agentsSectionLayout(in: layout))
                    #expect(inner.rowContents.first == .active, "tiles=\(tiles) size=\(tileSize)")
                    #expect(inner.rowContents.contains(.peak) || edge.isHorizontal, "tiles=\(tiles)")
                }
            }
        }
        // Only a feed with nothing to show draws dashes.
        let view = Self.view(tiles: 6, agents: Self.summary(.notRunning))
        #expect(view.agentsCountText(7, summary: Self.summary(.notRunning)) == nil)
        #expect(view.agentsCountText(7, summary: Self.summary(.formatChanged)) == nil)
    }

    @Test
    func `a pause stays on the panel and resumable when Orca is removed`() throws {
        let paused = AgentPauseState.paused(since: Self.now.addingTimeInterval(-600), resumesAt: nil, agentCount: 3)
        for tiles in [1, 3, 6] {
            let view = Self.view(tiles: tiles, agents: Self.summary(.notInstalled, pause: paused))
            view.onAgentsClick = { _ in }
            #expect(view.agents != nil, "tiles=\(tiles)")
            #expect(view.sectionLayout?.agentsStyle != nil)
            let actions = try #require(view.accessibilityCustomActions())
            #expect(actions.map(\.name).contains("Resume agents"))
        }
        // Without a pause, an uninstalled Orca still hides the section.
        #expect(Self.view(tiles: 6, agents: Self.summary(.notInstalled)).agents == nil)
    }

    @Test
    func `a failed pause offers resume to VoiceOver, never pause`() throws {
        let failed = Self.summary(.ready, pause: .failed(message: "Some agents could not be resumed."))
        let view = Self.view(tiles: 6, agents: failed)
        view.onAgentsClick = { _ in }
        let names = try #require(view.accessibilityCustomActions()).map(\.name)
        #expect(names == ["Show Orca agents", "Resume agents", "Pause options"])
        #expect(!names.contains("Pause agents…"))
        #expect(view.accessibilityValue().map { String(describing: $0) }?.contains("Pause problem") == true)
    }

    @Test
    func `a failed pause draws at sizes without a header`() throws {
        let failed = Self.summary(.ready, pause: .failed(message: ""))
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 300, pixelsHigh: 120, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        defer { NSGraphicsContext.restoreGraphicsState() }
        let view = Self.view(tiles: 3, tileSize: 30, agents: failed)
        let layout = try #require(view.sectionLayout)
        let inner = try #require(view.agentsSectionLayout(in: layout))
        #expect(inner.header == nil)
        view.draw(view.bounds)
    }

    // MARK: - Text catalog

    @Test
    func `the text catalog speaks English until the app installs its tables`() {
        DockAgentsText.install(lookup: nil, locale: nil)
        #expect(DockAgentsText.string("dock_agents_menu_resume_all") == "Resume All Agents")
        #expect(DockAgentsText.plural("dock_agents_frozen_count", count: 1) == "1 agent frozen")
        #expect(DockAgentsText.plural("dock_agents_frozen_count", count: 4) == "4 agents frozen")
        #expect(DockAgentsFormatting.wordDuration(65 * 60) == "1 hr 5 min")
        #expect(DockAgentsFormatting.wordDuration(2 * 86400) == "2 days")
        #expect(AgentPauseMenu.title(for: .minutes(90)) == "Pause for 90 Minutes")
        #expect(AgentPauseMenu.title(for: .minutes(60)) == "Pause for 1 Hour")
    }

    @Test
    func `every key used has English text and formats line up`() {
        for (key, value) in DockAgentsText.catalog {
            #expect(!value.isEmpty, "\(key)")
            #expect(key.hasPrefix("dock_agents_"), "\(key)")
        }
        for (key, value) in DockAgentsText.pluralCatalog {
            #expect(value.one.contains("%d") && value.other.contains("%d"), "\(key)")
            #expect(DockAgentsText.catalog[key] == nil, "\(key) is in both tables")
        }
    }

    @Test
    func `the engine's failure messages and errors have translatable text`() {
        #expect(DockAgentsText.engineMessageKeys[AgentPauseEngine.unreadableMessage] == "dock_agents_engine_unreadable")
        for (english, key) in DockAgentsText.engineMessageKeys {
            #expect(DockAgentsText.catalog[key] == english, "\(key)")
            #expect(DockAgentsText.localized(.failed(message: english)) == .failed(message: english))
        }
        let unknown = AgentPauseState.failed(message: "A newer engine's words.")
        #expect(DockAgentsText.localized(unknown) == unknown)
        let errors: [AgentPauseError] = [.alreadyPaused, .nothingToPause, .journalUnavailable, .recoveryUnavailable, .busy]
        for error in errors {
            #expect(DockAgentsText.message(for: error) == error.errorDescription)
        }
    }

    @Test
    func `a lost count draws dashes, and partial or held-over counts draw dimmed`() {
        var summary = Self.summary(.unreachable)
        summary.isCountKnown = false
        let view = Self.view(tiles: 6, agents: summary)
        #expect(view.agentsCountText(7, summary: summary) == nil)
        #expect(DockAgentsFormatting.summary(for: summary, now: Self.now).contains("last answer was"))

        var partial = Self.summary(.ready)
        partial.gap = .workspaces
        #expect(partial.isDimmed)
        #expect(DockAgentsFormatting.summary(for: partial, now: Self.now).contains("some workspaces could not be read"))
        // Rows Token Bar could not read are named as agents, not workspaces.
        partial.gap = .agents
        #expect(partial.isDimmed)
        #expect(DockAgentsFormatting.summary(for: partial, now: Self.now).contains("some agents could not be read"))
        var held = Self.summary(.ready)
        held.isHeldOver = true
        #expect(held.isDimmed)
        #expect(DockAgentsFormatting.summary(for: held, now: Self.now).contains("Last updated just now."))
        #expect(!Self.summary(.ready).isDimmed)
        #expect(!Self.summary(.unreachable, pause: .paused(since: Self.now, resumesAt: nil, agentCount: 1)).isDimmed)
    }

    @Test
    func `a slow Orca is called slow, not unresponsive, in the hover text and the Agents menu`() {
        var slow = Self.summary(.unreachable)
        slow.isSlow = true
        let text = DockAgentsFormatting.summary(for: slow, now: Self.now)
        #expect(text.hasPrefix("Orca was slow to answer. As of"))
        #expect(!text.contains("not responding"))
        #expect(DockAgentsFormatting.summary(for: Self.summary(.unreachable), now: Self.now)
            .hasPrefix("Orca is not responding."))

        let snapshot = OrcaAgentsSnapshot(status: .unreachable, agents: [], takenAt: Self.now)
        #expect(OrcaAgentsMenu.statusLines(snapshot: snapshot, peak: .none, isSlow: true, now: Self.now).first
            == "Orca was slow to answer")
        #expect(OrcaAgentsMenu.statusLines(snapshot: snapshot, peak: .none, now: Self.now).first
            == "Orca is not answering")
        #expect(OrcaAgentsMenu.freshnessLines(
            OrcaAgentsMenuFreshness(gap: .agents, isHeldOver: false), status: .ready, takenAt: Self.now, now: Self.now)
            == ["Partial list: some agents could not be read"])
        #expect(OrcaAgentsMenu.freshnessLines(
            OrcaAgentsMenuFreshness(gap: .workspaces, isHeldOver: false), status: .ready, takenAt: Self.now,
            now: Self.now) == ["Partial list: some workspaces could not be read"])
    }
}
