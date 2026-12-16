import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCLI
@testable import CodexBarCore

/// Token Bar's credential defaults (`TokenBarCredentialPolicy`). Each test says which kind of build it stands in
/// for; none reads a real sign-in, launches a provider's command or uses the network.
@Suite(.serialized)
@MainActor
struct TokenBarCredentialDefaultsTests {
    private static func settings(config: CodexBarConfig? = nil) -> SettingsStore {
        testSettingsStore(suiteName: "TokenBarCredentialDefaultsTests", config: config)
    }

    // MARK: - Which builds

    @Test
    func `a marked app and its bundled helpers are Token Bar builds`() {
        let helper = URL(fileURLWithPath: "/Applications/Example.app/Contents/Helpers/CodexBarCLI")
        let marked: (URL) -> [String: Any]? = { url in
            url.path == "/Applications/Example.app" ? [TokenBarBuild.infoKey: true] : nil
        }
        func resolve(
            info: [String: Any]? = nil,
            executable: URL? = nil,
            environment: [String: String] = [:]) -> Bool
        {
            TokenBarBuild.resolve(
                infoDictionary: info,
                executableURL: executable,
                environment: environment,
                appInfoDictionary: marked)
        }

        #expect(resolve(info: [TokenBarBuild.infoKey: true]))
        #expect(resolve(executable: helper))
        #expect(!resolve(executable: URL(fileURLWithPath: "/Applications/Other.app/Contents/Helpers/CodexBarCLI")))
        #expect(!resolve(executable: URL(fileURLWithPath: "/usr/local/bin/codexbar")))
        #expect(!resolve(info: ["CFBundleName": "CodexBar"]))
        #expect(!resolve(executable: helper, environment: [TokenBarBuild.environmentKey: "0"]))
        #expect(resolve(environment: [TokenBarBuild.environmentKey: "1"]))
    }

    // MARK: - Usage sources

    @Test
    func `a fresh install gets each provider's own command, and keeps it after a relaunch`() throws {
        try TokenBarBuild.withOverrideForTesting(true) {
            let suiteName = "TokenBarCredentialDefaultsTests-fresh-\(UUID().uuidString)"
            let settings = testSettingsStore(suiteName: suiteName)
            #expect(settings.claudeUsageDataSource == .cli)
            #expect(settings.codexUsageDataSource == .cli)
            #expect(settings.claudeSettingsSnapshot(tokenOverride: nil).usageDataSource == .cli)

            // The next launch finds entries for every provider, so the choice has to be in them.
            let store = testConfigStore(suiteName: "\(suiteName)-saved")
            try store.save(settings.configSnapshot)
            let reloaded = try #require(try store.load())
            #expect(reloaded.providerConfig(for: .claude)?.source == .cli)
            #expect(reloaded.providerConfig(for: .codex)?.source == .cli)
        }
    }

    @Test
    func `an existing entry without a source keeps Auto`() {
        TokenBarBuild.withOverrideForTesting(true) {
            let settings = Self.settings(config: CodexBarConfig(providers: [
                ProviderConfig(id: .claude),
                ProviderConfig(id: .codex, cookieSource: .off),
            ]))
            #expect(settings.claudeUsageDataSource == .auto)
            #expect(settings.codexUsageDataSource == .auto)
            #expect(settings.configSnapshot.providerConfig(for: .claude)?.source == nil)
            #expect(settings.configSnapshot.providerConfig(for: .codex)?.source == nil)
        }
    }

    @Test
    func `only a provider the config does not have yet gets the command`() throws {
        try TokenBarBuild.withOverrideForTesting(true) {
            let store = testConfigStore(suiteName: "TokenBarCredentialDefaultsTests-partial-\(UUID().uuidString)")
            try store.save(CodexBarConfig(providers: [ProviderConfig(id: .codex)]))
            // As an older file would be: Codex configured, Claude never.
            let written = try #require(try JSONSerialization.jsonObject(
                with: Data(contentsOf: store.fileURL)) as? [String: Any])
            let providers = try #require(written["providers"] as? [[String: Any]])
            var trimmed = written
            trimmed["providers"] = providers.filter { $0["id"] as? String == "codex" }
            try JSONSerialization.data(withJSONObject: trimmed).write(to: store.fileURL)

