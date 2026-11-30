import Foundation
import Testing
@testable import TokenBarDock

/// Synthetic `worktree.ps` fixtures, built from the real response's structure with fictitious values.
enum OrcaFixtures {
    static let marker = "SENSITIVE-MARKER-7f3a"
    static let workspaceUUID = "0b8e7c1a-2d3f-4a5b-9c6d-7e8f90a1b2c3"
    static let otherUUID = "1c9f8d2b-3e4a-4b6c-8d7e-8f9a01b2c3d4"
    static let repoUUID = "2d0a9e3c-4f5b-4c7d-9e8f-a0b1c2d3e4f5"

    /// One agent row with every field Orca sends, sensitive ones holding the marker.
    static func agent(
        session: String,
        state: String = "working",
        status: String? = "working",
        outcome: String? = nil,
        workingMode: String? = nil,
        address: String? = nil,
        agentType: String = "claude",
        startedAt: Double = 1_764_400_000_000,
        unread: Bool = false,
        foldedChild: Bool? = nil,
        childOf: String? = nil,
        parentPaneKey: String? = nil) -> [String: Any]
    {
        var activity: [String: Any] = [
            "listed": true,
            "unread": unread,
            "clearable": false,
            "sortAt": startedAt,
            "title": "\(marker) activity title",
        ]
        if let status { activity["status"] = status }
        if let foldedChild { activity["foldedChild"] = foldedChild }
        if let childOf { activity["childOf"] = childOf }
        var mainAgent: [String: Any] = ["state": state == "working" ? "working" : state, "stateStartedAt": startedAt]
        if let outcome { mainAgent["outcome"] = outcome }
        var row: [String: Any] = [
            "paneKey": "structured-agent-session-\(otherUUID):\(session)",
            "address": address ?? "orca_session_id:\(session)",
            "orcaSessionId": session,
            "parentPaneKey": parentPaneKey ?? NSNull(),
            "state": state,
            "agentType": agentType,
            "prompt": "\(marker) prompt text",
            "taskTitle": "\(marker) task",
            "displayName": "\(marker) agent display name",
            "conversationName": "\(marker) conversation",
            "lastAssistantMessage": "\(marker) reply",
            "toolName": "Bash",
            "toolInput": ["command": "\(marker) tool input"],
            "interrupted": false,
            "mainAgent": mainAgent,
            "stateStartedAt": startedAt,
            "updatedAt": startedAt,
            "children": [[
                "id": "child-1", "kind": "subagent", "state": "working", "description": "\(marker) child",
                "agentType": "claude", "name": "\(marker) child name",
            ]],
            "subagentObservation": "observed",
            "activity": activity,
            "structuredHostOwned": true,
        ]
        if let workingMode { row["workingMode"] = workingMode }
        return row
    }

    static func worktree(
        name: String = "Fictional Garden",
        repo: String = "sample-repo",
        kind: String = "git",
        identity: String? = "wt2:local:\(workspaceUUID)",
        agents: [[String: Any]]) -> [String: Any]
    {
        [
            "workspaceKind": kind,
            "worktreeId": "\(repoUUID)::/Users/example/\(repo)",
            "repoId": repoUUID,
            "hostId": "local",
            "identity": identity.map { ["key": $0, "executionHostId": "local", "instanceId": "i-1"] as Any }
                ?? NSNull(),
            "repo": repo,
            "path": "/Users/example/\(repo)",
            "branch": "feature/example",
            "isMainWorktree": false,
            "displayName": name,
            "comment": "\(marker) comment",
            "preview": "\(marker) preview",
            "linkedPR": ["title": "\(marker) PR title"],
            "status": "working",
            "unread": false,
            "agents": agents,
            "sortOrder": 1,
        ]
    }

    static func result(_ worktrees: [[String: Any]]) -> [String: Any] {
        [
            "worktrees": worktrees,
            "hostScope": ["hostIds": ["local"], "omittedHostIds": []],
            "totalCount": worktrees.count,
            "truncated": false,
            "installationId": "install-1",
        ]
    }

