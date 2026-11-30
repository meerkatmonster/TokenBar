import Foundation

// MARK: - Orca agent activity: shared model

// This file is the contract between the Orca feed (reads Orca's runtime and produces snapshots), the Dock panel
// (draws the AGENTS section and the Agents menu) and the pause engine. It holds plain value types and the rules that
// turn Orca's raw states into what Token Bar shows. Keep it free of I/O.
//
// Privacy: these types deliberately have no field for prompt text, replies, tool input or previews. Orca's responses
// carry that text; the feed's decoder must never read it, so it can never reach this model, the panel or a log.

/// What an Orca agent is doing, as Token Bar presents it.
public enum OrcaAgentState: String, Sendable, Equatable, CaseIterable, Codable {
    /// Running a turn.
    case working
    /// Running, but waiting on a background job it started (Orca's "monitoring" working mode).
    case monitoring
    /// Waiting for the user to approve a permission or plan (Orca's `blocked`).
    case needsApproval
    /// Waiting for the user to answer a question (Orca's `waiting`).
    case needsAnswer
    /// The last run ended in failure or was interrupted.
    case failed
    /// The last run was cancelled, superseded or never confirmed.
    case stopped
    /// The last run finished normally.
    case finished
    /// A state string Token Bar does not know. Never counted and never shown as needing attention.
    case unknown

    /// Orca's own definition of active: working (including monitoring) or waiting on the user.
    public var isActive: Bool {
        switch self {
        case .working, .monitoring, .needsApproval, .needsAnswer: true
        case .failed, .stopped, .finished, .unknown: false
        }
    }

    /// Waiting on the user right now.
    public var needsUser: Bool {
        self == .needsApproval || self == .needsAnswer
    }

    /// Ended badly; shown only until the user has looked at it in Orca.
    public var endedBadly: Bool {
        self == .failed || self == .stopped
    }
}

public enum OrcaAgentKind: String, Sendable, Equatable, Codable {
    case claude
    case codex
    case other
}

/// Where an agent runs inside Orca, which decides how a click can open it.
public enum OrcaAgentSurface: Sendable, Equatable, Codable {
    /// An Orca chat. No external route opens the chat tab itself yet, so a click opens its workspace.
    case chat
    /// A terminal agent with its terminal handle (`term_…`), which `orca terminal switch` can focus exactly.
    case terminal(handle: String)
}

/// One agent session, deduplicated by `id`.
public struct OrcaAgent: Sendable, Equatable, Identifiable, Codable {
    /// Orca's session ID. One agent shown in two panes appears once.
    public var id: String
    public var kind: OrcaAgentKind
    public var state: OrcaAgentState
    /// When the current state began.
    public var since: Date?
    /// True until the user has looked at the agent in Orca.
    public var unread: Bool
    public var surface: OrcaAgentSurface
    /// True for an orchestration worker supervised by a coordinator agent. Workers count as agents.
    public var isOrchestrationWorker: Bool
    public var workspace: OrcaWorkspaceRef

    public init(
        id: String,
        kind: OrcaAgentKind,
        state: OrcaAgentState,
        since: Date?,
        unread: Bool,
        surface: OrcaAgentSurface,
        isOrchestrationWorker: Bool,
        workspace: OrcaWorkspaceRef)
    {
        self.id = id
        self.kind = kind
        self.state = state
        self.since = since
        self.unread = unread
        self.surface = surface
        self.isOrchestrationWorker = isOrchestrationWorker
        self.workspace = workspace
    }
}

/// The workspace an agent lives in, and the exact selector that opens it.
public struct OrcaWorkspaceRef: Sendable, Equatable, Hashable, Codable {
    /// Orca's display name for the workspace. It can echo a prompt (Orca auto-names workspaces from the first
    /// message), so the panel shows it only in hover previews and menus, never drawn on the panel itself.
    public var displayName: String
    /// The project (repository) name.
    public var projectName: String
    /// The `--worktree` selector for `orca worktree activate`, validated as either `identity:wt2:local:<uuid>` or,
    /// for a git workspace Orca lists without an identity, `id:<repoId>::<absolute path>`. Nil for folder workspaces,
    /// which the CLI cannot open yet, and when neither form passes validation.
    public var activationSelector: String?
    public var isFolderWorkspace: Bool
    /// The workspace's absolute folder, validated like the selector's path (absolute, normalized, no control
    /// characters). Used only on this Mac, to match a paused agent's working directory to its workspace name. Nil
    /// when Orca did not give a valid one. It prints as a placeholder, so it never reaches a log or a description.
    public var path: OrcaWorkspaceFolder?

    public init(
        displayName: String,
        projectName: String,
        activationSelector: String?,
        isFolderWorkspace: Bool,
        path: OrcaWorkspaceFolder? = nil)
    {
        self.displayName = displayName
        self.projectName = projectName
        self.activationSelector = activationSelector
        self.isFolderWorkspace = isFolderWorkspace
        self.path = path
    }
}

/// A workspace's folder on this Mac. Folder names can echo a prompt (Orca names worktrees after the first message),
/// so the value prints as a placeholder in descriptions and debug output; read `path` only to compare folders.
public struct OrcaWorkspaceFolder: Sendable, Hashable, Codable, CustomStringConvertible, CustomDebugStringConvertible {
    public var path: String

    public init(_ path: String) {
        self.path = path
    }

    public var description: String { "<folder>" }
    public var debugDescription: String { "<folder>" }
}

/// Whether Token Bar can currently see Orca.
public enum OrcaFeedStatus: Sendable, Equatable {
    /// Orca is not installed: the AGENTS section is not shown at all.
    case notInstalled
    /// Orca is installed but not running.
    case notRunning
    /// Orca answered with a shape Token Bar does not understand (an Orca update changed it).
    case formatChanged
    /// Orca is running but did not answer in time; the last snapshot is kept, dimmed.
    case unreachable
    case ready
}

