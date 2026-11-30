import Foundation

// MARK: - Orca's worktree list, decoded by whitelist

/// Turns Orca's `worktree.ps` result (from the runtime socket, or from `orca worktree ps --json`) into agents.
///
/// Privacy: every type below declares only the fields Token Bar needs. Orca's rows also carry the agent's prompt, its
/// last reply, tool input, previews, comments and titles; no type has a property for them, so that text is never
/// decoded into a Swift value and can never reach the model, the panel or a log.
///
/// Tolerance: a row missing a required field is dropped on its own. The reading says it is incomplete only when that
/// row could be an active agent (its state is missing, or anything but `done`): a dropped finished row cannot change
/// the counts. An unknown state string maps to `.unknown`. A change to the overall shape (no `worktrees` array, no
/// workspace with a readable `agents` array, or agent rows that all fail to decode) reports `.formatChanged`.
///
/// Identity: a row is known by its session ID, its terminal handle (`term_…`) and its pane key, whichever it has.
/// Orca sends the pane key on every row; it is the only key left for a terminal agent whose pane is parked (no live
/// handle) and that has no session ID. Rows sharing any key are one agent, so a session shown in two panes, or a
/// pane listed once with its session and once without, is counted once.
public enum OrcaPsParser {
    public enum Outcome: Sendable, Equatable {
        /// `gap` says what a partial list left out; nil when it is complete.
        case agents([OrcaAgent], gap: OrcaListGap?)
        case formatChanged
    }

    // MARK: Entry points

    /// Parses a whole response: the runtime's envelope (`{id, ok, result, _meta}`, which the CLI prints too) or a
    /// bare result. Returns nil when the envelope reports failure (`ok: false`).
    public static func parse(_ data: Data) -> Outcome? {
        let decoder = JSONDecoder()
        if let envelope = try? decoder.decode(Envelope.self, from: data), envelope.isEnvelope {
            if envelope.ok == false { return nil }
            guard let result = envelope.result else { return .formatChanged }
            return self.agents(from: result)
        }
        guard let result = try? decoder.decode(WorktreePS.self, from: data) else { return .formatChanged }
        return self.agents(from: result)
    }

    /// Why a reading is incomplete, for diagnostics: counts only, never names, keys or text.
    struct Coverage: Sendable, Equatable {
        public var worktrees = 0
        public var readableWorktrees = 0
        public var worktreesWithAgents = 0
        public var rawRows = 0
        public var decodedRows = 0
        /// Rows dropped that could have been active agents: these are what make the reading incomplete.
        public var droppedActiveRows = 0
        public var truncated = false
        public var totalCount: Int?

        public init() {}

        /// Orca left workspaces out, or some workspace's agent list could not be read.
        public var isMissingWorkspaces: Bool {
            self.truncated || self.readableWorktrees < self.worktrees
                || self.worktreesWithAgents < self.readableWorktrees
                || self.totalCount.map { $0 > self.worktrees } ?? false
        }

        /// What the list left out, workspaces first (they can hide any number of agents); nil when complete.
        public var gap: OrcaListGap? {
            if self.isMissingWorkspaces { return .workspaces }
            return self.droppedActiveRows > 0 ? .agents : nil
        }
    }

    /// Maps a decoded result to agents, deduplicated by identity (see the type's notes).
    ///
    /// The reading is complete only when Orca listed every workspace (`truncated` false, and no fewer rows than
    /// `totalCount`), every workspace's agent list could be read, and no row that could be active was dropped. An
    /// incomplete count is a lower bound.
    public static func agents(from result: WorktreePS) -> Outcome {
        self.read(result).outcome
    }

