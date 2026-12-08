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

    /// The usage source written into a new config entry: the provider's own command, for a provider nobody has
    /// configured. `CodexBarConfig` asks only when it has no entry for the provider, so an existing entry, with or
    /// without a source, is never touched. A source an old version saved in defaults also counts as configured.
    /// Nil keeps upstream's Auto.
    public static func sourceForNewEntry(_ provider: UsageProvider) -> ProviderSourceMode? {
        guard self.isActive else { return nil }
        // Provider-specific by design: only these two read another app's sign-in under upstream's Auto.
        let legacySourceKey: String
        switch provider {
        case .claude: legacySourceKey = "claudeUsageDataSource"
        case .codex: legacySourceKey = "codexUsageDataSource"
        default: return nil
        }
        return self.appDefaults?.object(forKey: legacySourceKey) == nil ? .cli : nil
    }

    /// The app's own defaults domain, also from its bundled helper.
    private static var appDefaults: UserDefaults? {
        #if DEBUG
        // Tests must not read the developer's saved settings; those that need one provide it.
        if KeychainTestSafety.shouldIsolateUserStateUnderTests() {
            return ClaudeOAuthKeychainPromptPreference.applicationUserDefaultsOverrideForTesting
        }
        #endif
        return ClaudeOAuthKeychainPromptPreference.applicationUserDefaults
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
