import Foundation
import Testing
@testable import TokenBarDock

/// No process is launched and no app is activated: the runner and the app are fakes.
@MainActor
struct OrcaActionsTests {
    static let app = URL(fileURLWithPath: "/Applications/Orca.app")
    static let cli = URL(fileURLWithPath: "/Applications/Orca.app/Contents/Resources/bin/orca")
    static let selector = "identity:wt2:local:0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0"

    final class FakeRunner: OrcaCommandRunning, @unchecked Sendable {
        private let lock = NSLock()
        private var _runs: [(OrcaCommand, [String: String])] = []
        var runs: [(OrcaCommand, [String: String])] {
            self.lock.withLock { self._runs }
        }

        func run(_ command: OrcaCommand, environment: [String: String], timeout: TimeInterval) async -> Int32? {
            self.lock.withLock { self._runs.append((command, environment)) }
            return 0
        }
    }

    final class FakeApp: OrcaAppControlling {
        var url: URL?
        var broughtForward = 0

        init(url: URL?) {
            self.url = url
        }

        func applicationURL() -> URL? {
            self.url
        }

        func bringForward() {
            self.broughtForward += 1
        }
    }

    static func agent(
        surface: OrcaAgentSurface = .chat,
        selector: String? = Self.selector,
        folder: Bool = false)
        -> OrcaAgent
    {
        OrcaAgent(
            id: "session-1",
            kind: .claude,
            state: .needsAnswer,
            since: nil,
            unread: true,
            surface: surface,
            isOrchestrationWorker: false,
            workspace: OrcaWorkspaceRef(
                displayName: "harbor-fix",
                projectName: "Lighthouse",
                activationSelector: selector,
                isFolderWorkspace: folder))
    }

    // MARK: - Argument lists