/// What a partial list from Orca left out. The counts are then a lower bound.
public enum OrcaListGap: String, Sendable, Equatable {
    /// Orca cut its list short, or some workspace or its agent list could not be read.
    case workspaces
    /// Some agent rows that could be active could not be read.
    case agents
}

/// One reading of every agent on this Mac.
public struct OrcaAgentsSnapshot: Sendable, Equatable {
    public var status: OrcaFeedStatus
    public var agents: [OrcaAgent]
    public var takenAt: Date

    public init(status: OrcaFeedStatus, agents: [OrcaAgent], takenAt: Date) {
        self.status = status
        self.agents = agents
        self.takenAt = takenAt
    }

    /// Agents counted as active: working, monitoring, or waiting on the user, orchestration workers included.
    public var activeCount: Int {
        self.agents.count { $0.state.isActive }
    }

    /// Agents to surface quietly, most urgent first: everything waiting on the user, then failed or stopped agents
    /// the user has not looked at yet. Within a group, the longest-waiting comes first.
    public var attention: [OrcaAgent] {
        func rank(_ agent: OrcaAgent) -> Int? {
            switch agent.state {
            case .needsApproval: 0
            case .needsAnswer: 1
            case .failed where agent.unread: 2
            case .stopped where agent.unread: 3
            default: nil
            }
        }
        return self.agents
            .compactMap { agent in rank(agent).map { (rank: $0, agent: agent) } }
            .sorted { lhs, rhs in
                if lhs.rank != rhs.rank { return lhs.rank < rhs.rank }
                return (lhs.agent.since ?? .distantFuture) < (rhs.agent.since ?? .distantFuture)
            }
            .map(\.agent)
    }

    public static func unavailable(_ status: OrcaFeedStatus, at date: Date = Date()) -> Self {
        Self(status: status, agents: [], takenAt: date)
    }
}

// MARK: - What the Dock panel draws

/// The AGENTS section's input. `nil` on `DockPanelSnapshot.agents` means the section is off or Orca is not installed.
public struct DockAgentsSummary: Sendable, Equatable {
    public var status: OrcaFeedStatus
    public var activeCount: Int
    /// The most agents active at once today, counted while Token Bar was running.
    public var peakToday: Int
    public var peakAt: Date?
    /// Most urgent first (see `OrcaAgentsSnapshot.attention`).
    public var attention: [OrcaAgent]
    public var pause: AgentPauseState
    /// When the snapshot behind this summary was taken, for staleness.
    public var takenAt: Date
    /// What Orca's answer left out, or nil when it was complete. A partial count is a lower bound.
    public var gap: OrcaListGap?
    /// False when there is no usable count (Orca stopped answering long enough ago that the last list was dropped).
    public var isCountKnown: Bool
    /// True when the counts come from an earlier answer, dated `takenAt`, not from this poll.
    public var isHeldOver: Bool
    /// True when Orca's last poll timed out but it answered recently: it is slow, not gone.
    public var isSlow: Bool

    /// False when Orca left workspaces or agents out of its answer: the counts are then a lower bound.
    public var isComplete: Bool {
        self.gap == nil
    }

    public init(
        status: OrcaFeedStatus,
        activeCount: Int,
        peakToday: Int,
        peakAt: Date?,
        attention: [OrcaAgent],
        pause: AgentPauseState,
        takenAt: Date,
        gap: OrcaListGap? = nil,
        isCountKnown: Bool = true,
        isHeldOver: Bool = false,
        isSlow: Bool = false)
    {
        self.status = status
        self.activeCount = activeCount
        self.peakToday = peakToday
        self.peakAt = peakAt
        self.attention = attention
        self.pause = pause
        self.takenAt = takenAt
        self.gap = gap
        self.isCountKnown = isCountKnown
        self.isHeldOver = isHeldOver
        self.isSlow = isSlow
    }

    /// Whether the figures are drawn dimmed, like a provider row whose figures are out of date: Orca is not
    /// answering, the list is partial, or it was held over from an earlier answer. A pause is never dimmed.
    public var isDimmed: Bool {
        guard !self.pause.isPaused else { return false }
        return self.status == .unreachable || !self.isComplete || self.isHeldOver
    }
}

// MARK: - Feed and panel interfaces

/// Today's peak of concurrently active agents, counted while Token Bar runs.
public struct OrcaAgentsPeak: Sendable, Equatable {
    public var count: Int
    public var at: Date?

    public init(count: Int, at: Date?) {
        self.count = count
        self.at = at
    }

    public static let none = OrcaAgentsPeak(count: 0, at: nil)
}

/// The Orca feed as the app sees it: polls Orca, records the daily peak, and delivers both on the main actor.
@MainActor
public protocol OrcaAgentFeeding: AnyObject {
    /// Starts polling. `onUpdate` receives every new snapshot with today's peak.
    func start(onUpdate: @escaping @MainActor (OrcaAgentsSnapshot, OrcaAgentsPeak) -> Void)
    /// Stops polling and saves the peak record.
    func stop()
    /// Polls now, for example when the Agents menu opens.
    func refreshNow()
}

/// Which part of the usage panel's AGENTS section a click landed on. The panel reports it through
/// `DockPanelController.onAgentsClick`; a click anywhere else keeps opening the usage menu.
public enum DockAgentsHitTarget: Sendable, Equatable {
    /// The section body, or the compact badge: opens the Agents menu.
    case agents
    /// The pause glyph in the section header: opens the pause menu.
    case pauseButton
    /// The Resume control shown while paused: resumes at once, without a menu.
    case resumeButton
}
