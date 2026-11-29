import AppKit

// MARK: - Opening Orca

/// One run of Orca's own CLI: a fixed executable and argument list, never a shell command line.
public struct OrcaCommand: Equatable, Sendable {
    public var executable: URL
    public var arguments: [String]

    public init(executable: URL, arguments: [String]) {
        self.executable = executable
        self.arguments = arguments
    }
}

/// Runs an `OrcaCommand`. Injected so tests never launch a process.
public protocol OrcaCommandRunning: Sendable {
    /// Runs `command` with `environment` and returns its exit status, or nil when it could not start or ran past
    /// `timeout` (it is then terminated). Output is discarded: it can name workspaces.
    func run(_ command: OrcaCommand, environment: [String: String], timeout: TimeInterval) async -> Int32?
}

/// Finds and brings forward Orca's app. Injected so tests never touch LaunchServices or another app.
@MainActor
public protocol OrcaAppControlling: AnyObject {
    /// The installed Orca.app, or nil when Orca is not installed.
    func applicationURL() -> URL?
    /// Activates Orca when it runs, or launches it.
    func bringForward()
}

/// Opens what an Agents menu row points at, through Orca's documented CLI:
///
/// - a terminal agent: `orca terminal switch --terminal <term_…> --json`, which focuses its exact pane;
/// - a chat, or anything else with a workspace selector: `orca worktree activate --environment local --worktree
///   <selector> --json`, which shows its workspace (Orca has no external route to a chat tab yet);
/// - a folder workspace, or anything without a valid selector: nothing to run; Orca is just brought forward.
///
/// Every selector is validated before it reaches an argument list. The launcher is checked the way the feed's CLI
/// fallback checks it (inside the bundle, owned by the user or root, writable by nobody else), and the command runs
/// off the main thread from `/`, with no shell and the feed's fixed environment, so no `ORCA_*`, `NODE_OPTIONS` or
/// shell setting inherited by Token Bar can redirect it. Orca is brought forward once the command has finished, or
/// failed, or timed out.
@MainActor
public final class OrcaActions {
    public nonisolated static let bundleIdentifier = "com.stablyai.orca"
    /// The CLI inside the app bundle.
    static let cliPathInBundle = "Contents/Resources/bin/orca"
    /// The CLI starts Electron as Node, which takes up to about two seconds; a hung one must not hold a click forever.
    static let timeout: TimeInterval = 10

    private let runner: OrcaCommandRunning
    private let app: OrcaAppControlling
    private let environment: @Sendable () -> [String: String]
    private let resolveCLI: (URL) -> URL?

    /// - Parameters:
    ///   - environment: The environment Token Bar inherited; only the feed's allowlist of it is passed on.
    ///   - resolveCLI: Finds and checks the launcher inside an Orca.app; the feed's check by default.
    public init(
        runner: OrcaCommandRunning = ProcessOrcaCommandRunner(),
        app: OrcaAppControlling = WorkspaceOrcaApp(),
        environment: @escaping @Sendable () -> [String: String] = { ProcessInfo.processInfo.environment },
        resolveCLI: ((URL) -> URL?)? = nil)
    {
        self.runner = runner
        self.app = app
        self.environment = environment
        self.resolveCLI = resolveCLI ?? { OrcaLiveTransport.cliURL(inApp: $0) }
    }

    public var isOrcaInstalled: Bool {
        self.app.applicationURL() != nil
    }