    /// ``agents(from:)`` with the counts behind its completeness.
    static func read(_ result: WorktreePS) -> (outcome: Outcome, coverage: Coverage) {
        var coverage = Coverage()
        coverage.worktrees = result.worktrees.count
        coverage.truncated = result.truncated
        coverage.totalCount = result.totalCount
        var merger = AgentMerger()
        for worktree in result.worktrees.compactMap(\.value) {
            coverage.readableWorktrees += 1
            // Orca lists `agents` on every workspace, empty when it has none. Absent or retyped, this workspace's
            // agents are unknown, not zero.
            guard let rows = worktree.agents else { continue }
            coverage.worktreesWithAgents += 1
            coverage.rawRows += rows.count
            let workspace = self.workspace(of: worktree)
            for row in rows {
                guard let row = row.value else {
                    // No readable state: it could be anything, including active.
                    coverage.droppedActiveRows += 1
                    continue
                }
                guard let (agent, keys) = self.agent(from: row, in: workspace) else {
                    // A finished agent Token Bar cannot identify does not change the counts.
                    if row.state != "done" { coverage.droppedActiveRows += 1 }
                    continue
                }
                coverage.decodedRows += 1
                merger.add(agent, keys: keys)
            }
        }
        // Rows exist but none could be read: Orca renamed or retyped something every row depends on.
        if coverage.rawRows > 0, coverage.decodedRows == 0 { return (.formatChanged, coverage) }
        // Worktrees exist but none could be read, or none carries a readable agent list: same.
        if !result.worktrees.isEmpty, coverage.readableWorktrees == 0 || coverage.worktreesWithAgents == 0 {
            return (.formatChanged, coverage)
        }
        return (.agents(merger.agents, gap: coverage.gap), coverage)
    }

    // MARK: State mapping

    /// Orca's state, activity status, working mode and outcome as one Token Bar state (study §3, and the state and
    /// outcome sets in Orca's plugin host API types).
    public static func state(
        state: String,
        activityStatus: String?,
        workingMode: String?,
        outcome: String?) -> OrcaAgentState
    {
        switch state {
        case "working":
            return activityStatus == "monitoring" || workingMode == "monitoring" ? .monitoring : .working
        case "blocked":
            return .needsApproval
        case "waiting":
            return .needsAnswer
        case "done":
            switch outcome {
            case "failure", "interruption": return .failed
            case "cancellation", "superseded", "unconfirmed": return .stopped
            case "success": return .finished
            default: break
            }
            switch activityStatus {
            case "failed": return .failed
            case "interrupted": return .stopped
            default: return .finished
            }
        default:
            return .unknown
        }
    }

    // MARK: Selector validation

    /// The workspace selector Token Bar hands to `orca worktree activate --worktree`: `identity:wt2:local:<uuid>`
    /// when the workspace has a valid identity (a lowercase UUID, exactly what the action side accepts; Orca's value
    /// is passed verbatim, never re-cased, so an uppercase one falls through to the worktree ID), otherwise
    /// `id:<repoId>::<absolute path>` when its worktree ID passes ``isWorktreeID(_:repoID:)``, otherwise nil.
    /// Nothing else is ever passed.
    public static func activationSelector(
        identityKey: String?,
        worktreeID: String? = nil,
        repoID: String? = nil) -> String?
    {
        if let key = identityKey, self.isLocalIdentityKey(key) { return "identity:\(key)" }
        if let worktreeID, self.isWorktreeID(worktreeID, repoID: repoID) { return "id:\(worktreeID)" }
        return nil
    }

    /// The longest worktree path accepted: `PATH_MAX`.
    static let maximumWorktreePathLength = 1024

    /// `<repoId>::<absolute path>`, Orca's worktree ID, accepted only when it is unambiguous: the repo ID is a UUID
    /// (and equals `repoID` when the row names one), and the path is absolute, normalized (no empty, `.` or `..`
    /// components, no trailing slash), at most ``maximumWorktreePathLength`` bytes, and free of control characters.
    static func isWorktreeID(_ worktreeID: String, repoID: String?) -> Bool {
        guard let separator = worktreeID.range(of: "::") else { return false }
        let repo = worktreeID[..<separator.lowerBound]
        let path = worktreeID[separator.upperBound...]
        guard self.isUUID(repo), repoID.map({ $0 == repo }) ?? true else { return false }
        return self.isWorkspacePath(path)
    }