            let loaded = try #require(try store.load())
            #expect(loaded.providerConfig(for: .codex)?.source == nil)
            #expect(loaded.providerConfig(for: .claude)?.source == .cli)
            #expect(loaded.providerConfig(for: .gemini)?.source == nil)
        }
    }

    @Test
    func `a source saved in defaults by an old version counts as configured`() {
        let defaults = InMemoryUserDefaults(values: ["codexUsageDataSource": "oauth"])
        TokenBarBuild.withOverrideForTesting(true) {
            ClaudeOAuthKeychainPromptPreference.withApplicationUserDefaultsOverrideForTesting(defaults) {
                #expect(TokenBarCredentialPolicy.sourceForNewEntry(.codex) == nil)
                #expect(TokenBarCredentialPolicy.sourceForNewEntry(.claude) == .cli)
            }
        }
    }

    @Test
    func `upstream builds keep Auto`() {
        TokenBarBuild.withOverrideForTesting(false) {
            let settings = Self.settings()
            #expect(settings.claudeUsageDataSource == .auto)
            #expect(settings.codexUsageDataSource == .auto)
            #expect(settings.configSnapshot.providerConfig(for: .claude)?.source == nil)
            #expect(TokenBarCredentialPolicy.sourceForNewEntry(.claude) == nil)
            #expect(TokenBarCredentialPolicy.allowsClaudeTokenRenewal)
        }
    }

    @Test(arguments: [ProviderSourceMode.auto, .oauth, .cli])
    func `a stored choice is never replaced`(source: ProviderSourceMode) {
        TokenBarBuild.withOverrideForTesting(true) {
            let settings = Self.settings(config: CodexBarConfig(providers: [
                ProviderConfig(id: .claude, source: source),
                ProviderConfig(id: .codex, source: source),
            ]))
            #expect(settings.claudeUsageDataSource.rawValue == source.rawValue)
            #expect(settings.codexUsageDataSource.rawValue == source.rawValue)
        }
    }

    @Test
    func `OAuth and the web source stay available as choices`() {
        TokenBarBuild.withOverrideForTesting(true) {
            let settings = Self.settings()
            settings.claudeUsageDataSource = .oauth
            #expect(settings.claudeUsageDataSource == .oauth)
            settings.claudeUsageDataSource = .web
            #expect(settings.claudeUsageDataSource == .web)
        }
    }

    @Test
    func `the bundled command line tool follows the same rule`() throws {
        let selection = TokenAccountCLISelection(label: nil, index: nil, allAccounts: false)
        try TokenBarBuild.withOverrideForTesting(true) {
            // With no config file the tool builds a default one, as the app does.
            let fresh = try TokenAccountCLIContext(selection: selection, config: .makeDefault(), verbose: false)
            #expect(fresh.preferredSourceMode(for: .claude) == .cli)
            let configured = try TokenAccountCLIContext(
                selection: selection,
                config: CodexBarConfig(providers: [ProviderConfig(id: .codex)]),
                verbose: false)
            #expect(configured.preferredSourceMode(for: .codex) == .auto)
        }
    }

    @Test
    func `the CLI source uses only a cookie the user pasted`() {
        TokenBarBuild.withOverrideForTesting(true) {
            let allows = TokenBarCredentialPolicy.allowsClaudeWebDetails
            #expect(!allows(.cli, .auto))
            #expect(!allows(.cli, nil))
            #expect(allows(.cli, .manual))
            #expect(allows(.oauth, .auto))
            #expect(allows(.web, .auto))
        }
        TokenBarBuild.withOverrideForTesting(false) {
            #expect(TokenBarCredentialPolicy.allowsClaudeWebDetails(sourceMode: .cli, cookieSource: .auto))
        }
    }

    // MARK: - OpenAI cookies

    @Test
    func `an existing config with no cookie choice is not consent to import cookies`() {
        let config = CodexBarConfig(providers: [ProviderConfig(id: .codex)])
        func inferred(isTokenBar: Bool, config: CodexBarConfig) -> Bool {
            TokenBarBuild.withOverrideForTesting(isTokenBar) {
                SettingsStore.initializeOpenAIWebAccessPreference(
                    userDefaults: InMemoryUserDefaults(), config: config, hadExistingConfig: true)
            }
        }

        #expect(!inferred(isTokenBar: true, config: config))
        #expect(inferred(isTokenBar: false, config: config))
        // A choice made in the config still counts.
        #expect(inferred(isTokenBar: true, config: CodexBarConfig(providers: [
            ProviderConfig(id: .codex, cookieSource: .auto),
        ])))
    }

    @Test
    func `a saved cookie preference is kept, and the shared config is left alone`() {
        TokenBarBuild.withOverrideForTesting(true) {
            let config = CodexBarConfig(providers: [ProviderConfig(id: .codex)])
            let kept = testSettingsStore(
                suiteName: "TokenBarCredentialDefaultsTests-kept",
                config: config,
                prepareDefaults: { $0.set(true, forKey: "openAIWebAccessEnabled") })
            #expect(kept.openAIWebAccessEnabled)
            #expect(kept.codexCookieSource == .auto)

            let unchosen = Self.settings(config: config)
            #expect(!unchosen.openAIWebAccessEnabled)
            #expect(unchosen.codexCookieSource == .off)
            // CodexBar reads the same file, so Token Bar must not switch its cookies off.
            #expect(unchosen.configSnapshot.providerConfig(for: .codex)?.cookieSource == nil)
        }
    }

    @Test
    func `the CLI source does not reuse Codex's sign-in for reset credits`() async throws {
        let home = FileManager.default.temporaryDirectory
            .appendingPathComponent("TokenBarCredentialDefaultsTests-\(UUID().uuidString)", isDirectory: true)
        try await TokenBarBuild.withOverrideForTesting(true) {
            let store = UsageStore(
                fetcher: UsageFetcher(environment: [:]),
                browserDetection: BrowserDetection(cacheTTL: 0),
                settings: Self.settings(),
                startupBehavior: .testing)
            // Reading a sign-in would throw here: the home does not exist.
            let credits = try await store.codexResetCreditsFetcher()(["CODEX_HOME": home.path])
            #expect(credits == nil)
        }
    }

    // MARK: - Claude token renewal

    @Test
    func `Token Bar never calls the token endpoint`() async {
        await TokenBarBuild.withOverrideForTesting(true) {
            await #expect {
                _ = try await ClaudeOAuthCredentialsStore.refreshAccessToken(
                    refreshToken: "test-refresh-token",
                    existingScopes: ["user:profile"],
                    existingRateLimitTier: nil)
            } throws: { error in
                guard case ClaudeOAuthCredentialsError.refreshDelegatedToClaudeCLI = error else { return false }
                return true
            }
        }
    }

    @Test
    func `Token Bar never starts claude to renew an expired token`() async {
        let attempts = AttemptCounter()
        let fetcher = ClaudeUsageFetcher(
            browserDetection: BrowserDetection(cacheTTL: 0),
            environment: [:],
            runtime: .app,
            dataSource: .oauth)
        let delegated: @Sendable (Date, TimeInterval, [String: String]) async
            -> ClaudeOAuthDelegatedRefreshCoordinator.Outcome = { _, _, _ in
            attempts.record()
            return .attemptedSucceeded
        }
        let expired: @Sendable ([String: String], Bool, Bool) async throws -> ClaudeOAuthCredentials = { _, _, _ in
            throw ClaudeOAuthCredentialsError.refreshDelegatedToClaudeCLI
        }

        await TokenBarBuild.withOverrideForTesting(true) {
            await ProviderInteractionContext.$current.withValue(.userInitiated) {
                await ClaudeUsageFetcher.$delegatedRefreshAttemptOverride.withValue(delegated) {
                    await ClaudeUsageFetcher.$loadOAuthCredentialsOverride.withValue(expired) {
                        await #expect {
                            _ = try await fetcher.loadLatestUsage(model: "sonnet")
                        } throws: { error in
                            guard case ClaudeOAuthCredentialsError.refreshDelegatedToClaudeCLI = error else {
                                return false
                            }
                            return true
                        }
                    }
                }
            }
        }
        #expect(attempts.count == 0)
    }

    @Test
    func `an expired sign-in says how to renew it`() {
        let raw = ClaudeOAuthCredentialsError.refreshDelegatedToClaudeCLI.localizedDescription
        TokenBarBuild.withOverrideForTesting(true) {
            let message = ClaudeUIErrorMapper.userFacingMessage(raw, staleSnapshotUpdatedAt: nil)
            #expect(message == L("tokenbar_claude_sign_in_expired"))
        }
        TokenBarBuild.withOverrideForTesting(false) {
            #expect(ClaudeUIErrorMapper.userFacingMessage(raw, staleSnapshotUpdatedAt: nil) == L(raw))
        }
    }

    // MARK: - Warnings and missing commands

    @Test
    func `sources that read a sign-in carry a warning, in Token Bar only`() {
        TokenBarBuild.withOverrideForTesting(true) {
            let claude = ClaudeUsageDataSource.allCases.filter {
                TokenBarCredentialNotices.claudeSourceWarning($0) != nil
            }
            #expect(claude == [.auto, .oauth, .web])
            let codex = CodexUsageDataSource.allCases.filter {
                TokenBarCredentialNotices.codexSourceWarning($0) != nil
            }
            #expect(codex == [.auto, .oauth])
            #expect(TokenBarCredentialNotices.addingOpenAICookieWarning(to: "Cookies.").count > "Cookies.".count)
        }
        TokenBarBuild.withOverrideForTesting(false) {
            #expect(TokenBarCredentialNotices.claudeSourceWarning(.oauth) == nil)
            #expect(TokenBarCredentialNotices.codexSourceWarning(.oauth) == nil)
            #expect(TokenBarCredentialNotices.addingOpenAICookieWarning(to: "Cookies.") == "Cookies.")
        }
    }

    // MARK: - First-launch detection

    private static func entry(
        _ provider: UsageProvider,
        enabled: Bool? = nil,
        source: ProviderSourceMode? = nil) -> ProviderConfig
    {
        ProviderConfig(id: provider.instanceID, enabled: enabled, source: source)
    }

    @Test
    func `detection does not turn on providers that read another app's sign-in`() {
        TokenBarBuild.withOverrideForTesting(true) {
            for provider in [UsageProvider.gemini, .antigravity] {
                for current in [nil, Self.entry(provider), Self.entry(provider, enabled: false)] {
                    let enabled = TokenBarCredentialPolicy.enablementAfterDetection(
                        provider, detected: true, current: current)
                    #expect(enabled == nil, "\(provider) is left as it is")
                }
            }
            // A fresh install's entries (enabled from the descriptor, source from the policy) stay off.
            let settings = Self.settings()
            for provider in [UsageProvider.gemini, .antigravity] {
                let current = settings.configSnapshot.providerConfig(for: provider.instanceID)
                #expect(TokenBarCredentialPolicy.enablementAfterDetection(
                    provider, detected: true, current: current) == nil)
                #expect(current?.enabled != true, "\(provider)")
            }
        }
    }

    @Test
    func `detection turns on Claude and Codex only with a source that does not read a sign-in`() {
        TokenBarBuild.withOverrideForTesting(true) {
            for provider in [UsageProvider.claude, .codex] {
                func after(_ current: ProviderConfig?, detected: Bool = true) -> Bool? {
                    TokenBarCredentialPolicy.enablementAfterDetection(provider, detected: detected, current: current)
                }
                #expect(after(Self.entry(provider, source: .cli)) == true)
                #expect(after(Self.entry(provider, source: .api)) == true)
                for source in [nil, ProviderSourceMode.auto, .oauth, .web] {
                    let label = "\(provider) \(String(describing: source))"
                    #expect(after(Self.entry(provider, source: source)) == false, "\(label)")
                    #expect(after(Self.entry(provider, enabled: false, source: source)) == false)
                }
                #expect(after(nil) == false)
                // Not found: as upstream.
                #expect(after(Self.entry(provider, source: .cli), detected: false) == false)
            }
            // A fresh install's entries carry the command line source, so a found tool is turned on.
            let settings = Self.settings()
            for provider in [UsageProvider.claude, .codex] {
                let current = settings.configSnapshot.providerConfig(for: provider.instanceID)
                #expect(TokenBarCredentialPolicy.enablementAfterDetection(
                    provider, detected: true, current: current) == true)
            }
        }
    }

    @Test
    func `a provider already enabled stays enabled`() {
        TokenBarBuild.withOverrideForTesting(true) {
            for provider in [UsageProvider.gemini, .antigravity] {
                for detected in [true, false] {
                    #expect(TokenBarCredentialPolicy.enablementAfterDetection(
                        provider, detected: detected, current: Self.entry(provider, enabled: true)) == nil)
                }
            }
            for provider in [UsageProvider.claude, .codex] {
                for source in [nil, ProviderSourceMode.auto, .oauth, .web] {
                    #expect(TokenBarCredentialPolicy.enablementAfterDetection(
                        provider,
                        detected: true,
                        current: Self.entry(provider, enabled: true, source: source)) == nil)
                }
            }
        }
    }

    @Test
    func `upstream detection is unchanged`() {
        TokenBarBuild.withOverrideForTesting(false) {
            for provider in [UsageProvider.codex, .claude, .gemini, .antigravity] {
                for detected in [true, false] {
                    for current in [nil, Self.entry(provider), Self.entry(provider, enabled: true, source: .auto)] {
                        #expect(TokenBarCredentialPolicy.enablementAfterDetection(
                            provider, detected: detected, current: current) == detected)
                    }
                }
            }
        }
    }

    @Test
    func `Gemini and Antigravity carry a warning, in Token Bar only`() {
        TokenBarBuild.withOverrideForTesting(true) {
            for provider in [UsageProvider.gemini, .antigravity] {
                let text = TokenBarCredentialNotices.addingSignInWarning(for: provider, to: "Source.")
                #expect(text.hasPrefix("Source. ") && text.count > "Source. ".count, "\(provider)")
            }
            #expect(TokenBarCredentialNotices.addingSignInWarning(for: .cursor, to: "Source.") == "Source.")
        }
        TokenBarBuild.withOverrideForTesting(false) {
            #expect(TokenBarCredentialNotices.addingSignInWarning(for: .gemini, to: "Source.") == "Source.")
        }
    }

    /// Runs the CLI source's real pipeline with no `claude` to find, off the main actor.
    private nonisolated static func fetchWithoutClaude() async -> ProviderFetchOutcome {
        let browserDetection = BrowserDetection(cacheTTL: 0)
        let context = ProviderFetchContext(
            runtime: .app,
            sourceMode: .cli,
            includeCredits: false,
            webTimeout: 1,
            webDebugDumpHTML: false,
            verbose: false,
            env: [:],
            settings: nil,
            fetcher: UsageFetcher(environment: [:]),
            claudeFetcher: ClaudeUsageFetcher(browserDetection: browserDetection),
            browserDetection: browserDetection)
        return await ClaudeCLIResolver.withResolvedBinaryPathOverrideForTesting("/nonexistent/claude") {
            await ProviderDescriptorRegistry.descriptor(for: .claude).fetchOutcome(context: context)
        }
    }

    @Test
    func `a missing claude command asks to install Claude Code`() async {
        await TokenBarBuild.withOverrideForTesting(true) {
            let outcome = await Self.fetchWithoutClaude()
            guard case let .failure(error) = outcome.result else {
                Issue.record("Expected the CLI source to have nothing to run")
                return
            }
            let notice = TokenBarMissingCLINotice.resolve(
                provider: .claude,
                usesCLISource: true,
                error: error.localizedDescription,
                attempts: outcome.attempts)
            #expect(notice?.title == L("tokenbar_claude_install_title"))
            #expect(notice?.detail == L("tokenbar_claude_install_detail"))
            // Another source's failure is not about the command.
            #expect(TokenBarMissingCLINotice.resolve(
                provider: .claude,
                usesCLISource: false,
                error: error.localizedDescription,
                attempts: outcome.attempts) == nil)
        }
    }

    @Test
    func `an installed command that fails is still an error`() {
        TokenBarBuild.withOverrideForTesting(true) {
            let ran = ProviderFetchAttempt(
                strategyID: "claude.cli", kind: .cli, wasAvailable: true, errorDescription: "timed out")
            #expect(TokenBarMissingCLINotice.resolve(
                provider: .claude,
                usesCLISource: true,
                error: "timed out",
                attempts: [ran]) == nil)
        }
    }
}

private final class AttemptCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0

    var count: Int {
        self.lock.withLock { self.value }
    }

    func record() {
        self.lock.withLock { self.value += 1 }
    }
}
