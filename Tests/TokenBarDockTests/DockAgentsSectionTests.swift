import AppKit
import Testing
@testable import TokenBarDock

// Fixtures use fictitious workspace and project names only.

@MainActor
struct DockAgentsSectionTests {
    static let now = Date(timeIntervalSince1970: 1_780_000_000)

    static func agent(
        _ kind: OrcaAgentKind,
        _ state: OrcaAgentState,
        workspace: String,
        minutes: Double = 3,
        unread: Bool = true) -> OrcaAgent
    {
        OrcaAgent(
            id: "\(workspace)-\(state.rawValue)",
            kind: kind,
            state: state,
            since: Self.now.addingTimeInterval(-minutes * 60),
            unread: unread,
            surface: .chat,
            isOrchestrationWorker: false,
            workspace: OrcaWorkspaceRef(
                displayName: workspace,
                projectName: "Sample Project",
                activationSelector: nil,
                isFolderWorkspace: false))
    }

    static func summary(
        _ status: OrcaFeedStatus = .ready,
        active: Int = 7,
        peak: Int = 12,
        attention: [OrcaAgent] = [],
        pause: AgentPauseState = .running) -> DockAgentsSummary
    {
        DockAgentsSummary(
            status: status,
            activeCount: active,
            peakToday: peak,
            peakAt: nil,
            attention: attention,
            pause: pause,
            takenAt: Self.now)
    }

    static let busy = [
        agent(.claude, .needsAnswer, workspace: "Alpha Workspace", minutes: 3),
        agent(.codex, .needsApproval, workspace: "Beta Workspace", minutes: 1),
    ]

    static let provider = DockProviderUsage(
        id: "sample",
        name: "Example",
        tint: .systemBlue,
        session: DockUsageWindow(percentLeft: 80),
        weekly: DockUsageWindow(percentLeft: 40))

    static func view(
        tiles: Int,
        edge: DockEdge = .bottom,
        tileSize: CGFloat = 48,
        agents: DockAgentsSummary?) -> DockUsageContentView
    {
        let metrics = DockPanelMetrics(tileSize: tileSize)
        let view = DockUsageContentView(frame: CGRect(origin: .zero, size: metrics.size(tiles: tiles, edge: edge)))
        view.now = { Self.now }
        // Tests have no run loop to defer to; a task gives the same order.
        view.scheduleAgentsAction = { action in Task { @MainActor in action() } }
        view.metrics = metrics
        view.edge = edge
        view.snapshot = DockPanelSnapshot(providers: [Self.provider], agents: agents)
        return view
    }

    private static func settle() async {
        for _ in 0..<5 {
            await Task.yield()
        }
    }

    // MARK: - Layout

    @Test(arguments: [DockEdge.bottom, .left, .right])
    func `the section style follows the panel length in icons`(edge: DockEdge) throws {
        let expected: [Int: DockAgentsStyle] = [1: .badge, 2: .badge, 3: .narrow, 4: .full, 5: .full, 6: .full]
        for tiles in 1...6 {
            for tileSize: CGFloat in [38, 48, 64] {
                let view = Self.view(tiles: tiles, edge: edge, tileSize: tileSize, agents: Self.summary())
                let layout = try #require(view.sectionLayout)
                #expect(layout.tiles == tiles, "tiles=\(tiles) size=\(tileSize)")
                #expect(layout.agentsStyle == expected[tiles], "tiles=\(tiles) size=\(tileSize) edge=\(edge)")
            }
        }
    }

    @Test(arguments: [DockEdge.bottom, .left])
    func `the section never overlaps the halves and stays inside the content`(edge: DockEdge) throws {
        for tiles in 3...6 {
            let view = Self.view(tiles: tiles, edge: edge, agents: Self.summary())
            let layout = try #require(view.sectionLayout)
            let content = try #require(view.contentRect)
            let section = try #require(layout.agentsSection)
            let session = try #require(layout.session)
            let weekly = try #require(layout.weekly)
            #expect(content.insetBy(dx: -0.01, dy: -0.01).contains(section))
            #expect(!section.intersects(session))
            #expect(!section.intersects(weekly))
            #expect(!session.intersects(weekly))
            if edge.isHorizontal {
                // Beside SESSION and WEEKLY, at the far end.
                #expect(section.minX > weekly.maxX)
                #expect(abs(section.maxX - content.maxX) < 0.01)
                #expect(abs(section.height - content.height) < 0.01)
            } else {
                // Side Docks stack it below WEEKLY.
                #expect(section.maxY < weekly.minY)
                #expect(abs(section.minY - content.minY) < 0.01)
                #expect(abs(section.width - content.width) < 0.01)
            }
        }
    }