    /// An absolute, normalized folder path: no empty, `.` or `..` components, no trailing slash, at most
    /// ``maximumWorktreePathLength`` bytes, and free of control and format characters.
    static func isWorkspacePath(_ path: Substring) -> Bool {
        guard path.hasPrefix("/"), path.count > 1, path.utf8.count <= self.maximumWorktreePathLength,
              !path.unicodeScalars.contains(where: { $0.properties.generalCategory == .control
                  || $0.properties.generalCategory == .format || $0 == "\u{2028}" || $0 == "\u{2029}" })
        else { return false }
        let components = path.dropFirst().split(separator: "/", omittingEmptySubsequences: false)
        return components.allSatisfy { !$0.isEmpty && $0 != "." && $0 != ".." }
    }

    /// The workspace's folder: its `path` field when valid, otherwise the path inside a valid worktree ID.
    static func workspacePath(path: String?, worktreeID: String?, repoID: String?) -> String? {
        if let path, self.isWorkspacePath(Substring(path)) { return path }
        guard let worktreeID, self.isWorktreeID(worktreeID, repoID: repoID),
              let separator = worktreeID.range(of: "::")
        else { return nil }
        return String(worktreeID[separator.upperBound...])
    }

    /// A terminal handle `orca terminal switch --terminal` accepts: `term_` and up to 128 safe characters.
    public static func isTerminalHandle(_ value: String) -> Bool {
        let body = value.utf8.dropFirst(5)
        return value.hasPrefix("term_") && !body.isEmpty && body.count <= 128 && body.allSatisfy(self.isHandleByte)
    }

    static func isLocalIdentityKey(_ key: String) -> Bool {
        let prefix = "wt2:local:"
        guard key.hasPrefix(prefix) else { return false }
        return self.isUUID(Substring(key.dropFirst(prefix.count)), lowercaseOnly: true)
    }

    /// 8-4-4-4-12 hex digits. `lowercaseOnly` for identity keys, which `OrcaActions` accepts in lowercase only.
    static func isUUID(_ value: Substring, lowercaseOnly: Bool = false) -> Bool {
        let groups = value.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { group in
            group.utf8.allSatisfy { self.isHexByte($0) && !(lowercaseOnly && (0x41...0x46).contains($0)) }
        }
    }

    /// Orca's session IDs are UUIDs; anything short and made of identifier characters is accepted, so a format
    /// tweak does not drop every agent.
    static func isSessionID(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 && value.utf8.allSatisfy { self.isHandleByte($0) || $0 == 0x2E }
    }

