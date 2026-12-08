import Foundation

/// Token Bar's credential defaults, for sharing the app with other people. By default it asks each provider's own
/// command line tool; reading a saved sign-in or a browser cookie takes an explicit choice in Settings.
///
/// Every rule is off in upstream CodexBar builds, which behave as before. See "Credential defaults" in
/// `docs/token-bar.md`.
public enum TokenBarCredentialPolicy {
    public static var isActive: Bool {
        TokenBarBuild.isCurrentProcess
    }

    /// The usage source for a provider whose user never chose one: the provider's own command. Nil keeps
    /// upstream's Auto. A stored choice, Auto included, is never replaced, and nothing is written to the config.
    public static func defaultSourceMode(for provider: UsageProvider) -> ProviderSourceMode? {
        guard self.isActive else { return nil }
        // Provider-specific by design: only these two read another app's sign-in under upstream's Auto.
        switch provider {
        case .claude, .codex: return .cli
        default: return nil
        }
    }

    /// Whether the app may renew a Claude OAuth token, itself with Claude Code's client ID or by starting `claude`
    /// for that purpose. Token Bar does neither: Claude Code renews its own token when the user runs it.
    public static var allowsClaudeTokenRenewal: Bool {
        !self.isActive
    }

    /// Whether the Claude CLI source may add details read with a browser session imported earlier. Token Bar uses
    /// only a cookie the user pasted.
    public static func allowsClaudeWebDetails(
        sourceMode: ProviderSourceMode,
        cookieSource: ProviderCookieSource?) -> Bool
    {
        !self.isActive || sourceMode != .cli || cookieSource == .manual
    }
}