    /// Whether LaunchServices knows an Orca app on this Mac. Reads no files inside it and starts nothing.
    public nonisolated static var isInstalled: Bool {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: self.bundleIdentifier) != nil
    }

    /// Opens the agent's terminal or workspace, then brings Orca forward. Returns once both are done, for tests;
    /// callers in the UI do not need to wait.
    @discardableResult
    public func open(_ agent: OrcaAgent) -> Task<Void, Never> {
        let command = self.cliURL().flatMap { Self.command(for: agent, cli: $0) }
        let runner = self.runner
        let environment = Self.sanitized(self.environment())
        return Task { @MainActor [weak self] in
            if let command {
                // The runner does its work off the main actor.
                _ = await runner.run(command, environment: environment, timeout: Self.timeout)
            }
            self?.app.bringForward()
        }
    }

    public func openOrca() {
        self.app.bringForward()
    }

    // MARK: - Building commands

    /// The fixed argument list for `agent`, or nil when it has nothing the CLI can open.
    public static func command(for agent: OrcaAgent, cli: URL) -> OrcaCommand? {
        if case let .terminal(handle) = agent.surface, self.isValidTerminalHandle(handle) {
            return OrcaCommand(executable: cli, arguments: ["terminal", "switch", "--terminal", handle, "--json"])
        }
        guard !agent.workspace.isFolderWorkspace,
              let selector = agent.workspace.activationSelector,
              self.isValidWorktreeSelector(selector)
        else { return nil }
        return OrcaCommand(
            executable: cli,
            arguments: ["worktree", "activate", "--environment", "local", "--worktree", selector, "--json"])
    }

    /// One of the two forms Orca's feed produces:
    /// - `identity:wt2:local:` followed by a lowercase UUID, exactly;
    /// - `id:<repoId>::<absolute path>`, for a git main worktree without an identity. The repo ID is 1–128 ASCII
    ///   letters, digits, `-`, `_` or `.`; the path is absolute, at most 4096 characters, with no control characters
    ///   and no `..` component.
    ///
    /// Either way the selector is passed as one argument after `--worktree`, never through a shell.
    public static func isValidWorktreeSelector(_ selector: String) -> Bool {
        self.isValidIdentitySelector(selector) || self.isValidPathSelector(selector)
    }

    static func isValidIdentitySelector(_ selector: String) -> Bool {
        let prefix = "identity:wt2:local:"
        guard selector.hasPrefix(prefix) else { return false }
        let uuid = selector.dropFirst(prefix.count)
        let groups = uuid.split(separator: "-", omittingEmptySubsequences: false)
        guard groups.map(\.count) == [8, 4, 4, 4, 12] else { return false }
        return groups.allSatisfy { group in
            group.unicodeScalars.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
        }
    }

    static func isValidPathSelector(_ selector: String) -> Bool {
        let prefix = "id:"
        guard selector.hasPrefix(prefix) else { return false }
        let rest = selector.dropFirst(prefix.count)
        guard let separator = rest.range(of: "::") else { return false }
        let repoID = rest[..<separator.lowerBound]
        let path = rest[separator.upperBound...]
        guard (1...128).contains(repoID.count),
              repoID.unicodeScalars.allSatisfy({ scalar in
                  scalar.isASCII
                      && (CharacterSet.alphanumerics.contains(scalar) || "-_.".unicodeScalars.contains(scalar))
              })
        else { return false }
        guard path.hasPrefix("/"), path.count <= 4096,
              !path.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { return false }
        return !path.split(separator: "/").contains("..")
    }

    /// `term_` followed by 1–128 ASCII letters, digits, `_` or `-`.
    public static func isValidTerminalHandle(_ handle: String) -> Bool {
        let prefix = "term_"
        guard handle.hasPrefix(prefix) else { return false }
        let rest = handle.dropFirst(prefix.count)
        guard (1...128).contains(rest.count) else { return false }
        return rest.unicodeScalars.allSatisfy { scalar in
            scalar.isASCII && (CharacterSet.alphanumerics.contains(scalar) || scalar == "_" || scalar == "-")
        }
    }

    /// The feed's fixed environment: system `PATH`, plus `HOME`, `USER`, `LOGNAME`, `TMPDIR` and `LANG` from
    /// `environment`. Nothing else, so neither an Orca session's `ORCA_*` handoff variables nor a development shell's
    /// `NODE_OPTIONS` or `PATH` can redirect the launcher; Token Bar always means the local Orca app.
    public static func sanitized(_ environment: [String: String]) -> [String: String] {
        OrcaLiveTransport.cliEnvironment(from: environment)
    }

    /// `<Orca.app>/Contents/Resources/bin/orca`, when Orca is installed and the launcher passes the feed's checks.
    func cliURL() -> URL? {
        guard let app = self.app.applicationURL() else { return nil }
        return self.resolveCLI(app)
    }
}

// MARK: - Live implementations

/// Finds Orca through LaunchServices and activates it like the Dock would.
@MainActor
public final class WorkspaceOrcaApp: OrcaAppControlling {
    public init() {}

    public func applicationURL() -> URL? {
        NSWorkspace.shared.urlForApplication(withBundleIdentifier: OrcaActions.bundleIdentifier)
    }

    public func bringForward() {
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: OrcaActions.bundleIdentifier)
            .first(where: { !$0.isTerminated })
        {
            running.activate()
            return
        }
        guard let url = self.applicationURL() else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        NSWorkspace.shared.openApplication(at: url, configuration: configuration)
    }
}

/// Runs the CLI with `Process`: no shell, output discarded, terminated if it overruns its deadline.
public struct ProcessOrcaCommandRunner: OrcaCommandRunning {
    public init() {}

    public func run(_ command: OrcaCommand, environment: [String: String], timeout: TimeInterval) async -> Int32? {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                continuation.resume(returning: Self.runBlocking(command, environment: environment, timeout: timeout))
            }
        }
    }

    private static func runBlocking(
        _ command: OrcaCommand,
        environment: [String: String],
        timeout: TimeInterval)
        -> Int32?
    {
        let process = Process()
        process.executableURL = command.executable
        process.arguments = command.arguments
        process.environment = environment
        process.currentDirectoryURL = URL(fileURLWithPath: "/", isDirectory: true)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do {
            try process.run()
        } catch {
            return nil
        }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            // Only ever the process started just above.
            process.terminate()
            _ = finished.wait(timeout: .now() + 2)
            return nil
        }
        return process.terminationStatus
    }
}