    static func envelope(id: String = "req-1", runtimeID: String = "rt-1", result: [String: Any]) -> [String: Any] {
        ["id": id, "ok": true, "result": result, "_meta": ["runtimeId": runtimeID]]
    }

    static func data(_ object: Any) -> Data {
        try! JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    static let sessionA = "aaaaaaaa-0000-4000-8000-000000000001"
    static let sessionB = "bbbbbbbb-0000-4000-8000-000000000002"
    static let sessionC = "cccccccc-0000-4000-8000-000000000003"
    static let sessionD = "dddddddd-0000-4000-8000-000000000004"

    /// Two workspaces: a git worktree with a working Claude, a monitoring Codex and a worker; a folder workspace
    /// with a finished agent.
    static var fullResult: [String: Any] {
        self.result([
            self.worktree(agents: [
                self.agent(session: self.sessionA),
                self.agent(
                    session: self.sessionB, status: "monitoring", workingMode: "monitoring", agentType: "codex"),
                self.agent(
                    session: self.sessionC, state: "done", status: "done", outcome: "success", foldedChild: true,
                    childOf: "structured-agent-session-\(self.otherUUID):\(self.sessionA)"),
            ]),
            self.worktree(name: "Notes Folder", repo: "notes", kind: "folder-workspace", identity: nil, agents: [
                self.agent(session: self.sessionD, state: "done", status: "done", outcome: "success"),
            ]),
        ])
    }
}

struct OrcaPsParserTests {
    private static func agents(_ object: Any) throws -> [OrcaAgent] {
        guard case let .agents(agents, _)? = OrcaPsParser.parse(OrcaFixtures.data(object)) else {
            Issue.record("expected agents")
            return []
        }
        return agents
    }

    @Test
    func `a full response maps every agent with its workspace, kind, state and surface`() throws {
        let agents = try Self.agents(OrcaFixtures.envelope(result: OrcaFixtures.fullResult))
        #expect(agents.map(\.id) == [
            OrcaFixtures.sessionA, OrcaFixtures.sessionB, OrcaFixtures.sessionC, OrcaFixtures.sessionD,
        ])
        #expect(agents.map(\.state) == [.working, .monitoring, .finished, .finished])
        #expect(agents.map(\.kind) == [.claude, .codex, .claude, .claude])
        #expect(agents.allSatisfy { $0.surface == .chat })
        #expect(agents.map(\.isOrchestrationWorker) == [false, false, true, false])
        #expect(agents[0].since == Date(timeIntervalSince1970: 1_764_400_000))

        let workspace = agents[0].workspace
        #expect(workspace.displayName == "Fictional Garden")
        #expect(workspace.projectName == "sample-repo")
        #expect(workspace.activationSelector == "identity:wt2:local:\(OrcaFixtures.workspaceUUID)")
        #expect(!workspace.isFolderWorkspace)

