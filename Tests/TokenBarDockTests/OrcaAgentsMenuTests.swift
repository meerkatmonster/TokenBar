import AppKit
import Foundation
import Testing
@testable import TokenBarDock

/// Fixtures use made-up workspace and project names only.
@MainActor
struct OrcaAgentsMenuTests {
    static let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Menu subtitles exist from macOS 14.4; the menu folds them into the title before that.
    static func subtitle(_ item: NSMenuItem?) -> String? {
        guard let item else { return nil }
        if #available(macOS 14.4, *) { return item.subtitle }
        return nil
    }

    static func workspace(_ name: String, project: String = "Lighthouse", folder: Bool = false) -> OrcaWorkspaceRef {
        OrcaWorkspaceRef(
            displayName: name,
            projectName: project,
            activationSelector: folder ? nil : "identity:wt2:local:0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0",
            isFolderWorkspace: folder)
    }

    static func agent(
        _ id: String,
        _ state: OrcaAgentState,
        minutesAgo: Double = 3,
        kind: OrcaAgentKind = .claude,
        unread: Bool = true,
        surface: OrcaAgentSurface = .chat,
        worker: Bool = false,
        workspace: OrcaWorkspaceRef = Self.workspace("harbor-fix"))
        -> OrcaAgent
    {
        OrcaAgent(
            id: id,
            kind: kind,
            state: state,
            since: Self.now.addingTimeInterval(-minutesAgo * 60),
            unread: unread,
            surface: surface,
            isOrchestrationWorker: worker,
            workspace: workspace)
    }

    final class Recorder {
        var opened: [String] = []
        var commands: [String] = []
    }

    static func actions(_ recorder: Recorder) -> OrcaAgentsMenuActions {
        OrcaAgentsMenuActions(
            open: { recorder.opened.append($0.id) },
            pauseAll: { recorder.commands.append("pause") },
            resumeAll: { recorder.commands.append("resume") },
            openOrca: { recorder.commands.append("orca") },
            openSettings: { recorder.commands.append("settings") })
    }

    static func menu(
        _ agents: [OrcaAgent],
        status: OrcaFeedStatus = .ready,
        peak: OrcaAgentsPeak = OrcaAgentsPeak(count: 12, at: Date(timeIntervalSince1970: 1_799_990_000)),
        pause: AgentPauseState = .running,
        includesEnded: Bool = true,
        recorder: Recorder = Recorder())
        -> NSMenu
    {
        OrcaAgentsMenu.make(
            snapshot: OrcaAgentsSnapshot(status: status, agents: agents, takenAt: Self.now),
            peak: peak,
            pause: pause,
            includesEnded: includesEnded,
            now: Self.now,
            actions: Self.actions(recorder))
    }

    /// Every visible line, with notes' text, so ordering can be checked in one place.
    static func lines(_ menu: NSMenu) -> [String] {
        menu.items.map { item in
            if item.isSeparatorItem { return "---" }
            if let readOnly = item as? SystemStatsReadOnlyItem, case let .note(text, _) = readOnly.content {
                return text.replacingOccurrences(of: "\n", with: " ")
            }
            return item.title
        }
    }

    static func item(_ menu: NSMenu, titled title: String) -> NSMenuItem? {
        menu.items.first { $0.title == title }
    }

    static func choose(_ item: NSMenuItem?) {
        guard let item, let action = item.action, let target = item.target as? NSObject else { return }
        target.perform(action, with: item)
    }

    // MARK: - Contents and order

