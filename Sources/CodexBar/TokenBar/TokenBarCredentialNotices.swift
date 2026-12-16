import CodexBarCore
import Foundation

/// What Token Bar says about its credential defaults (`TokenBarCredentialPolicy`): a warning beside a source that
/// reads a saved sign-in or a browser cookie, and what to install when the command it runs is missing. Everything
/// here is nil in upstream CodexBar builds.
enum TokenBarCredentialNotices {
    static func claudeSourceWarning(_ source: ClaudeUsageDataSource) -> String? {
        guard TokenBarCredentialPolicy.isActive else { return nil }
        return switch source {
        // Auto tries OAuth and the web API too.
        case .auto, .oauth, .web: L("tokenbar_claude_sign_in_warning")
        case .api, .cli: nil
        }
    }

    static func codexSourceWarning(_ source: CodexUsageDataSource) -> String? {
        guard TokenBarCredentialPolicy.isActive else { return nil }
        return switch source {
        // Auto reuses Codex's saved sign-in before it tries the CLI.
        case .auto, .oauth: L("tokenbar_codex_sign_in_warning")
        case .pat, .cli: nil
        }
    }

    /// `subtitle`, followed by the warning for turning on OpenAI's cookie import.
    static func addingOpenAICookieWarning(to subtitle: String) -> String {
        guard TokenBarCredentialPolicy.isActive else { return subtitle }
        return "\(subtitle) \(L("tokenbar_openai_cookie_warning"))"
    }

    /// `subtitle`, followed by the warning for a provider every source of which reads another app's sign-in or a
    /// browser cookie (`TokenBarCredentialPolicy.providersNotEnabledByDetection`), shown on its usage source row.
    static func addingSignInWarning(for provider: UsageProvider, to subtitle: String) -> String {
        guard TokenBarCredentialPolicy.isActive else { return subtitle }
        // Provider-specific by design: each warning names whose sign-in is read.
        let warning: String? = switch provider {
        case .gemini: L("tokenbar_gemini_sign_in_warning")
        case .antigravity: L("tokenbar_antigravity_sign_in_warning")
        default: nil
        }
        guard let warning else { return subtitle }
        return "\(subtitle) \(warning)"
    }

    /// Claude Code's token has expired and Token Bar left it to Claude Code to renew.
    static func claudeExpiredSignIn(error: String) -> String? {
        guard !TokenBarCredentialPolicy.allowsClaudeTokenRenewal,
              error == ClaudeOAuthCredentialsError.refreshDelegatedToClaudeCLI.localizedDescription
        else { return nil }
        return L("tokenbar_claude_sign_in_expired")
    }
}

/// The command a provider's CLI source runs is not installed.
struct TokenBarMissingCLINotice: Equatable {
    /// Short enough for one line under the provider's name in the menu.
    let title: String
    /// What to do, for Settings.
    let detail: String

    /// With the CLI source, its only step is unavailable exactly when the command cannot be found.
    static func resolve(
        provider: UsageProvider,
        usesCLISource: Bool,
        error: String?,
        attempts: [ProviderFetchAttempt]) -> TokenBarMissingCLINotice?
    {
        guard TokenBarCredentialPolicy.isActive, usesCLISource,
              error == ProviderFetchError.noAvailableStrategy(provider).localizedDescription,
              !attempts.isEmpty,
              attempts.allSatisfy({ $0.kind == .cli && !$0.wasAvailable })
        else { return nil }
        // Provider-specific by design: only these two default to their command line tool.
        switch provider {
        case .claude:
            return TokenBarMissingCLINotice(
                title: L("tokenbar_claude_install_title"),
                detail: L("tokenbar_claude_install_detail"))
        case .codex:
            return TokenBarMissingCLINotice(
                title: L("tokenbar_codex_install_title"),
                detail: L("tokenbar_codex_install_detail"))
        default:
            return nil
        }
    }
}

extension UsageStore {
    func tokenBarMissingCLINotice(for provider: UsageProvider) -> TokenBarMissingCLINotice? {
        guard TokenBarCredentialPolicy.isActive else { return nil }
        // Provider-specific by design: only these two default to their command line tool.
        let usesCLISource = switch provider {
        case .claude: self.settings.claudeUsageDataSource == .cli
        case .codex: self.settings.codexUsageDataSource == .cli
        default: false
        }
        return TokenBarMissingCLINotice.resolve(
            provider: provider,
            usesCLISource: usesCLISource,
            error: self.error(for: provider),
            attempts: self.fetchAttempts(for: provider))
    }
}
