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

    /// Providers that first-launch detection turns on in upstream builds although every source they have reads
    /// another app's saved sign-in or a browser cookie: Gemini (the Gemini CLI's `oauth_creds.json`, renewed with
    /// its client ID, or Google cookies) and Antigravity (its app's local session and Google sign-in). Token Bar
    /// leaves them as they are; the user turns them on in Settings → Providers.
    public static let providersNotEnabledByDetection: Set<UsageProvider> = [.gemini, .antigravity]

    /// What first-launch detection writes into a provider's `enabled`, given whether it found the provider's tool and
    /// the provider's current entry. Nil leaves the entry as it is.
    ///
    /// Upstream writes `detected`. Token Bar never turns on a provider whose source would read another app's sign-in:
    /// the providers above are left alone (one already enabled stays enabled), and Claude or Codex is turned on only
    /// when its source runs the provider's own command or uses a key the user entered. An entry already explicitly
    /// enabled stays enabled.
    public static func enablementAfterDetection(
        _ provider: UsageProvider,
        detected: Bool,
        current: ProviderConfig?) -> Bool?
    {
        guard self.isActive else { return detected }
        if self.providersNotEnabledByDetection.contains(provider) { return nil }
        // Provider-specific by design: only these two get a command line source in Token Bar builds.
        guard provider == .claude || provider == .codex, detected else { return detected }
        switch current?.source {
        case .cli, .api: return true
        // Auto (or no source) tries the saved sign-in first; OAuth and Web read it outright.
        case .auto, .oauth, .web, nil: return current?.enabled == true ? nil : false
        }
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