    @Test
    func `the menu runs from the header through needs you, ended and working to the commands and footer`() {
        let agents = [
            Self.agent("a-working", .working, minutesAgo: 20, workspace: Self.workspace("tidal-docs")),
            Self.agent("a-question", .needsAnswer, minutesAgo: 3),
            Self.agent("a-approval", .needsApproval, minutesAgo: 1, kind: .codex,
                       workspace: Self.workspace("track-a", project: "Pantry")),
            Self.agent("a-stopped", .stopped, minutesAgo: 12, workspace: Self.workspace("main", project: "Beacon")),
        ]
        let lines = Self.lines(Self.menu(agents))
        let peakTime = AgentMenuFormatting.time(Date(timeIntervalSince1970: 1_799_990_000))

        #expect(lines == [
            "Orca Agents",
            "3 active now · peak today 12 at \(peakTime)",
            "---",
            "Needs You (2)",
            "Pantry / track-a",
            "Lighthouse / harbor-fix",
            "---",
            "Failed or Stopped (1)",
            "Beacon / main",
            "---",
            "Working (1)",
            "---",
            "Pause All Agents…",
            "Open Orca",
            "Agent Settings…",
            "---",
            OrcaAgentsMenu.footer,
        ])
    }

    @Test
    func `rows say the kind, state and how long ago, and a chat's tooltip says it opens the workspace`() throws {
        let menu = Self.menu([
            Self.agent("q", .needsAnswer, minutesAgo: 3),
            Self.agent("t", .needsApproval, minutesAgo: 75, kind: .codex, surface: .terminal(handle: "term_abc"),
                       workspace: Self.workspace("track-a", project: "Pantry")),
        ])
        let question = try #require(Self.item(menu, titled: "Lighthouse / harbor-fix"))
        let approval = try #require(Self.item(menu, titled: "Pantry / track-a"))

        #expect(Self.subtitle(question) == "Claude asks a question · 3 min ago")
        #expect(Self.subtitle(approval) == "Codex wants approval · 1 hr 15 min ago")
        #expect(question.toolTip
            == "Lighthouse / harbor-fix — Claude asks a question · 3 min ago — Opens the workspace")
        #expect(question.isEnabled && approval.isEnabled)
    }

    @Test
    func `choosing a row opens that agent and the commands run their actions`() {
        let recorder = Recorder()
        let menu = Self.menu([Self.agent("q", .needsAnswer)], recorder: recorder)

        Self.choose(Self.item(menu, titled: "Lighthouse / harbor-fix"))
        Self.choose(Self.item(menu, titled: "Pause All Agents…"))
        Self.choose(Self.item(menu, titled: "Open Orca"))
        Self.choose(Self.item(menu, titled: "Agent Settings…"))

        #expect(recorder.opened == ["q"])
        #expect(recorder.commands == ["pause", "orca", "settings"])
    }

    @Test
    func `failed and stopped agents show only while unread and only when included`() {
        let agents = [
            Self.agent("unread", .failed, unread: true),
            Self.agent("read", .stopped, unread: false, workspace: Self.workspace("seen")),
        ]
        let included = Self.lines(Self.menu(agents))
        let excluded = Self.lines(Self.menu(agents, includesEnded: false))

        #expect(included.contains("Failed or Stopped (1)"))
        #expect(included.contains("Lighthouse / harbor-fix"))
        #expect(!included.contains("Lighthouse / seen"))
        #expect(!excluded.contains { $0.hasPrefix("Failed or Stopped") })
        #expect(excluded.contains("Nothing needs you"))
    }

    @Test
    func `working agents are grouped by workspace in the submenu`() throws {
        let menu = Self.menu([
            Self.agent("w1", .working, minutesAgo: 5, workspace: Self.workspace("zeta", project: "Orchard")),
            Self.agent("w2", .monitoring, minutesAgo: 30, kind: .codex, worker: true,
                       workspace: Self.workspace("alpha", project: "Orchard")),
            Self.agent("w3", .working, minutesAgo: 50, workspace: Self.workspace("zeta", project: "Orchard")),
            Self.agent("done", .finished, unread: true),
        ])
        let working = try #require(Self.item(menu, titled: "Working (3)"))
        let submenu = try #require(working.submenu)

        #expect(Self.lines(submenu) == [
            "Orchard / alpha",
            "Codex worker waiting on a job · 30 min ago",
            "---",
            "Orchard / zeta",
            "Claude working · 50 min ago",
            "Claude working · 5 min ago",
        ])
        #expect((Self.subtitle(submenu.items[1]) ?? "").isEmpty)
        #expect(submenu.items[1].toolTip?.hasSuffix("Opens the workspace") == true)
    }

    @Test
    func `with nothing working the working item is disabled and has no submenu`() throws {
        let item = try #require(Self.item(Self.menu([Self.agent("q", .needsAnswer)]), titled: "Working (0)"))
        #expect(!item.isEnabled)
        #expect(item.submenu == nil)
    }

    @Test
    func `a long attention list moves the rest into a more submenu`() throws {
        let agents = (0..<9).map { index in
            Self.agent(
                "q\(index)",
                .needsAnswer,
                minutesAgo: Double(10 - index),
                workspace: Self.workspace("ws-\(index)"))
        }
        let menu = Self.menu(agents)
        let rows = menu.items.filter { $0.title.hasPrefix("Lighthouse / ws-") }
        let more = try #require(Self.item(menu, titled: "4 More"))

        #expect(rows.count == OrcaAgentsMenu.rowsPerSection - 1)
        #expect(more.submenu?.items.count == 4)
        #expect(Self.lines(menu).contains("Needs You (9)"))
    }

    // MARK: - Status and pause

    @Test
    func `orca not running keeps today's peak and offers no agent rows`() {
        let lines = Self.lines(Self.menu([], status: .notRunning, peak: OrcaAgentsPeak(count: 4, at: nil)))
        #expect(lines.prefix(3) == ["Orca Agents", "Orca is not running", "Peak today 4"])
        #expect(!lines.contains { $0.hasPrefix("Working") })
        #expect(lines.contains("Open Orca"))
    }

    @Test
    func `a changed format and an unreachable orca say so`() {
        let changed = Self.lines(Self.menu([], status: .formatChanged))
        #expect(changed.contains("Orca changed how it reports agents"))

        let stale = Self.lines(Self.menu([Self.agent("w", .working)], status: .unreachable))
        #expect(stale.contains("Orca is not answering"))
        #expect(stale.contains("Working (1)"))
    }

    @Test(arguments: [OrcaFeedStatus.notRunning, .formatChanged, .notInstalled])
    func `pause all is disabled when Orca cannot be read`(status: OrcaFeedStatus) {
        let menu = Self.menu([], status: status)
        #expect(Self.item(menu, titled: "Pause All Agents…")?.isEnabled == false)
        #expect(Self.item(menu, titled: "Open Orca")?.isEnabled == true)
    }

    @Test(arguments: [OrcaFeedStatus.ready, .unreachable])
    func `pause all stays available while Orca answers or is slow`(status: OrcaFeedStatus) {
        #expect(Self.item(Self.menu([], status: status), titled: "Pause All Agents…")?.isEnabled == true)
    }

    @Test
    func `while paused the menu offers resume and says how long`() {
        let pause = AgentPauseState.paused(since: Self.now.addingTimeInterval(-12 * 60), resumesAt: nil, agentCount: 9)
        let recorder = Recorder()
        let menu = Self.menu([], pause: pause, recorder: recorder)
        let lines = Self.lines(menu)

        #expect(lines.contains("9 agents paused for 12 min"))
        // Orca still counts paused agents as working, so the menu does not repeat that count.
        #expect(!lines.contains { $0.contains("active now") })
        #expect(lines.contains { $0.hasPrefix("Peak today 12 at ") })
        #expect(!lines.contains("Pause All Agents…"))
        Self.choose(Self.item(menu, titled: "Resume All Agents"))
        #expect(recorder.commands == ["resume"])
    }

    @Test
    func `a failed pause still offers resume, and work in progress is not clickable`() {
        #expect(Self.lines(Self.menu([], pause: .failed(message: "Agents could not be paused")))
            .contains("Resume All Agents"))
        let pausing = Self.item(Self.menu([], pause: .pausing), titled: "Pausing Agents…")
        #expect(pausing?.isEnabled == false)
    }

    @Test
    func `the footer is disabled`() {
        let footer = Self.item(Self.menu([]), titled: OrcaAgentsMenu.footer)
        #expect(footer?.isEnabled == false)
    }

    // MARK: - Wording

    @Test
    func `locations collapse when the workspace is the project's own name`() {
        #expect(OrcaAgentsMenu.location(Self.workspace("Lighthouse")) == "Lighthouse")
        #expect(OrcaAgentsMenu.location(Self.workspace("  ", project: "Pantry")) == "Pantry")
        #expect(OrcaAgentsMenu.location(Self.workspace("main", project: "")) == "main")
        #expect(OrcaAgentsMenu.location(Self.workspace("", project: "")) == "Workspace")
    }

    @Test
    func `durations are spelled out for voiceover`() {
        #expect(AgentMenuFormatting.ago(since: Self.now.addingTimeInterval(-20), now: Self.now) == "just now")
        #expect(AgentMenuFormatting.duration(59) == "less than a minute")
        #expect(AgentMenuFormatting.duration(3 * 60) == "3 min")
        #expect(AgentMenuFormatting.duration(2 * 3600) == "2 hr")
        #expect(AgentMenuFormatting.duration(26 * 3600) == "1 day")
        #expect(AgentMenuFormatting.duration(80 * 3600) == "3 days")
    }

    @Test
    func `no row text comes from anything but names, kind and state`() {
        // The model has no prompt field; this guards the wording from growing one by accident.
        let menu = Self.menu([Self.agent("session-secret-id", .needsAnswer)])
        let text = menu.items.map { [$0.title, Self.subtitle($0) ?? "", $0.toolTip ?? ""].joined() }.joined()
        #expect(!text.contains("session-secret-id"))
    }
}