    @Test
    func `the full section is about one and a half icons and the halves share the rest equally`() throws {
        let metrics = DockPanelMetrics(tileSize: 38)
        let view = Self.view(tiles: 6, tileSize: 38, agents: Self.summary())
        let layout = try #require(view.sectionLayout)
        let section = try #require(layout.agentsSection)
        let session = try #require(layout.session)
        let weekly = try #require(layout.weekly)
        #expect(section.width == (1.5 * metrics.tileSize + metrics.tileSpacing).rounded())
        #expect(abs(session.width - weekly.width) < 0.01)
        #expect(session.width > 32)
        #expect(layout.separators.count == 2)
    }

    @Test(arguments: [DockEdge.bottom, .left])
    func `without agents the halves are laid out exactly as before`(edge: DockEdge) throws {
        for tiles in 2...6 {
            let view = Self.view(tiles: tiles, edge: edge, agents: nil)
            let layout = try #require(view.sectionLayout)
            let content = try #require(view.contentRect)
            let gap = (edge.isHorizontal ? 12 : 10) * view.metrics.scale
            #expect(layout.agentsStyle == nil)
            #expect(layout.usage == content)
            if edge.isHorizontal {
                let width = (content.width - gap) / 2
                #expect(layout.session == CGRect(x: content.minX, y: content.minY, width: width,
                                                 height: content.height))
                #expect(layout.weekly == CGRect(x: content.maxX - width, y: content.minY, width: width,
                                                height: content.height))
            } else {
                let height = (content.height - gap) / 2
                #expect(layout.session == CGRect(x: content.minX, y: content.maxY - height, width: content.width,
                                                 height: height))
                #expect(layout.weekly == CGRect(x: content.minX, y: content.minY, width: content.width,
                                                height: height))
            }
            #expect(layout.separators.count == 1)
        }
    }

    @Test
    func `a summary for an uninstalled Orca draws as if there were none`() {
        let view = Self.view(tiles: 6, agents: Self.summary(.notInstalled))
        #expect(view.agents == nil)
        #expect(view.sectionLayout?.agentsStyle == nil)
        #expect(view.toolTip == DockUsageFormatting.summary(for: view.snapshot, now: Self.now))
        #expect(view.accessibilityCustomActions()?.isEmpty ?? true)
    }

    @Test(arguments: [DockEdge.bottom, .left])
    func `compact panels put the badge in a top corner without covering the readout`(edge: DockEdge) throws {
        for tiles in 1...2 {
            let view = Self.view(tiles: tiles, edge: edge, agents: Self.summary(attention: Self.busy))
            let layout = try #require(view.sectionLayout)
            let content = try #require(view.contentRect)
            let badge = try #require(layout.badge)
            let hit = try #require(layout.badgeHitRect)
            #expect(abs(badge.maxY - content.maxY) < 0.01)
            #expect(hit.contains(CGPoint(x: badge.midX, y: badge.midY)))
            #expect(view.bounds.contains(hit.insetBy(dx: 0.01, dy: 0.01)))
            if tiles == 1 {
                #expect(view.isCompact)
                #expect(abs(badge.minX - content.minX) < 0.01)
            } else {
                #expect(abs(badge.maxX - content.maxX) < 0.01)
                #expect(layout.badgeHalf == (edge.isHorizontal ? .weekly : .session))
            }
        }
    }

    // MARK: - Rows

    @Test
    func `attention rows hold two items and fold the rest into plus N`() {
        #expect(DockAgentsSectionLayout.attentionRows(count: 0, capacity: 2) == [])
        #expect(DockAgentsSectionLayout.attentionRows(count: 1, capacity: 2) == [.attention(0)])
        #expect(DockAgentsSectionLayout.attentionRows(count: 2, capacity: 2) == [.attention(0), .attention(1)])
        #expect(DockAgentsSectionLayout.attentionRows(count: 3, capacity: 2) == [.attention(0), .more(2)])
        #expect(DockAgentsSectionLayout.attentionRows(count: 9, capacity: 2) == [.attention(0), .more(8)])
        #expect(DockAgentsSectionLayout.attentionRows(count: 4, capacity: 1) == [.more(4)])
    }

    private func rows(
        tiles: Int = 6,
        edge: DockEdge = .bottom,
        tileSize: CGFloat = 48,
        _ summary: DockAgentsSummary) throws -> [DockAgentsRow]
    {
        let view = Self.view(tiles: tiles, edge: edge, tileSize: tileSize, agents: summary)
        let layout = try #require(view.sectionLayout)
        return try #require(view.agentsSectionLayout(in: layout)).rowContents
    }

    @Test
    func `full sections beside the halves show counts or attention in two rows`() throws {
        let three = Self.busy + [Self.agent(.claude, .failed, workspace: "Gamma Workspace")]
        #expect(try self.rows(Self.summary()) == [.active, .peak])
        #expect(try self.rows(Self.summary(attention: [Self.busy[0]])) == [.active, .attention(0)])
        #expect(try self.rows(Self.summary(attention: Self.busy)) == [.attention(0), .attention(1)])
        #expect(try self.rows(Self.summary(attention: three)) == [.attention(0), .more(2)])
    }

    @Test
    func `side Docks keep the active count above the attention rows`() throws {
        let three = Self.busy + [Self.agent(.claude, .failed, workspace: "Gamma Workspace")]
        #expect(try self.rows(edge: .left, Self.summary()) == [.active, .peak])
        #expect(try self.rows(edge: .left, Self.summary(attention: [Self.busy[0]]))
            == [.active, .peak, .attention(0)])
        #expect(try self.rows(edge: .left, Self.summary(attention: Self.busy))
            == [.active, .attention(0), .attention(1)])
        #expect(try self.rows(edge: .left, Self.summary(attention: three)) == [.active, .attention(0), .more(2)])
    }

    @Test
    func `narrow sections and unreadable feeds show counts only`() throws {
        #expect(try self.rows(tiles: 3, Self.summary(attention: Self.busy)) == [.active, .peak])
        #expect(try self.rows(Self.summary(.notRunning, attention: Self.busy)) == [.active, .peak])
        #expect(try self.rows(Self.summary(.formatChanged, attention: Self.busy)) == [.active, .peak])
        // A feed that stopped answering keeps its last attention list, dimmed.
        #expect(try self.rows(Self.summary(.unreachable, attention: Self.busy)) == [.attention(0), .attention(1)])
    }

    @Test
    func `a paused section shows what is frozen and a Resume control`() throws {
        let paused = Self.summary(pause: .paused(since: Self.now.addingTimeInterval(-600), resumesAt: nil,
                                                 agentCount: 9))
        #expect(try self.rows(paused) == [.frozen, .resume])
        #expect(try self.rows(tiles: 3, paused) == [.frozen, .resume])
        #expect(try self.rows(edge: .left, paused) == [.frozen, .pauseTime, .resume])
        let view = Self.view(tiles: 6, agents: paused)
        let inner = try #require(view.sectionLayout.flatMap { view.agentsSectionLayout(in: $0) })
        #expect(inner.resume != nil)
        #expect(inner.glyph == nil)
    }

    @Test
    func `the pause glyph shows only in a full section with agents running`() throws {
        func glyph(_ summary: DockAgentsSummary, tiles: Int = 6) throws -> CGRect? {
            let view = Self.view(tiles: tiles, agents: summary)
            return try #require(view.sectionLayout.flatMap { view.agentsSectionLayout(in: $0) }).glyph
        }
        #expect(try glyph(Self.summary()) != nil)
        #expect(try glyph(Self.summary(.notRunning)) == nil)
        #expect(try glyph(Self.summary(pause: .pausing)) == nil)
        // A pause that went wrong has its Resume control instead.
        #expect(try glyph(Self.summary(pause: .failed(message: "Could not resume 1 agent."))) == nil)
        // Narrow sections have no glyph; the Agents menu and the accessibility actions still pause.
        #expect(try glyph(Self.summary(), tiles: 3) == nil)
    }

    @Test(arguments: [DockEdge.bottom, .left], [3, 4, 6])
    func `a pause that went wrong keeps the active count and offers Resume`(edge: DockEdge, tiles: Int) throws {
        // Even with Orca gone, agents may still be frozen.
        for status in [OrcaFeedStatus.ready, .notRunning] {
            let view = Self.view(tiles: tiles, edge: edge, agents: Self.summary(
                status, attention: Self.busy, pause: .failed(message: "Could not resume 1 agent.")))
            let inner = try #require(view.sectionLayout.flatMap { view.agentsSectionLayout(in: $0) })
            #expect(inner.rowContents.first == .active)
            #expect(inner.rowContents.last == .resume)
            let resume = try #require(inner.resume)
            #expect(view.agentsHitTarget(at: CGPoint(x: resume.midX, y: resume.midY)) == .resumeButton)
            #expect(view.toolTipRegions.map(\.part).contains(.resumeButton))
            #expect(view.toolTipText(for: .resumeButton).contains("Could not resume 1 agent."))
        }
    }

    // MARK: - Hit-testing and click routing

    @Test(arguments: [DockEdge.bottom, .left])
    func `clicks are routed to the section, the pause glyph and the Resume control`(edge: DockEdge) throws {
        let view = Self.view(tiles: 6, edge: edge, agents: Self.summary(attention: Self.busy))
        let layout = try #require(view.sectionLayout)
        let section = try #require(layout.agentsSection)
        let inner = try #require(view.agentsSectionLayout(in: layout))
        let glyph = try #require(inner.glyph)
        let session = try #require(layout.session)
        #expect(view.agentsHitTarget(at: CGPoint(x: glyph.midX, y: glyph.midY)) == .pauseButton)
        #expect(view.agentsHitTarget(at: CGPoint(x: section.midX, y: section.minY + 2)) == .agents)
        #expect(view.agentsHitTarget(at: CGPoint(x: session.midX, y: session.midY)) == nil)
        // The panel's own corner beyond the content still counts for the glyph.
        if edge.isHorizontal {
            #expect(view.agentsHitTarget(at: CGPoint(x: view.bounds.maxX - 1, y: view.bounds.maxY - 1))
                == .pauseButton)
        }

        let paused = Self.view(tiles: 6, edge: edge, agents: Self.summary(
            pause: .paused(since: Self.now, resumesAt: nil, agentCount: 3)))
        let pausedInner = try #require(paused.sectionLayout.flatMap { paused.agentsSectionLayout(in: $0) })
        let resume = try #require(pausedInner.resume)
        #expect(paused.agentsHitTarget(at: CGPoint(x: resume.midX, y: resume.midY)) == .resumeButton)
        #expect(paused.agentsHitTarget(at: CGPoint(x: resume.midX, y: paused.bounds.minY + 0.5)) == .resumeButton)
    }

    @Test
    func `the compact badge opens the agents menu, or the pause menu while paused`() throws {
        for tiles in 1...2 {
            let view = Self.view(tiles: tiles, agents: Self.summary())
            let badge = try #require(view.sectionLayout?.badge)
            #expect(view.agentsHitTarget(at: CGPoint(x: badge.midX, y: badge.midY)) == .agents)
            #expect(view.agentsHitTarget(at: CGPoint(x: view.bounds.midX, y: view.bounds.minY + 2)) == nil)
            view.snapshot.agents = Self.summary(pause: .paused(since: Self.now, resumesAt: nil, agentCount: 2))
            let pausedBadge = try #require(view.sectionLayout?.badge)
            #expect(view.agentsHitTarget(at: CGPoint(x: pausedBadge.midX, y: pausedBadge.midY)) == .pauseButton)
        }
    }

    @Test
    func `a click outside the section still opens the usage menu`() throws {
        let view = Self.view(tiles: 6, agents: Self.summary())
        var usageClicks = 0
        var agentClicks: [DockAgentsHitTarget] = []
        view.onClick = { usageClicks += 1 }
        let section = try #require(view.sectionLayout?.agentsSection)
        let inside = CGPoint(x: section.midX, y: section.midY)

        // Without an agents handler, the section behaves like the rest of the panel.
        view.handleClick(at: inside)
        #expect(usageClicks == 1)

        view.onAgentsClick = { agentClicks.append($0) }
        view.handleClick(at: inside)
        view.handleClick(at: CGPoint(x: 20, y: view.bounds.midY))
        view.handleClick(at: nil)
        #expect(agentClicks == [.agents])
        #expect(usageClicks == 3)
    }

    @Test
    func `pressing the panel through accessibility still opens the usage menu`() async {
        let view = Self.view(tiles: 6, agents: Self.summary(attention: Self.busy))
        var usageClicks = 0
        var agentClicks = 0
        view.onClick = { usageClicks += 1 }
        view.onAgentsClick = { _ in agentClicks += 1 }
        #expect(view.accessibilityPerformPress())
        await Self.settle()
        #expect(usageClicks == 1)
        #expect(agentClicks == 0)
    }

    // MARK: - Accessibility

    @Test
    func `the accessibility value adds agents and attention with workspace names`() {
        let view = Self.view(tiles: 6, agents: Self.summary(attention: Self.busy))
        let value = view.accessibilityValue() as? String ?? ""
        #expect(value.hasPrefix("Example: session 80% left"))
        #expect(value.contains("Orca: 7 agents active, peak 12 today."))
        #expect(value.contains("2 need you: Claude asks a question in Alpha Workspace (Sample Project), waiting 3 min; "
            + "Codex wants approval in Beta Workspace (Sample Project), waiting 1 min."))
        #expect(view.accessibilityLabel() == "Best Dock Energy usage and Orca agents")
    }

    @Test
    func `the summary names the first three items and counts the rest`() {
        let many = (0..<5).map { Self.agent(.codex, .needsAnswer, workspace: "Workspace \($0)", minutes: 2) }
        let text = DockAgentsFormatting.summary(for: Self.summary(active: 1, peak: 0, attention: many), now: Self.now)
        #expect(text.contains("Orca: 1 agent active."))
        #expect(text.contains("5 need you:"))
        #expect(text.contains("Workspace 2"))
        #expect(!text.contains("Workspace 3"))
        #expect(text.hasSuffix("; and 2 more."))

        let mixed = [Self.agent(.claude, .failed, workspace: "Gamma Workspace", minutes: 12)]
        let failed = DockAgentsFormatting.summary(for: Self.summary(attention: mixed), now: Self.now)
        #expect(failed.contains(
            "1 needs attention: Claude failed in Gamma Workspace (Sample Project), failed 12 min ago."))
    }

    @Test
    func `unreadable feeds say why in words`() {
        let notRunning = DockAgentsFormatting.summary(for: Self.summary(.notRunning, active: 0), now: Self.now)
        #expect(notRunning == "Orca is not running. Peak 12 today.")
        let format = DockAgentsFormatting.summary(for: Self.summary(.formatChanged, peak: 0), now: Self.now)
        #expect(format == "Orca changed its data format, so agent activity cannot be read.")
        var stale = Self.summary(.unreachable)
        stale.takenAt = Self.now.addingTimeInterval(-180)
        #expect(DockAgentsFormatting.summary(for: stale, now: Self.now)
            == "Orca is not responding. As of 3 min ago: 7 agents active, peak 12 today.")
    }

    @Test
    func `while paused the hover text says nothing about active agents`() {
        var summary = Self.paused(minutes: 12)
        #expect(DockAgentsFormatting.summary(for: summary, now: Self.now)
            == "Paused 12 min · 9 agents · until you resume\nPeak 12 today.")
        summary.peakToday = 0
        #expect(DockAgentsFormatting.summary(for: summary, now: Self.now)
            == "Paused 12 min · 9 agents · until you resume")
        summary.status = .unreachable
        summary.takenAt = Self.now.addingTimeInterval(-180)
        let stale = DockAgentsFormatting.summary(for: summary, now: Self.now)
        #expect(stale.contains("Orca is not responding; its last answer was 3 min ago."))
        #expect(!stale.contains("active"))
        // Agents that still need an answer are listed all the same.
        var waiting = Self.paused(minutes: 12)
        waiting.attention = Self.busy
        #expect(DockAgentsFormatting.summary(for: waiting, now: Self.now).contains("2 need you:"))
    }

    @Test
    func `pausing is offered only while there may be agents`() {
        func actions(_ summary: DockAgentsSummary) -> [String] {
            let view = Self.view(tiles: 6, agents: summary)
            view.onAgentsClick = { _ in }
            return (view.accessibilityCustomActions() ?? []).map(\.name)
        }
        #expect(actions(Self.summary()).contains("Pause agents…"))
        #expect(actions(Self.summary(.unreachable)).contains("Pause agents…"))
        #expect(!actions(Self.summary(.notRunning)).contains("Pause agents…"))
        #expect(!actions(Self.summary(.formatChanged)).contains("Pause agents…"))
        var unknown = Self.summary(.unreachable)
        unknown.isCountKnown = false
        #expect(!actions(unknown).contains("Pause agents…"))
        let glyphless = Self.view(tiles: 6, agents: unknown)
        #expect(glyphless.sectionLayout.flatMap { glyphless.agentsSectionLayout(in: $0) }?.glyph == nil)
    }

    @Test
    func `pause and resume are custom actions beside press and show menu`() async throws {
        let view = Self.view(tiles: 6, agents: Self.summary())
        // No actions until the app handles them.
        #expect(view.accessibilityCustomActions()?.isEmpty ?? true)

        var targets: [DockAgentsHitTarget] = []
        view.onAgentsClick = { targets.append($0) }
        view.onClick = {}
        view.menuProvider = { NSMenu() }
        var actions = try #require(view.accessibilityCustomActions())
        #expect(actions.map(\.name) == ["Show Orca agents", "Pause agents…"])
        #expect(actions[1].handler?() == true)
        await Self.settle()
        #expect(targets == [.pauseButton])

        view.snapshot.agents = Self.summary(pause: .paused(since: Self.now, resumesAt: nil, agentCount: 4))
        actions = try #require(view.accessibilityCustomActions())
        #expect(actions.map(\.name) == ["Show Orca agents", "Resume agents", "Pause options"])
        #expect(actions[1].handler?() == true)
        await Self.settle()
        #expect(targets == [.pauseButton, .resumeButton])

        view.snapshot.agents = Self.summary(.notRunning)
        #expect(try #require(view.accessibilityCustomActions()).map(\.name) == ["Show Orca agents"])
        // The panel's own actions are untouched.
        #expect(view.accessibilityPerformPress())
        #expect(view.accessibilityPerformShowMenu())
    }

    // MARK: - Paused states

    @Test
    func `an untimed pause asks for attention after the reminder time and a timed one never does`() {
        let before = AgentPauseState.paused(
            since: Self.now.addingTimeInterval(-AgentPauseDuration.reminderAfter + 60), resumesAt: nil, agentCount: 9)
        let after = AgentPauseState.paused(
            since: Self.now.addingTimeInterval(-AgentPauseDuration.reminderAfter), resumesAt: nil, agentCount: 9)
        let timed = AgentPauseState.paused(
            since: Self.now.addingTimeInterval(-3 * 3600), resumesAt: Self.now.addingTimeInterval(600),
            agentCount: 9)
        #expect(!DockAgentsFormatting.isPauseReminderDue(before, now: Self.now))
        #expect(DockAgentsFormatting.isPauseReminderDue(after, now: Self.now))
        #expect(!DockAgentsFormatting.isPauseReminderDue(timed, now: Self.now))
        #expect(!DockAgentsFormatting.isPauseReminderDue(.running, now: Self.now))

        #expect(DockAgentsFormatting.pauseSentence(before, now: Self.now)
            == "Paused 44 min · 9 agents · until you resume")
        #expect(DockAgentsFormatting.pauseSentence(after, now: Self.now)
            == "Still paused 45 min · 9 agents · resume when you are ready")
        #expect(DockAgentsFormatting.pauseSentence(timed, now: Self.now)
            == "Paused 3 hr · 9 agents · resumes in 10 min")
    }

    @Test
    func `the paused header shows elapsed time, or time left for a timed pause`() {
        let untimed = AgentPauseState.paused(since: Self.now.addingTimeInterval(-12 * 60), resumesAt: nil,
                                             agentCount: 1)
        #expect(DockAgentsFormatting.pauseTime(untimed, now: Self.now)?.full == "12m")
        let timed = AgentPauseState.paused(since: Self.now.addingTimeInterval(-60),
                                           resumesAt: Self.now.addingTimeInterval(31 * 60), agentCount: 1)
        #expect(DockAgentsFormatting.pauseTime(timed, now: Self.now)?.full == "31m left")
        #expect(DockAgentsFormatting.pauseTime(timed, now: Self.now)?.short == "31m")
        let overdue = AgentPauseState.paused(since: Self.now.addingTimeInterval(-3600),
                                             resumesAt: Self.now.addingTimeInterval(-5), agentCount: 1)
        #expect(DockAgentsFormatting.pauseTime(overdue, now: Self.now)?.full == "resuming")
        #expect(DockAgentsFormatting.pauseTime(.running, now: Self.now) == nil)
        #expect(DockAgentsFormatting.pauseSentence(.paused(since: Self.now, resumesAt: nil, agentCount: 1),
                                                   now: Self.now)?.contains("· 1 agent ·") == true)
    }

    @Test
    func `the description and the custom actions follow the pause as it changes`() {
        let view = Self.view(tiles: 6, agents: Self.summary())
        var clock = Self.now
        view.now = { clock }
        view.snapshot.agents = Self.summary(pause: .paused(since: Self.now, resumesAt: nil, agentCount: 9))
        #expect((view.accessibilityValue() as? String)?.contains("Paused under a minute") == true)
        clock = Self.now.addingTimeInterval(AgentPauseDuration.reminderAfter + 120)
        view.refreshDescription()
        #expect((view.accessibilityValue() as? String)?.contains("Still paused 47 min") == true)
    }

    private static func paused(minutes: Double, resumesIn: Double? = nil) -> DockAgentsSummary {
        Self.summary(pause: .paused(
            since: Self.now.addingTimeInterval(-minutes * 60),
            resumesAt: resumesIn.map { Self.now.addingTimeInterval($0 * 60) },
            agentCount: 9))
    }

    @Test
    func `the full header holds the time, and the narrow one leaves it to the first row`() {
        let view = Self.view(tiles: 6, agents: Self.paused(minutes: 12))
        func header(_ summary: DockAgentsSummary, _ style: DockAgentsStyle, width: CGFloat) -> DockAgentsPausedHeader {
            view.pausedHeader(summary, style: style, hasTimeRow: false, width: width, now: Self.now)
        }
        #expect(header(Self.paused(minutes: 12), .full, width: 500)
            == DockAgentsPausedHeader(title: "Paused", showsSymbol: true, time: "12m"))
        #expect(header(Self.paused(minutes: 14, resumesIn: 31), .full, width: 500).time == "31m left")
        // Too little room: the time goes to the row whole, never as a bare duration.
        #expect(header(Self.paused(minutes: 14, resumesIn: 31), .full, width: 60).time == nil)
        #expect(header(Self.paused(minutes: 12), .narrow, width: 500)
            == DockAgentsPausedHeader(title: "Paused", showsSymbol: false, time: nil))
        // The reminder is tried in words at every width.
        #expect(header(Self.paused(minutes: 52), .full, width: 500).title == "Still paused")
        #expect(header(Self.paused(minutes: 52), .narrow, width: 500).title == "Still paused")
        #expect(header(Self.paused(minutes: 52), .narrow, width: 50).title == "Paused")
    }

    @Test(arguments: [CGFloat(48), 52, 68])
    func `the Resume capsule keeps its word at three icons`(tileSize: CGFloat) throws {
        for edge in [DockEdge.bottom, .left] {
            let view = Self.view(tiles: 3, edge: edge, tileSize: tileSize, agents: Self.paused(minutes: 12))
            let inner = try #require(view.sectionLayout.flatMap { view.agentsSectionLayout(in: $0) })
            let resume = try #require(inner.resume)
            #expect(view.resumeLabel(fitting: resume.width)?.string == "Resume", "\(edge)")
        }
    }

    @Test(arguments: [CGFloat(48), 52, 68])
    func `a narrow section keeps the words beside both counts`(tileSize: CGFloat) throws {
        let view = Self.view(tiles: 3, tileSize: tileSize, agents: Self.summary(attention: Self.busy))
        let inner = try #require(view.sectionLayout.flatMap { view.agentsSectionLayout(in: $0) })
        let active = try #require(inner.rows.first)
        let peak = try #require(inner.rows.last)
        #expect(view.countRowFit(labels: ["active"], value: "7", hasDot: true, in: active)?.label == "active")
        #expect(view.countRowFit(labels: ["peak"], value: "12", hasDot: false, in: peak)?.label == "peak")
    }

    @Test
    func `a narrow side section gives the pause time its own row`() throws {
        #expect(try self.rows(tiles: 3, edge: .left, Self.paused(minutes: 12)) == [.frozen, .pauseTime, .resume])
        let view = Self.view(tiles: 3, edge: .left, agents: Self.summary())
        let inner = try #require(view.sectionLayout.flatMap { view.agentsSectionLayout(in: $0) })
        #expect(inner.rows.count == 2)
    }

    // MARK: - Hover previews

    @Test(arguments: [DockEdge.bottom, .left])
    func `hover previews tile the panel without overlapping`(edge: DockEdge) {
        let three = Self.busy + [Self.agent(.claude, .failed, workspace: "Gamma Workspace")]
        let summaries = [
            Self.summary(),
            Self.summary(attention: three),
            Self.summary(pause: .paused(since: Self.now, resumesAt: nil, agentCount: 2)),
        ]
        for tiles in 1...6 {
            for summary in summaries {
                let view = Self.view(tiles: tiles, edge: edge, agents: summary)
                let regions = view.toolTipRegions
                #expect(!regions.isEmpty)
                let area = regions.reduce(0) { $0 + $1.rect.width * $1.rect.height }
                #expect(abs(area - view.bounds.width * view.bounds.height) < 1, "tiles=\(tiles)")
                for (index, first) in regions.enumerated() {
                    for second in regions[(index + 1)...] {
                        let overlap = first.rect.intersection(second.rect)
                        #expect(overlap.isNull || overlap.width * overlap.height < 0.01, "tiles=\(tiles)")
                    }
                }
            }
        }
    }

    @Test
    func `each attention row previews its workspace, project and wait`() throws {
        let three = Self.busy + [Self.agent(.claude, .failed, workspace: "Gamma Workspace", minutes: 12)]
        let view = Self.view(tiles: 6, agents: Self.summary(attention: three))
        let parts = view.toolTipRegions.map(\.part)
        #expect(parts.contains(.attention(0)))
        #expect(parts.contains(.more(2)))
        #expect(parts.contains(.pauseButton))
        #expect(parts.contains(.agents))
        #expect(parts.contains(.usage))
        #expect(view.toolTipText(for: .attention(0))
            == "Claude asks a question\nAlpha Workspace (Sample Project)\nWaiting 3 min\nOpens its workspace in Orca")
        let more = view.toolTipText(for: .more(2))
        #expect(more.hasPrefix("2 more need attention:"))
        #expect(more.contains("Codex wants approval in Beta Workspace (Sample Project), waiting 1 min"))
        #expect(more.contains("Claude failed in Gamma Workspace (Sample Project), failed 12 min ago"))
        #expect(view.toolTipText(for: .usage) == DockUsageFormatting.summary(for: view.snapshot, now: Self.now))
        #expect(view.toolTipText(for: .agents).contains("Alpha Workspace"))
        #expect(view.toolTipText(for: .pauseButton) == "Pause all agents…")
    }

    @Test
    func `attention words are state nouns`() {
        #expect(DockAgentsFormatting.stateWord(.needsAnswer) == "question")
        #expect(DockAgentsFormatting.stateWord(.needsApproval) == "approval")
        #expect(DockAgentsFormatting.stateWord(.failed) == "failed")
        #expect(DockAgentsFormatting.stateWord(.stopped) == "stopped")
    }

    @Test
    func `the plus N row says need you only when every hidden item does, like the spoken count`() {
        let view = Self.view(tiles: 6, agents: Self.summary())
        let failed = Self.agent(.claude, .failed, workspace: "Gamma Workspace")
        let waiting = view.moreRowText(count: 2, hidden: Self.busy, fitting: 500)
        let mixed = view.moreRowText(count: 3, hidden: Self.busy + [failed], fitting: 500)
        #expect(waiting.string == "+2 more need you")
        #expect(mixed.string == "+3 more need attention")
        #expect(DockAgentsFormatting.moreCount(for: Self.busy + [failed]) == "3 more need attention")
        // Any hidden item that needs the user still colours the count.
        #expect(mixed.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .systemOrange)
        let ended = view.moreRowText(count: 1, hidden: [failed], fitting: 500)
        #expect(ended.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor == .secondaryLabelColor)
    }

    @Test
    func `the header gives the active count in the rows' own word`() {
        let view = Self.view(tiles: 6, agents: Self.summary(attention: Self.busy))
        #expect(view.headerActiveText(Self.summary(attention: Self.busy)).string == "7 active")
        #expect(view.headerActiveText(Self.summary(active: 140)).string == "99+ active")
    }

    @Test
    func `the workspace label skips a project name that repeats the workspace`() {
        func label(_ name: String, _ project: String) -> String {
            DockAgentsFormatting.workspaceLabel(OrcaWorkspaceRef(
                displayName: name, projectName: project, activationSelector: nil, isFolderWorkspace: false))
        }
        #expect(label("Delta", "delta") == "Delta")
        #expect(label("Delta", "Sample Project") == "Delta (Sample Project)")
        #expect(label("  ", "Sample Project") == "Sample Project")
        #expect(label("", "") == "an unnamed workspace")
    }

    @Test
    func `row words and kinds are short and never empty for attention states`() {
        for state in [OrcaAgentState.needsAnswer, .needsApproval, .failed, .stopped] {
            #expect(!DockAgentsFormatting.stateWord(state).isEmpty)
            #expect(DockAgentsFormatting.stateWord(state).count <= 8)
        }
        #expect(DockAgentsFormatting.kindName(.other) == "Agent")
        #expect(DockAgentsFormatting.shortDuration(30) == "<1m")
        #expect(DockAgentsFormatting.shortDuration(65 * 60) == "1h 5m")
        #expect(DockAgentsFormatting.spokenDuration(65 * 60) == "1 hr 5 min")
    }

    // MARK: - Drawing

    @Test
    func `every state draws at every size without trapping`() async throws {
        let many = Self.busy + [Self.agent(.claude, .stopped, workspace: "Delta Workspace")]
        let summaries: [DockAgentsSummary] = [
            Self.summary(active: 0, peak: 0),
            Self.summary(active: 140, peak: 300, attention: many),
            Self.summary(.notRunning),
            Self.summary(.unreachable, attention: many),
            Self.summary(.formatChanged),
            Self.summary(pause: .pausing),
            Self.summary(pause: .resuming),
            Self.summary(pause: .failed(message: "")),
            Self.summary(pause: .paused(since: Self.now.addingTimeInterval(-7200), resumesAt: nil, agentCount: 120)),
        ]
        let rep = try #require(NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 400, pixelsHigh: 400, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0))
        let context = try #require(NSGraphicsContext(bitmapImageRep: rep))
        for edge in [DockEdge.bottom, .left] {
            for tileSize: CGFloat in [16, 30, 80] {
                for tiles in 1...6 {
                    NSGraphicsContext.saveGraphicsState()
                    NSGraphicsContext.current = context
                    for summary in summaries {
                        let view = Self.view(tiles: tiles, edge: edge, tileSize: tileSize, agents: summary)
                        view.snapshot.providers = tiles == 4 ? [] : [Self.provider]
                        view.draw(view.bounds)
                    }
                    NSGraphicsContext.restoreGraphicsState()
                    // Leave the main actor to other suites between sizes.
                    await Task.yield()
                }
            }
        }
    }
}