    private static func isHexByte(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x46).contains(byte) || (0x61...0x66).contains(byte)
    }

    /// Letters, digits, `_` and `-`.
    private static func isHandleByte(_ byte: UInt8) -> Bool {
        (0x30...0x39).contains(byte) || (0x41...0x5A).contains(byte) || (0x61...0x7A).contains(byte)
            || byte == 0x5F || byte == 0x2D
    }

    // MARK: Rows to model

    private static func workspace(of worktree: Worktree) -> OrcaWorkspaceRef {
        let isFolder = worktree.workspaceKind == "folder-workspace"
        let project = worktree.repo ?? ""
        return OrcaWorkspaceRef(
            displayName: worktree.displayName ?? project,
            projectName: project,
            // Folder workspaces cannot be activated from the CLI yet. A git workspace without a valid identity falls
            // back to its worktree ID.
            activationSelector: isFolder ? nil : self.activationSelector(
                identityKey: worktree.identity?.key, worktreeID: worktree.worktreeId, repoID: worktree.repoId),
            isFolderWorkspace: isFolder,
            path: self.workspacePath(path: worktree.path, worktreeID: worktree.worktreeId, repoID: worktree.repoId)
                .map(OrcaWorkspaceFolder.init))
    }

    /// The longest pane key accepted as an identity.
    static let maximumPaneKeyLength = 256

    /// Orca's pane key (`<tab>:<leaf>`, IDs only): identifier characters, `.` and `:`, at most
    /// ``maximumPaneKeyLength`` bytes. Anything else is not used, so no text can become an identity.
    static func isPaneKey(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= self.maximumPaneKeyLength
            && value.utf8.allSatisfy { self.isHandleByte($0) || $0 == 0x2E || $0 == 0x3A }
    }

    /// A row's agent and every key it is known by, or nil when it has no usable identity.
    private static func agent(from row: AgentRow, in workspace: OrcaWorkspaceRef) -> (OrcaAgent, AgentKeys)? {
        let keys = AgentKeys(
            session: row.orcaSessionId.flatMap { self.isSessionID($0) ? $0 : nil },
            terminal: row.address.flatMap { self.isTerminalHandle($0) ? $0 : nil },
            pane: row.paneKey.flatMap { self.isPaneKey($0) ? $0 : nil })
        guard let id = keys.preferredID else { return nil }
        let state = self.state(
            state: row.state,
            activityStatus: row.activity?.status,
            workingMode: row.workingMode ?? row.activity?.workingMode,
            outcome: row.mainAgent?.outcome)
        let agent = OrcaAgent(
            id: id,
            kind: self.kind(row.agentType),
            state: state,
            since: self.date(milliseconds: row.stateStartedAt ?? row.mainAgent?.stateStartedAt),
            unread: row.activity?.unread ?? false,
            // Without a live terminal handle, opening the agent lands on its workspace.
            surface: keys.terminal.map { .terminal(handle: $0) } ?? .chat,
            isOrchestrationWorker: row.activity?.foldedChild == true || row.activity?.hasParent == true
                || row.hasParentPane,
            workspace: workspace)
        return (agent, keys)
    }

    /// The keys one row is known by. Pane keys get a prefix so they can never equal a session ID.
    struct AgentKeys {
        var session: String?
        var terminal: String?
        var pane: String?

        /// The session ID; for a terminal agent without one, its handle; for a parked pane, its pane key.
        var preferredID: String? {
            self.session ?? self.terminal ?? self.pane.map { "pane:" + $0 }
        }

        var all: [String] {
            [self.session.map { "session:" + $0 }, self.terminal.map { "terminal:" + $0 },
             self.pane.map { "pane:" + $0 }].compactMap(\.self)
        }

        mutating func absorb(_ other: AgentKeys) {
            self.session = self.session ?? other.session
            self.terminal = self.terminal ?? other.terminal
            self.pane = self.pane ?? other.pane
        }
    }

    /// Groups rows that share any key into one agent, in first-seen order.
    struct AgentMerger {
        private var groups: [(agent: OrcaAgent, keys: AgentKeys)?] = []
        private var groupByKey: [String: Int] = [:]

        var agents: [OrcaAgent] {
            self.groups.compactMap { $0?.agent }
        }

        mutating func add(_ agent: OrcaAgent, keys: AgentKeys) {
            let matches = Set(keys.all.compactMap { self.groupByKey[$0] }).sorted()
            guard let survivor = matches.first, var group = self.groups[survivor] else {
                self.groups.append((agent, keys))
                for key in keys.all { self.groupByKey[key] = self.groups.count - 1 }
                return
            }
            group.agent = OrcaPsParser.merge(group.agent, agent)
            group.keys.absorb(keys)
            // A row can join two groups seen apart so far (one by session, one by pane): they are one agent.
            for other in matches.dropFirst() {
                guard let absorbed = self.groups[other] else { continue }
                group.agent = OrcaPsParser.merge(group.agent, absorbed.agent)
                group.keys.absorb(absorbed.keys)
                self.groups[other] = nil
            }
            group.agent.id = group.keys.preferredID ?? group.agent.id
            self.groups[survivor] = group
            for key in group.keys.all { self.groupByKey[key] = survivor }
            for (key, index) in self.groupByKey where matches.contains(index) { self.groupByKey[key] = survivor }
        }
    }

    private static func kind(_ agentType: String?) -> OrcaAgentKind {
        guard let type = agentType?.lowercased() else { return .other }
        if type.hasPrefix("claude") { return .claude }
        if type.hasPrefix("codex") { return .codex }
        return .other
    }

    /// Epoch milliseconds between 2000 and 3000; anything else is not a time Orca meant.
    private static func date(milliseconds: Double?) -> Date? {
        guard let milliseconds, milliseconds.isFinite, milliseconds > 946_684_800_000,
              milliseconds < 32_503_680_000_000
        else { return nil }
        return Date(timeIntervalSince1970: milliseconds / 1000)
    }

    /// One agent listed twice: keep the more urgent reading, and whatever either row knows.
    fileprivate static func merge(_ first: OrcaAgent, _ second: OrcaAgent) -> OrcaAgent {
        var kept = self.urgency(second.state) > self.urgency(first.state) ? second : first
        kept.unread = first.unread || second.unread
        kept.isOrchestrationWorker = first.isOrchestrationWorker || second.isOrchestrationWorker
        if case .chat = kept.surface {
            for other in [first, second] {
                if case .terminal = other.surface { kept.surface = other.surface }
            }
        }
        return kept
    }

    private static func urgency(_ state: OrcaAgentState) -> Int {
        switch state {
        case .needsApproval: 7
        case .needsAnswer: 6
        case .working: 5
        case .monitoring: 4
        case .failed: 3
        case .stopped: 2
        case .finished: 1
        case .unknown: 0
        }
    }

    // MARK: - Whitelisted wire types

    /// The runtime's frame, as both the socket and `orca … --json` print it. Only these fields are read.
    struct Envelope: Decodable {
        var id: String?
        var ok: Bool?
        var result: WorktreePS?
        var isEnvelope: Bool

        private enum CodingKeys: String, CodingKey {
            case id, ok, result
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.isEnvelope = container.contains(.ok) && (container.contains(.result) || container.contains(.id))
            self.id = try? container.decodeIfPresent(String.self, forKey: .id)
            self.ok = try? container.decodeIfPresent(Bool.self, forKey: .ok)
            self.result = try? container.decodeIfPresent(WorktreePS.self, forKey: .result)
        }
    }

    /// `worktree.ps`'s result. `worktrees` is the one required field: without it the format has changed.
    public struct WorktreePS: Decodable, Sendable {
        var worktrees: [Lossy<Worktree>]
        /// Orca limits how many worktrees one call lists; true means some were left out.
        public var truncated: Bool
        /// How many worktrees Orca has in all, when it says.
        public var totalCount: Int?

        private enum CodingKeys: String, CodingKey {
            case worktrees, truncated, totalCount
        }

        public init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.worktrees = try container.decode([Lossy<Worktree>].self, forKey: .worktrees)
            // A `truncated` of another type is not proof that nothing was left out.
            self.truncated = container.contains(.truncated)
                ? (try? container.decode(Bool.self, forKey: .truncated)) ?? true
                : false
            self.totalCount = container.lenient(Int.self, .totalCount)
        }
    }

    struct Worktree: Decodable, Sendable {
        var workspaceKind: String?
        var repo: String?
        var repoId: String?
        var worktreeId: String?
        var path: String?
        var displayName: String?
        var identity: Identity?
        var agents: [Lossy<AgentRow>]?

        private enum CodingKeys: String, CodingKey {
            case workspaceKind, repo, repoId, worktreeId, path, displayName, identity, agents
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.workspaceKind = container.lenient(String.self, .workspaceKind)
            self.repo = container.lenient(String.self, .repo)
            self.repoId = container.lenient(String.self, .repoId)
            self.worktreeId = container.lenient(String.self, .worktreeId)
            self.path = container.lenient(String.self, .path)
            self.displayName = container.lenient(String.self, .displayName)
            self.identity = container.lenient(Identity.self, .identity)
            self.agents = container.lenient([Lossy<AgentRow>].self, .agents)
        }
    }

    struct Identity: Decodable, Sendable {
        var key: String?

        private enum CodingKeys: String, CodingKey {
            case key
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.key = container.lenient(String.self, .key)
        }
    }

    /// One agent row. `state` is required; everything else is optional and a wrong type reads as absent, so one
    /// retyped field does not cost the whole row. The row's `children[]` (subagents and tool commands inside the
    /// agent) is deliberately not declared: they are not agents.
    struct AgentRow: Decodable, Sendable {
        var state: String
        var orcaSessionId: String?
        var address: String?
        /// Orca's pane ID pair (`<tab>:<leaf>`): an identity of last resort, never shown.
        var paneKey: String?
        var agentType: String?
        var stateStartedAt: Double?
        var workingMode: String?
        var hasParentPane: Bool
        var mainAgent: MainAgent?
        var activity: Activity?

        private enum CodingKeys: String, CodingKey {
            case state, orcaSessionId, address, paneKey, agentType, stateStartedAt, workingMode, parentPaneKey
            case mainAgent, activity
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.state = try container.decode(String.self, forKey: .state)
            self.orcaSessionId = container.lenient(String.self, .orcaSessionId)
            self.address = container.lenient(String.self, .address)
            self.paneKey = container.lenient(String.self, .paneKey)
            self.agentType = container.lenient(String.self, .agentType)
            self.stateStartedAt = container.lenient(Double.self, .stateStartedAt)
            self.workingMode = container.lenient(String.self, .workingMode)
            self.hasParentPane = container.isPresent(.parentPaneKey)
            self.mainAgent = container.lenient(MainAgent.self, .mainAgent)
            self.activity = container.lenient(Activity.self, .activity)
        }
    }

    struct MainAgent: Decodable, Sendable {
        var outcome: String?
        var stateStartedAt: Double?

        private enum CodingKeys: String, CodingKey {
            case outcome, stateStartedAt
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.outcome = container.lenient(String.self, .outcome)
            self.stateStartedAt = container.lenient(Double.self, .stateStartedAt)
        }
    }

    /// `title` is deliberately not declared: it can hold conversation text.
    struct Activity: Decodable, Sendable {
        var status: String?
        var unread: Bool?
        var foldedChild: Bool?
        var workingMode: String?
        /// Whether `childOf` names a coordinator; its value (a pane key) is not kept.
        var hasParent: Bool

        private enum CodingKeys: String, CodingKey {
            case status, unread, foldedChild, workingMode, childOf
        }

        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.status = container.lenient(String.self, .status)
            self.unread = container.lenient(Bool.self, .unread)
            self.foldedChild = container.lenient(Bool.self, .foldedChild)
            self.workingMode = container.lenient(String.self, .workingMode)
            self.hasParent = container.isPresent(.childOf)
        }
    }

    /// Decodes an element, or nil when it does not decode, so one bad row is dropped on its own.
    struct Lossy<Value: Decodable & Sendable>: Decodable, Sendable {
        var value: Value?

        init(from decoder: any Decoder) throws {
            self.value = try? Value(from: decoder)
        }
    }
}

extension KeyedDecodingContainer {
    /// The value, or nil when it is absent, null, or of another type.
    fileprivate func lenient<Value: Decodable>(_ type: Value.Type, _ key: Key) -> Value? {
        (try? self.decodeIfPresent(type, forKey: key)) ?? nil
    }

    /// Whether the key holds something other than null.
    fileprivate func isPresent(_ key: Key) -> Bool {
        self.contains(key) && ((try? self.decodeNil(forKey: key)) == false)
    }
}