        let folder = agents[3].workspace
        #expect(folder.isFolderWorkspace)
        #expect(folder.activationSelector == nil)
    }

    @Test
    func `the CLI's output and a bare result parse the same way`() throws {
        let enveloped = try Self.agents(OrcaFixtures.envelope(result: OrcaFixtures.fullResult))
        let bare = try Self.agents(OrcaFixtures.fullResult)
        #expect(enveloped == bare)
        #expect(bare.count == 4)
    }

    @Test
    func `sensitive text never reaches the model`() throws {
        let agents = try Self.agents(OrcaFixtures.envelope(result: OrcaFixtures.fullResult))
        let snapshot = OrcaAgentsSnapshot(status: .ready, agents: agents, takenAt: Date())
        for text in [String(describing: agents), String(reflecting: agents), String(describing: snapshot)] {
            #expect(!text.contains(OrcaFixtures.marker))
        }
        // Neither does a workspace's raw path or comment: only its display and project names are kept.
        #expect(!String(describing: agents).contains("/Users/example"))
    }

    @Test
    func `the decoded wire types carry no sensitive text either`() throws {
        let decoded = try JSONDecoder().decode(
            OrcaPsParser.WorktreePS.self, from: OrcaFixtures.data(OrcaFixtures.fullResult))
        #expect(!String(reflecting: decoded).contains(OrcaFixtures.marker))
    }

    @Test
    func `an unknown state is kept as unknown and never counted`() throws {
        let result = OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA, state: "hibernating", status: "hibernating"),
            OrcaFixtures.agent(session: OrcaFixtures.sessionB),
        ])])
        let agents = try Self.agents(result)
        #expect(agents.map(\.state) == [.unknown, .working])
        let snapshot = OrcaAgentsSnapshot(status: .ready, agents: agents, takenAt: Date())
        #expect(snapshot.activeCount == 1)
        #expect(snapshot.attention.isEmpty)
    }

    @Test
    func `a row missing its state or identity is dropped on its own`() throws {
        var noState = OrcaFixtures.agent(session: OrcaFixtures.sessionA)
        noState.removeValue(forKey: "state")
        var noIdentity = OrcaFixtures.agent(session: OrcaFixtures.sessionB, address: "orca_session_id:x")
        noIdentity.removeValue(forKey: "orcaSessionId")
        noIdentity["paneKey"] = "not a pane key"
        var retyped = OrcaFixtures.agent(session: OrcaFixtures.sessionC)
        // Optional fields of the wrong type read as absent rather than costing the row.
        retyped["stateStartedAt"] = "yesterday"
        retyped["activity"] = "not an object"
        let result = OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            noState, noIdentity, retyped, OrcaFixtures.agent(session: OrcaFixtures.sessionD),
        ])])
        let agents = try Self.agents(result)
        #expect(agents.map(\.id) == [OrcaFixtures.sessionC, OrcaFixtures.sessionD])
        #expect(agents[0].since == Date(timeIntervalSince1970: 1_764_400_000))
        #expect(agents[0].unread == false)
    }

    /// A terminal agent whose pane is parked: Orca sends no session ID and no live terminal handle, only its pane key.
    private static func parkedRow(
        pane: String = "\(OrcaFixtures.otherUUID):\(OrcaFixtures.sessionB)",
        state: String = "working",
        status: String? = "working") -> [String: Any]
    {
        var row = OrcaFixtures.agent(session: OrcaFixtures.sessionB, state: state, status: status)
        row.removeValue(forKey: "orcaSessionId")
        row["address"] = NSNull()
        row["paneKey"] = pane
        return row
    }

    @Test
    func `a finished row without a session or terminal handle leaves the reading complete`() {
        var anonymous = Self.parkedRow(state: "done", status: "done")
        anonymous["paneKey"] = NSNull()
        #expect(Self.completeness(OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA), anonymous,
        ])])) == true)
        // The same finished row with its pane key is simply read.
        #expect(Self.completeness(OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA), Self.parkedRow(state: "done", status: "done"),
        ])])) == true)
    }

    @Test
    func `an active row without a session or terminal handle is still counted`() throws {
        let result = OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA), Self.parkedRow(),
        ])])
        let agents = try Self.agents(result)
        #expect(OrcaAgentsSnapshot(status: .ready, agents: agents, takenAt: Date()).activeCount == 2)
        #expect(agents[1].id == "pane:\(OrcaFixtures.otherUUID):\(OrcaFixtures.sessionB)")
        #expect(agents[1].surface == .chat)
        #expect(Self.completeness(result) == true)
    }

    @Test
    func `an active row with no usable identity at all makes the reading incomplete`() {
        for state in ["working", "blocked", "waiting", "hibernating"] {
            var anonymous = Self.parkedRow(state: state)
            anonymous["paneKey"] = "pane key with spaces"
            #expect(Self.completeness(OrcaFixtures.result([OrcaFixtures.worktree(agents: [
                OrcaFixtures.agent(session: OrcaFixtures.sessionA), anonymous,
            ])])) == false, "\(state)")
        }
    }

    @Test
    func `an agent listed with and without its session ID is counted once`() throws {
        let pane = "\(OrcaFixtures.otherUUID):\(OrcaFixtures.sessionB)"
        var withID = OrcaFixtures.agent(session: OrcaFixtures.sessionB, state: "blocked", status: "permission")
        withID["paneKey"] = pane
        // Either order, and across workspaces: the pane key ties the rows together.
        for rows in [[Self.parkedRow(pane: pane), withID], [withID, Self.parkedRow(pane: pane)]] {
            let agents = try Self.agents(OrcaFixtures.result([
                OrcaFixtures.worktree(agents: [OrcaFixtures.agent(session: OrcaFixtures.sessionA), rows[0]]),
                OrcaFixtures.worktree(name: "Second", agents: [rows[1]]),
            ]))
            #expect(agents.map(\.id) == [OrcaFixtures.sessionA, OrcaFixtures.sessionB])
            #expect(agents[1].state == .needsApproval)
            #expect(OrcaAgentsSnapshot(status: .ready, agents: agents, takenAt: Date()).activeCount == 2)
        }
    }

    @Test
    func `a terminal handle and a pane key seen apart are joined by a row that has both`() throws {
        var byHandle = OrcaFixtures.agent(session: OrcaFixtures.sessionB, address: "term_Q1")
        byHandle.removeValue(forKey: "orcaSessionId")
        byHandle["paneKey"] = NSNull()
        let byPane = Self.parkedRow(pane: "tab-1:leaf-1")
        var both = OrcaFixtures.agent(session: OrcaFixtures.sessionC, address: "term_Q1")
        both["paneKey"] = "tab-1:leaf-1"
        let agents = try Self.agents(OrcaFixtures.result([OrcaFixtures.worktree(agents: [byHandle, byPane, both])]))
        #expect(agents.map(\.id) == [OrcaFixtures.sessionC])
        #expect(agents[0].surface == .terminal(handle: "term_Q1"))
    }

    @Test
    func `pane keys are validated before they become an identity`() {
        #expect(OrcaPsParser.isPaneKey("structured-agent-session-\(OrcaFixtures.otherUUID):\(OrcaFixtures.sessionA)"))
        #expect(OrcaPsParser.isPaneKey("tab_1:leaf.2"))
        for bad in ["", "a b", "x\n", "tab/1", String(repeating: "a", count: 257), "\(OrcaFixtures.marker) é"] {
            #expect(!OrcaPsParser.isPaneKey(bad), "\(bad)")
        }
    }

    @Test
    func `a changed structure is reported as a format change`() {
        #expect(OrcaPsParser.parse(OrcaFixtures.data(["workspaces": []])) == .formatChanged)
        #expect(OrcaPsParser.parse(OrcaFixtures.data(["worktrees": "none"])) == .formatChanged)
        #expect(OrcaPsParser.parse(OrcaFixtures.data(["id": "1", "ok": true, "result": ["rows": []]]))
            == .formatChanged)
        #expect(OrcaPsParser.parse(Data("not json".utf8)) == .formatChanged)
        // Every row unreadable (state renamed, say) is a format change, not an empty Mac.
        var renamed = OrcaFixtures.agent(session: OrcaFixtures.sessionA)
        renamed["status"] = renamed.removeValue(forKey: "state")
        #expect(OrcaPsParser.parse(OrcaFixtures.data(OrcaFixtures.result([OrcaFixtures.worktree(agents: [renamed])])))
            == .formatChanged)
        // No worktrees at all is simply nothing running.
        #expect(OrcaPsParser.parse(OrcaFixtures.data(OrcaFixtures.result([]))) == .agents([], gap: nil))
    }

    // MARK: Coverage

    private static func completeness(_ result: [String: Any]) -> Bool? {
        // Both sources: the runtime's envelope (which the CLI prints too) and a bare result.
        let enveloped = OrcaPsParser.parse(OrcaFixtures.data(OrcaFixtures.envelope(result: result)))
        let bare = OrcaPsParser.parse(OrcaFixtures.data(result))
        #expect(enveloped == bare)
        guard case let .agents(_, gap)? = bare else { return nil }
        return gap == nil
    }

    @Test
    func `a full listing is complete`() {
        #expect(Self.completeness(OrcaFixtures.fullResult) == true)
        // Workspaces with no agents list an empty array, which is complete.
        #expect(Self.completeness(OrcaFixtures.result([OrcaFixtures.worktree(agents: [])])) == true)
    }

    @Test
    func `a renamed or retyped agents field everywhere is a format change, not zero agents`() {
        for replace in [{ (row: inout [String: Any]) in row["sessions"] = row.removeValue(forKey: "agents") },
                        { (row: inout [String: Any]) in row["agents"] = ["count": 2] }]
        {
            var first = OrcaFixtures.worktree(agents: [OrcaFixtures.agent(session: OrcaFixtures.sessionA)])
            var second = OrcaFixtures.worktree(name: "Second", agents: [])
            replace(&first)
            replace(&second)
            #expect(OrcaPsParser.parse(OrcaFixtures.data(OrcaFixtures.result([first, second]))) == .formatChanged)
        }
    }

    @Test
    func `workspaces or rows left out make the reading incomplete`() {
        var retyped = OrcaFixtures.worktree(name: "Odd", agents: [])
        retyped["agents"] = "unknown"
        let withOddWorkspace = OrcaFixtures.result([
            OrcaFixtures.worktree(agents: [OrcaFixtures.agent(session: OrcaFixtures.sessionA)]), retyped,
        ])
        #expect(Self.completeness(withOddWorkspace) == false)

        var noState = OrcaFixtures.agent(session: OrcaFixtures.sessionB)
        noState.removeValue(forKey: "state")
        #expect(Self.completeness(OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA), noState,
        ])])) == false)

        let unreadableWorkspace = OrcaFixtures.result([
            OrcaFixtures.worktree(agents: [OrcaFixtures.agent(session: OrcaFixtures.sessionA)]),
        ])
        var withString = unreadableWorkspace
        withString["worktrees"] = (unreadableWorkspace["worktrees"] as! [Any]) + ["not a workspace"]
        #expect(Self.completeness(withString) == false)
    }

    @Test
    func `a partial reading says whether workspaces or agents were left out`() {
        func gap(_ result: [String: Any]) -> OrcaListGap?? {
            guard case let .agents(_, gap)? = OrcaPsParser.parse(OrcaFixtures.data(result)) else { return .none }
            return .some(gap)
        }
        var noState = OrcaFixtures.agent(session: OrcaFixtures.sessionB)
        noState.removeValue(forKey: "state")
        let rowsOnly = OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA), noState,
        ])])
        #expect(gap(rowsOnly) == .some(.agents))
        // Missing workspaces can hide any number of agents, so they are named first.
        var both = rowsOnly
        both["truncated"] = true
        #expect(gap(both) == .some(.workspaces))
        #expect(gap(OrcaFixtures.fullResult) == .some(nil))
    }

    @Test
    func `a truncated listing is incomplete`() {
        var truncated = OrcaFixtures.fullResult
        truncated["truncated"] = true
        #expect(Self.completeness(truncated) == false)

        var short = OrcaFixtures.fullResult
        short["totalCount"] = 40
        #expect(Self.completeness(short) == false)

        // A `truncated` flag Token Bar cannot read is not taken as "nothing left out".
        var odd = OrcaFixtures.fullResult
        odd["truncated"] = "no"
        #expect(Self.completeness(odd) == false)

        var absent = OrcaFixtures.fullResult
        absent.removeValue(forKey: "truncated")
        absent.removeValue(forKey: "totalCount")
        #expect(Self.completeness(absent) == true)
    }

    // MARK: Identity casing

    @Test
    func `an uppercase identity is never offered, so the action side and the parser agree`() throws {
        let upper = "wt2:local:" + OrcaFixtures.workspaceUUID.uppercased()
        #expect(OrcaPsParser.activationSelector(identityKey: upper) == nil)
        // It falls through to the worktree ID, passed verbatim.
        let agents = try Self.agents(OrcaFixtures.result([OrcaFixtures.worktree(identity: upper, agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA),
        ])]))
        let selector = try #require(agents.first?.workspace.activationSelector)
        #expect(selector == "id:\(OrcaFixtures.repoUUID)::/Users/example/sample-repo")
        // Every identity selector the parser produces is lowercase hex, as `OrcaActions` requires.
        let lower = try #require(
            OrcaPsParser.activationSelector(identityKey: "wt2:local:\(OrcaFixtures.workspaceUUID)"))
        let uuid = lower.dropFirst("identity:wt2:local:".count)
        #expect(uuid.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) || $0 == "-" })
    }

    @Test
    func `a failure envelope is not mistaken for a format change`() {
        let failure: [String: Any] = [
            "id": "1", "ok": false, "error": ["code": "runtime_unavailable", "message": OrcaFixtures.marker],
        ]
        #expect(OrcaPsParser.parse(OrcaFixtures.data(failure)) == nil)
    }

    @Test
    func `one session shown in two panes appears once, with its most urgent reading`() throws {
        let result = OrcaFixtures.result([
            OrcaFixtures.worktree(agents: [OrcaFixtures.agent(session: OrcaFixtures.sessionA, state: "working")]),
            OrcaFixtures.worktree(name: "Second Pane", agents: [
                OrcaFixtures.agent(
                    session: OrcaFixtures.sessionA, state: "blocked", status: "permission", unread: true),
            ]),
        ])
        let agents = try Self.agents(result)
        #expect(agents.count == 1)
        #expect(agents[0].state == .needsApproval)
        #expect(agents[0].unread)
    }

    @Test
    func `subagents inside an agent are not agents, but orchestration workers are`() throws {
        let worker = OrcaFixtures.agent(
            session: OrcaFixtures.sessionB, childOf: "structured-agent-session-x:y",
            parentPaneKey: "structured-agent-session-x:y")
        let agents = try Self.agents(OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA), worker,
        ])]))
        // Each fixture row carries a working `children[]` entry; none of them is counted.
        #expect(agents.count == 2)
        #expect(OrcaAgentsSnapshot(status: .ready, agents: agents, takenAt: Date()).activeCount == 2)
        #expect(agents.map(\.isOrchestrationWorker) == [false, true])
    }

    @Test
    func `terminal agents keep their exact terminal handle`() throws {
        var terminal = OrcaFixtures.agent(session: OrcaFixtures.sessionA, address: "term_Ab12-cd_34")
        let anonymous = {
            var row = OrcaFixtures.agent(session: OrcaFixtures.sessionB, address: "term_Zz9")
            row.removeValue(forKey: "orcaSessionId")
            return row
        }()
        let forged = OrcaFixtures.agent(session: OrcaFixtures.sessionC, address: "term_x; rm -rf /")
        terminal["agentType"] = "codex"
        let agents = try Self.agents(OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            terminal, anonymous, forged,
        ])]))
        #expect(agents.map(\.surface) == [.terminal(handle: "term_Ab12-cd_34"), .terminal(handle: "term_Zz9"), .chat])
        // A terminal agent without a session ID is known by its handle.
        #expect(agents[1].id == "term_Zz9")
    }

    @Test
    func `workspace selectors are validated`() {
        #expect(OrcaPsParser.activationSelector(identityKey: "wt2:local:\(OrcaFixtures.workspaceUUID)")
            == "identity:wt2:local:\(OrcaFixtures.workspaceUUID)")
        for bad in [
            "wt2:remote:\(OrcaFixtures.workspaceUUID)", "wt2:local:not-a-uuid",
            "wt2:local:\(OrcaFixtures.workspaceUUID)x",
            "wt2:local:0b8e7c1a-2d3f-4a5b-9c6d-7e8f90a1b2cg", "wt2:local:--", "", "identity:wt2:local:x",
        ] {
            #expect(OrcaPsParser.activationSelector(identityKey: bad) == nil, "\(bad)")
        }
        #expect(OrcaPsParser.isTerminalHandle("term_abc"))
        #expect(!OrcaPsParser.isTerminalHandle("term_"))
        #expect(!OrcaPsParser.isTerminalHandle("term_a b"))
        #expect(!OrcaPsParser.isTerminalHandle("orca_session_id:abc"))
        #expect(!OrcaPsParser.isTerminalHandle("term_" + String(repeating: "a", count: 129)))
    }

    @Test
    func `a git workspace without an identity opens by its worktree ID`() throws {
        let agents = try Self.agents(OrcaFixtures.result([OrcaFixtures.worktree(identity: nil, agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA),
        ])]))
        #expect(agents[0].workspace.activationSelector == "id:\(OrcaFixtures.repoUUID)::/Users/example/sample-repo")
        #expect(!agents[0].workspace.isFolderWorkspace)
    }

    @Test
    func `a valid identity is preferred over the worktree ID`() throws {
        let agents = try Self.agents(OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA),
        ])]))
        #expect(agents[0].workspace.activationSelector == "identity:wt2:local:\(OrcaFixtures.workspaceUUID)")
        // An identity that fails validation falls back to the worktree ID too.
        let odd = try Self.agents(OrcaFixtures.result([OrcaFixtures.worktree(identity: "wt2:remote:x", agents: [
            OrcaFixtures.agent(session: OrcaFixtures.sessionA),
        ])]))
        #expect(odd[0].workspace.activationSelector?.hasPrefix("id:") == true)
    }

    @Test
    func `a folder workspace is never given a selector, even with a worktree ID`() throws {
        let agents = try Self.agents(OrcaFixtures.result([OrcaFixtures.worktree(
            kind: "folder-workspace", identity: nil, agents: [OrcaFixtures.agent(session: OrcaFixtures.sessionA)])]))
        #expect(agents[0].workspace.activationSelector == nil)
        #expect(agents[0].workspace.isFolderWorkspace)
    }

    @Test
    func `a worktree ID without a repo ID field is checked on its own`() throws {
        var worktree = OrcaFixtures.worktree(
            identity: nil, agents: [OrcaFixtures.agent(session: OrcaFixtures.sessionA)])
        worktree.removeValue(forKey: "repoId")
        let agents = try Self.agents(OrcaFixtures.result([worktree]))
        #expect(agents[0].workspace.activationSelector == "id:\(OrcaFixtures.repoUUID)::/Users/example/sample-repo")

        // A repo ID field that disagrees with the worktree ID's makes it ambiguous.
        worktree["repoId"] = OrcaFixtures.otherUUID
        let mismatched = try Self.agents(OrcaFixtures.result([worktree]))
        #expect(mismatched[0].workspace.activationSelector == nil)
    }

    @Test
    func `worktree IDs are validated strictly`() {
        let repo = OrcaFixtures.repoUUID
        for good in ["\(repo)::/Users/example/project", "\(repo)::/Volumes/Work Disk/naïve repo", "\(repo)::/a"] {
            #expect(OrcaPsParser.isWorktreeID(good, repoID: repo), "\(good)")
            #expect(OrcaPsParser.activationSelector(identityKey: nil, worktreeID: good, repoID: repo) == "id:\(good)")
        }
        let bad = [
            "repo-1::/Users/example/project",
            "\(repo)/Users/example/project",
            "\(repo)::Users/example/project",
            "\(repo)::relative",
            "\(repo)::/",
            "\(repo)::",
            "\(repo)::/Users/example/",
            "\(repo)::/Users//example",
            "\(repo)::/Users/./example",
            "\(repo)::/Users/../etc",
            "\(repo)::/Users/example\nidentity:wt2:local:\(OrcaFixtures.workspaceUUID)",
            "\(repo)::/Users/example\rx",
            "\(repo)::/Users/exa\u{0}mple",
            "\(repo)::/Users/exa\u{7F}mple",
            "\(repo)::/Users/exa\u{202E}mple",
            "\(repo)::/Users/exa\u{2028}mple",
            "\(repo)::/" + String(repeating: "a", count: 1024),
            "::/Users/example",
        ]
        for value in bad {
            #expect(!OrcaPsParser.isWorktreeID(value, repoID: nil), "\(value.debugDescription)")
            #expect(OrcaPsParser.activationSelector(identityKey: nil, worktreeID: value, repoID: nil) == nil)
        }
        #expect(OrcaPsParser.isWorktreeID("\(repo)::/" + String(repeating: "a", count: 1023), repoID: nil))
    }

    // MARK: State mapping

    @Test(arguments: [
        ("working", "working", nil, nil, OrcaAgentState.working),
        ("working", "monitoring", nil, nil, .monitoring),
        ("working", "working", "monitoring", nil, .monitoring),
        ("blocked", "permission", nil, nil, .needsApproval),
        ("waiting", "waiting", nil, nil, .needsAnswer),
        ("done", "done", nil, "success", .finished),
        ("done", "done", nil, "failure", .failed),
        ("done", "interrupted", nil, "interruption", .failed),
        ("done", "interrupted", nil, "cancellation", .stopped),
        ("done", "done", nil, "superseded", .stopped),
        ("done", "done", nil, "unconfirmed", .stopped),
        ("done", "failed", nil, nil, .failed),
        ("done", "interrupted", nil, nil, .stopped),
        ("done", "done", nil, nil, .finished),
        ("done", "done", nil, "a-new-outcome", .finished),
        ("sleeping", "done", nil, "success", .unknown),
    ] as [(String, String?, String?, String?, OrcaAgentState)])
    func `Orca's states map to Token Bar's`(
        state: String,
        status: String?,
        mode: String?,
        outcome: String?,
        expected: OrcaAgentState)
    {
        #expect(OrcaPsParser.state(state: state, activityStatus: status, workingMode: mode, outcome: outcome)
            == expected)
    }

    @Test
    func `attention lists approvals, then questions, then unread failures and stops, longest waiting first`()
        throws
    {
        let base = 1_764_400_000_000.0
        let result = OrcaFixtures.result([OrcaFixtures.worktree(agents: [
            OrcaFixtures.agent(session: "s1", state: "done", status: "done", outcome: "failure", startedAt: base,
                               unread: true),
            OrcaFixtures.agent(session: "s2", state: "waiting", status: "waiting", startedAt: base + 5000),
            OrcaFixtures.agent(session: "s3", state: "blocked", status: "permission", startedAt: base + 9000),
            OrcaFixtures.agent(session: "s4", state: "blocked", status: "permission", startedAt: base + 1000),
            OrcaFixtures.agent(session: "s5", state: "done", status: "interrupted", outcome: "cancellation",
                               startedAt: base, unread: true),
            OrcaFixtures.agent(session: "s6", state: "done", status: "done", outcome: "failure", startedAt: base,
                               unread: false),
            OrcaFixtures.agent(session: "s7", state: "done", status: "done", outcome: "success", startedAt: base,
                               unread: true),
        ])])
        let snapshot = try OrcaAgentsSnapshot(status: .ready, agents: Self.agents(result), takenAt: Date())
        #expect(snapshot.attention.map(\.id) == ["s4", "s3", "s2", "s1", "s5"])
        #expect(snapshot.activeCount == 3)
    }
}
