import Foundation
import CodexBarCore
import Testing
@testable import CodexBar

/// Token Bar's relaunch of a copy started from an agent's shell: when it happens, the loop guard, and what the clean
/// copy receives.
struct TokenBarCleanLaunchTests {
    private static let app = URL(fileURLWithPath: "/Applications/Best Dock Energy.app")
    private static let executable = "/Applications/Best Dock Energy.app/Contents/MacOS/CodexBar"
    private static let dockEnvironment: [String: String] = [
        "HOME": "/Users/example", "USER": "example", "LOGNAME": "example", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        "SHELL": "/bin/zsh", "TMPDIR": "/var/folders/x/T/", "XPC_SERVICE_NAME": "0",
    ]

    private func decide(
        featuresEnabled: Bool = true,
        bundleURL: URL = Self.app,
        arguments: [String] = [Self.executable],
        adding extra: [String: String]) -> TokenBarCleanLaunch.Decision
    {
        TokenBarCleanLaunch.decide(
            featuresEnabled: featuresEnabled,
            bundleURL: bundleURL,
            arguments: arguments,
            environment: Self.dockEnvironment.merging(extra) { _, new in new })
    }

    // MARK: Detection

    @Test
    func `a Dock launch starts normally`() {
        #expect(self.decide(adding: [:]) == .proceed)
        #expect(self.decide(adding: ["CLAUDE_CONFIG_DIR": "/Users/example/.claude"]) == .proceed)
    }

    @Test
    func `Orca's tree marker triggers a relaunch`() {
        #expect(self.decide(adding: ["ORCA_PROVIDER_TREE": "tree"]) == .relaunch(markers: ["ORCA_PROVIDER_TREE"]))
    }

    @Test(arguments: [
        "ORCA_AGENT_SESSION_ID", "ORCA_TERMINAL_HANDLE", "CLAUDECODE", "CLAUDE_CODE_ENTRYPOINT",
        "CLAUDE_CODE_SESSION_ID", "CLAUDE_PID", "CLAUDE_AGENT_SDK_VERSION", "AI_AGENT",
    ])
    func `any agent session marker triggers a relaunch`(key: String) {
        #expect(self.decide(adding: [key: "x"]) == .relaunch(markers: [key]))
    }

    @Test
    func `a full agent shell lists every marker by name`() {
        let decision = self.decide(adding: [
            "ORCA_PROVIDER_TREE": "tree", "ORCA_AGENT_SESSION_ID": "id", "CLAUDECODE": "1",
            "CLAUDE_CODE_SESSION_ID": "s", "PWD": "/tmp", "SHLVL": "2",
        ])
        #expect(decision == .relaunch(markers: [
            "CLAUDECODE", "CLAUDE_CODE_SESSION_ID", "ORCA_AGENT_SESSION_ID", "ORCA_PROVIDER_TREE",
        ]))
    }

    @Test
    func `a build without Token Bar's features never relaunches`() {
        #expect(self.decide(featuresEnabled: false, adding: ["ORCA_PROVIDER_TREE": "tree"]) == .proceed)
    }

    @Test
    func `a build outside an app bundle gives up`() {
        let decision = self.decide(
            bundleURL: URL(fileURLWithPath: "/Users/example/src/.build/debug"),
            adding: ["ORCA_PROVIDER_TREE": "tree"])
        #expect(decision == .giveUp(markers: ["ORCA_PROVIDER_TREE"], reason: .notAnAppBundle))
    }

    // MARK: Loop guard

    @Test
    func `the relaunched copy never relaunches again`() {
        let decision = self.decide(
            arguments: [Self.executable, TokenBarCleanLaunch.relaunchedArgument],
            adding: ["ORCA_PROVIDER_TREE": "tree"])
        #expect(decision == .giveUp(markers: ["ORCA_PROVIDER_TREE"], reason: .alreadyRelaunched))
    }

    @Test
    func `a clean relaunched copy starts normally`() {
        let decision = self.decide(arguments: [Self.executable, TokenBarCleanLaunch.relaunchedArgument], adding: [:])
        #expect(decision == .proceed)
    }

    @Test
    func `only an argument counts as the guard, not the executable path`() {
        let decision = self.decide(
            arguments: ["/tmp/\(TokenBarCleanLaunch.relaunchedArgument)"],
            adding: ["CLAUDECODE": "1"])
        #expect(decision == .relaunch(markers: ["CLAUDECODE"]))
    }

    @Test
    func `the relaunch passes the guard exactly once after the original arguments`() {
        #expect(TokenBarCleanLaunch.relaunchArguments(from: [Self.executable]) == [
            TokenBarCleanLaunch.relaunchedArgument,
        ])
        #expect(TokenBarCleanLaunch.relaunchArguments(from: [Self.executable, "--verbose"]) == [
            "--verbose", TokenBarCleanLaunch.relaunchedArgument,
        ])
        #expect(TokenBarCleanLaunch.relaunchArguments(from: [
            Self.executable, TokenBarCleanLaunch.relaunchedArgument,
        ]) == [TokenBarCleanLaunch.relaunchedArgument])
    }

    // MARK: The clean environment

    @Test
    func `the clean copy gets what env -i passes, and nothing from the agent`() {
        let agentShell = Self.dockEnvironment.merging([
            "ORCA_PROVIDER_TREE": "tree", "CLAUDECODE": "1", "PWD": "/tmp", "PATH": "/opt/agent/bin:/usr/bin",
            "ANTHROPIC_API_KEY": "key",
        ]) { _, new in new }
        #expect(TokenBarCleanLaunch.cleanEnvironment(from: agentShell) == [
            "HOME": "/Users/example", "USER": "example", "LOGNAME": "example",
            "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
        ])
        #expect(AgentSessionEnvironment.markerKeys(in: TokenBarCleanLaunch.cleanEnvironment(from: agentShell))
            .isEmpty)
    }

    @Test
    func `the developer feature switch survives the relaunch`() {
        let clean = TokenBarCleanLaunch.cleanEnvironment(from: ["TOKENBAR_FEATURES": "1", "CLAUDECODE": "1"])
        #expect(clean == ["TOKENBAR_FEATURES": "1", "PATH": "/usr/bin:/bin:/usr/sbin:/sbin"])
    }

    @Test
    func `the log line names how many markers, never their values`() {
        #expect(TokenBarCleanLaunch.describe(["CLAUDECODE"]) == "1 agent-session variable")
        #expect(TokenBarCleanLaunch.describe(["CLAUDECODE", "ORCA_PROVIDER_TREE"])
            == "2 agent-session variables, including ORCA_PROVIDER_TREE")
    }
}