    @Test
    func `a chat opens its workspace with a fixed argument list`() {
        let command = OrcaActions.command(for: Self.agent(), cli: Self.cli)
        #expect(command == OrcaCommand(
            executable: Self.cli,
            arguments: ["worktree", "activate", "--environment", "local", "--worktree", Self.selector, "--json"]))
    }

    @Test
    func `a terminal agent switches to its exact terminal`() {
        let command = OrcaActions.command(for: Self.agent(surface: .terminal(handle: "term_A1b2-c3_d4")), cli: Self.cli)
        #expect(command?.arguments == ["terminal", "switch", "--terminal", "term_A1b2-c3_d4", "--json"])
    }

    @Test
    func `a terminal handle that fails validation falls back to the workspace`() {
        let agent = Self.agent(surface: .terminal(handle: "term_x; rm -rf ~"))
        let command = OrcaActions.command(for: agent, cli: Self.cli)
        #expect(command?.arguments.first == "worktree")
    }

    @Test
    func `folder workspaces and missing or bad selectors run nothing`() {
        #expect(OrcaActions.command(for: Self.agent(folder: true), cli: Self.cli) == nil)
        #expect(OrcaActions.command(for: Self.agent(selector: nil), cli: Self.cli) == nil)
        #expect(OrcaActions.command(for: Self.agent(selector: "worktree:/tmp/x"), cli: Self.cli) == nil)
    }

    @Test
    func `worktree selectors must be an exact lowercase uuid identity`() {
        #expect(OrcaActions.isValidWorktreeSelector(Self.selector))
        #expect(!OrcaActions.isValidWorktreeSelector(Self.selector.uppercased()))
        #expect(!OrcaActions.isValidWorktreeSelector("identity:wt2:local:0f1e2d3c4b5a49688776a5b4c3d2e1f0"))
        #expect(!OrcaActions.isValidWorktreeSelector(Self.selector + " --json"))
        #expect(!OrcaActions.isValidWorktreeSelector("identity:wt2:remote:0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1f0"))
        #expect(!OrcaActions.isValidWorktreeSelector("identity:wt2:local:0f1e2d3c-4b5a-4968-8776-a5b4c3d2e1fg"))
        #expect(!OrcaActions.isValidWorktreeSelector("--worktree"))
    }

    @Test
    func `a main worktree path selector is accepted and passed as one argument`() {
        let selector = "id:repo-7f3a::/Users/test/Projects/Light House"
        #expect(OrcaActions.isValidWorktreeSelector(selector))
        let command = OrcaActions.command(for: Self.agent(selector: selector), cli: Self.cli)
        #expect(command?.arguments
            == ["worktree", "activate", "--environment", "local", "--worktree", selector, "--json"])
    }

    @Test
    func `path selectors need a safe repo id and a clean absolute path`() {
        #expect(!OrcaActions.isValidWorktreeSelector("id:::/Users/test/x"))
        #expect(!OrcaActions.isValidWorktreeSelector("id:repo::relative/path"))
        #expect(!OrcaActions.isValidWorktreeSelector("id:repo::/Users/test/../etc"))
        #expect(!OrcaActions.isValidWorktreeSelector("id:repo::/Users/test/x\n--json"))
        #expect(!OrcaActions.isValidWorktreeSelector("id:re po::/Users/test/x"))
        #expect(!OrcaActions.isValidWorktreeSelector("id:repo:/Users/test/x"))
        #expect(!OrcaActions.isValidWorktreeSelector("id:repo::/" + String(repeating: "a", count: 4096)))
        #expect(OrcaActions.isValidWorktreeSelector("id:0f1e2d3c.repo_1::/"))
    }

    @Test
    func `terminal handles allow only term_ and a short safe tail`() {
        #expect(OrcaActions.isValidTerminalHandle("term_abc123"))
        #expect(!OrcaActions.isValidTerminalHandle("term_"))
        #expect(!OrcaActions.isValidTerminalHandle("orca_session_id:0f1e2d3c"))
        #expect(!OrcaActions.isValidTerminalHandle("term_a b"))
        #expect(!OrcaActions.isValidTerminalHandle("term_é"))
        #expect(!OrcaActions.isValidTerminalHandle("term_" + String(repeating: "a", count: 129)))
        #expect(!OrcaActions.isValidTerminalHandle("--term_abc"))
    }

    @Test
    func `the environment keeps only the feed's allowlist`() {
        let cleaned = OrcaActions.sanitized([
            "PATH": "/opt/evil/bin:/usr/bin",
            "ORCA_AGENT_SESSION_ID": "x",
            "ORCA_USER_DATA_PATH": "/tmp/elsewhere",
            "orca_cli_command": "y",
            "NODE_OPTIONS": "--require /tmp/x.js",
            "DYLD_INSERT_LIBRARIES": "/tmp/x.dylib",
            "HOME": "/Users/test",
            "LANG": "en_US.UTF-8",
        ])
        #expect(cleaned == ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "HOME": "/Users/test", "LANG": "en_US.UTF-8"])
    }

    @Test
    func `the action launcher uses the feed's launcher check`() throws {
        // A path that does not exist fails the same check the feed's fallback uses.
        let missing = URL(fileURLWithPath: "/nonexistent/Example.app")
        #expect(OrcaLiveTransport.cliURL(inApp: missing) == nil)
        let actions = OrcaActions(runner: FakeRunner(), app: FakeApp(url: missing), environment: { [:] })
        #expect(actions.cliURL() == nil)
    }

    @Test
    func `every selector the parser emits passes the action check`() {
        let uuid = "0f1e2d3c-4b5a-4968-8776-655443322110"
        let candidates: [(String?, String?)] = [
            ("wt2:local:\(uuid)", nil),
            ("wt2:local:\(uuid.uppercased())", "\(uuid)::/Users/example/repo"),
            (nil, "\(uuid)::/Users/example/repo"),
            (nil, "\(uuid.uppercased())::/Users/example/repo"),
        ]
        for (identity, worktree) in candidates {
            guard let selector = OrcaPsParser.activationSelector(identityKey: identity, worktreeID: worktree) else {
                continue
            }
            #expect(OrcaActions.isValidWorktreeSelector(selector), "\(selector)")
        }
    }

    // MARK: - Running

    static func bundledCLI(_ app: URL) -> URL? {
        app.appendingPathComponent(OrcaActions.cliPathInBundle)
    }

    @Test
    func `opening runs the command off the main thread, then brings orca forward`() async {
        let runner = FakeRunner()
        let app = FakeApp(url: Self.app)
        let actions = OrcaActions(
            runner: runner,
            app: app,
            environment: { ["ORCA_PAIRING_CODE": "secret", "LANG": "en_US.UTF-8"] },
            resolveCLI: { $0 == Self.app ? Self.cli : nil })

        await actions.open(Self.agent()).value

        #expect(runner.runs.count == 1)
        #expect(runner.runs.first?.0.executable == Self.cli)
        #expect(runner.runs.first?.1 == ["PATH": "/usr/bin:/bin:/usr/sbin:/sbin", "LANG": "en_US.UTF-8"])
        #expect(app.broughtForward == 1)
    }

    @Test
    func `without a selector or the cli orca is only brought forward`() async {
        let runner = FakeRunner()
        let app = FakeApp(url: Self.app)
        let folder = OrcaActions(runner: runner, app: app, environment: { [:] }, resolveCLI: Self.bundledCLI)
        await folder.open(Self.agent(folder: true)).value

        let noCLI = OrcaActions(runner: runner, app: app, environment: { [:] }, resolveCLI: { _ in nil })
        await noCLI.open(Self.agent()).value

        #expect(runner.runs.isEmpty)
        #expect(app.broughtForward == 2)
    }

    @Test
    func `the cli is resolved inside the installed app`() {
        let app = FakeApp(url: Self.app)
        let actions = OrcaActions(runner: FakeRunner(), app: app, environment: { [:] }, resolveCLI: Self.bundledCLI)
        #expect(actions.cliURL() == Self.cli)
        #expect(actions.isOrcaInstalled)

        app.url = nil
        #expect(actions.cliURL() == nil)
        #expect(!actions.isOrcaInstalled)
    }
}
