import Foundation
import Testing
@testable import CodexBarCore

/// Token Bar: an agent session's environment never reaches the Claude CLI probe, and which variables count as one.
struct ClaudeCLISessionAgentEnvironmentTests {
    private static let agentSession: [String: String] = [
        "ORCA_PROVIDER_TREE": "tree",
        "ORCA_AGENT_SESSION_ID": "session",
        "ORCA_AGENT_SESSION_SPAWN_TOKEN": "token",
        "ORCA_CLI_COMMAND": "orca",
        "CLAUDECODE": "1",
        "CLAUDE_CODE_ENTRYPOINT": "sdk-ts",
        "CLAUDE_CODE_SESSION_ID": "session",
        "CLAUDE_CODE_MESSAGING_TOKEN": "token",
        "CLAUDE_PID": "123",
        "CLAUDE_AGENT_SDK_VERSION": "1.0",
        "AI_AGENT": "claude",
    ]

    @Test
    func `the probe environment drops every agent session variable`() {
        var base = Self.agentSession
        base["HOME"] = "/Users/example"
        base["PATH"] = "/usr/bin:/bin"
        let environment = ClaudeCLISession.launchEnvironment(baseEnv: base)
        for key in Self.agentSession.keys {
            #expect(environment[key] == nil, "\(key) reached the probe")
        }
        #expect(environment["HOME"] == "/Users/example")
        #expect(environment["DISABLE_AUTOUPDATER"] == "1")
    }

    @Test
    func `the probe keeps the user's own Claude configuration`() {
        let environment = ClaudeCLISession.launchEnvironment(baseEnv: [
            "HOME": "/Users/example",
            "CLAUDE_CONFIG_DIR": "/Users/example/.claude-work",
            "ORCA_PROVIDER_TREE": "tree",
            "CLAUDECODE": "1",
        ])
        #expect(environment["CLAUDE_CONFIG_DIR"] == "/Users/example/.claude-work")
        #expect(environment["ORCA_PROVIDER_TREE"] == nil)
        #expect(environment["CLAUDECODE"] == nil)
    }

    @Test
    func `upstream's own removals still apply`() {
        let environment = ClaudeCLISession.launchEnvironment(baseEnv: [
            "HOME": "/Users/example",
            "ANTHROPIC_API_KEY": "key",
            ClaudeOAuthCredentialsStore.environmentTokenKey: "token",
        ])
        #expect(environment["ANTHROPIC_API_KEY"] == nil)
        #expect(environment[ClaudeOAuthCredentialsStore.environmentTokenKey] == nil)
    }

    @Test
    func `agent session markers are recognised by name only`() {
        for key in Self.agentSession.keys {
            #expect(AgentSessionEnvironment.isAgentSessionKey(key), "\(key)")
        }
        for key in [
            "CLAUDE_CONFIG_DIR", "CLAUDE", "CLAUDECODE_X", "ORCA", "MY_ORCA_VAR", "AI_AGENTS", "HOME", "PATH",
            "TOKENBAR_FEATURES", "ANTHROPIC_API_KEY", "",
        ] {
            #expect(!AgentSessionEnvironment.isAgentSessionKey(key), "\(key)")
        }
    }

    @Test
    func `marker keys are sorted names without values`() {
        let markers = AgentSessionEnvironment.markerKeys(in: [
            "PATH": "/usr/bin",
            "ORCA_PROVIDER_TREE": "secret-tree",
            "CLAUDECODE": "1",
        ])
        #expect(markers == ["CLAUDECODE", "ORCA_PROVIDER_TREE"])
        #expect(AgentSessionEnvironment.markerKeys(in: ["HOME": "/Users/example"]).isEmpty)
    }
}
