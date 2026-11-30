import Foundation

/// Token Bar: the environment variables an Orca or Claude Code agent session hands to every process it starts.
///
/// `open` and LaunchServices pass the caller's environment to the app they launch, so an app started from an
/// agent's shell carries the session's markers. Orca ends every process that carries its `ORCA_PROVIDER_TREE`
/// marker when it evicts the idle session, about 30 minutes after its last turn. Claude Code's `CLAUDECODE` and
/// `CLAUDE_CODE_*` variables make a `claude` started below them behave as a nested session.
///
/// The app relaunches itself when it finds these (`TokenBarCleanLaunch`), and the Claude CLI probe never passes
/// them on (`ClaudeCLISession.launchEnvironment`). User configuration such as `CLAUDE_CONFIG_DIR` is not a marker.
public enum AgentSessionEnvironment {
    /// Whole-name markers.
    static let exactKeys: Set<String> = [
        "CLAUDECODE",
        "CLAUDE_PID",
        "CLAUDE_AGENT_SDK_VERSION",
        "AI_AGENT",
    ]

    /// Prefixes whose every variable belongs to the session: Orca's (`ORCA_PROVIDER_TREE`,
    /// `ORCA_AGENT_SESSION_ID`, its CLI handoff tokens) and Claude Code's.
    static let prefixes = ["ORCA_", "CLAUDE_CODE_"]

    /// Whether `key` names a variable an agent session sets.
    public static func isAgentSessionKey(_ key: String) -> Bool {
        self.exactKeys.contains(key) || self.prefixes.contains { key.hasPrefix($0) }
    }

    /// The agent-session variable names in `environment`, sorted. Names only; values are never returned.
    public static func markerKeys(in environment: [String: String]) -> [String] {
        environment.keys.filter(self.isAgentSessionKey).sorted()
    }

    /// `environment` without any agent-session variable.
    public static func removingAgentSessionKeys(from environment: [String: String]) -> [String: String] {
        environment.filter { !self.isAgentSessionKey($0.key) }
    }
}
