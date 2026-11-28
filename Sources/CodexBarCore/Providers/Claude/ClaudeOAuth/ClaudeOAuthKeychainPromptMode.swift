import Foundation

enum ClaudeOAuthApplicationDefaults {
    static func resolve(
        domain: String,
        currentBundleIdentifier: String? = Bundle.main.bundleIdentifier,
        suiteFactory: (String) -> UserDefaults? = { UserDefaults(suiteName: $0) }) -> UserDefaults
    {
        // The app already owns its standard domain; child processes still need the shared suite.
        if domain == currentBundleIdentifier {
            return .standard
        }
        return suiteFactory(domain) ?? .standard
    }

    /// Resolves `domain` for the running process.
    static func resolveForCurrentProcess(domain: String) -> UserDefaults {
        #if DEBUG
        if let identity = self.taskProcessIdentityOverride {
            return identity.defaultsForDomain(domain)
        }
        #endif
        return self.resolve(domain: domain)
    }

    #if DEBUG
    /// Stands in for the running process in tests: the `Bundle.main` values the domain resolver reads, and the
    /// persistent domains the process can open, so no test touches the developer's real defaults.
    final class ProcessIdentity: @unchecked Sendable {
        let bundleIdentifier: String?
        let bundleURL: URL?
        let executableURL: URL?
        let invocationURL: URL?
        let defaultsForDomain: (String) -> UserDefaults

        init(
            bundleIdentifier: String?,
            bundleURL: URL? = nil,
            executableURL: URL? = nil,
            invocationURL: URL? = nil,
            defaultsForDomain: @escaping (String) -> UserDefaults)
        {
            self.bundleIdentifier = bundleIdentifier
            self.bundleURL = bundleURL
            self.executableURL = executableURL
            self.invocationURL = invocationURL
            self.defaultsForDomain = defaultsForDomain
        }
    }

    @TaskLocal static var taskProcessIdentityOverride: ProcessIdentity?

    static func withProcessIdentityForTesting<T>(
        _ identity: ProcessIdentity,
        operation: () throws -> T) rethrows -> T
    {
        try self.$taskProcessIdentityOverride.withValue(identity) {
            try operation()
        }
    }
    #endif
}

public enum ClaudeOAuthKeychainPromptMode: String, Sendable, Codable, CaseIterable {
    case never
    case onlyOnUserAction
    case always
}

public enum ClaudeOAuthKeychainPromptPreference {
    static let releaseApplicationDefaultsDomain = "com.steipete.codexbar"
    static let debugApplicationDefaultsDomain = "com.steipete.codexbar.debug"
    /// Info.plist key a rebranded build (a fork with its own bundle identifier) sets to that same bundle
    /// identifier, its Settings' own domain. Without it, such a build would save these preferences in its own
    /// domain but read them back from the upstream app's. Any other value is ignored.
    static let defaultsDomainInfoKey = "CodexBarDefaultsDomain"
    private static let userDefaultsKey = "claudeOAuthKeychainPromptMode"

    static var applicationDefaultsDomain: String {
        #if DEBUG
        if let identity = ClaudeOAuthApplicationDefaults.taskProcessIdentityOverride {
            return self.resolveApplicationDefaultsDomain(
                bundleIdentifier: identity.bundleIdentifier,
                bundleURL: identity.bundleURL,
                executableURL: identity.executableURL,
                invocationURL: identity.invocationURL)
        }
        #endif
        return self.resolveApplicationDefaultsDomain(
            bundleIdentifier: Bundle.main.bundleIdentifier,
            bundleURL: Bundle.main.bundleURL,
            executableURL: Bundle.main.executableURL,
            invocationURL: CommandLine.arguments.first.map(URL.init(fileURLWithPath:)))
    }

    #if DEBUG
    private final class UserDefaultsBox: @unchecked Sendable {
        let value: UserDefaults

        init(_ value: UserDefaults) {
            self.value = value
        }
    }

    @TaskLocal private static var taskOverride: ClaudeOAuthKeychainPromptMode?
    @TaskLocal private static var taskApplicationUserDefaultsOverride: UserDefaultsBox?
    @TaskLocal private static var taskImplicitApplicationUserDefaultsOverride: UserDefaultsBox?
    #endif

    public static func current(userDefaults: UserDefaults? = nil) -> ClaudeOAuthKeychainPromptMode {
        self.effectiveMode(userDefaults: userDefaults)
    }

    public static func storedMode(userDefaults: UserDefaults? = nil) -> ClaudeOAuthKeychainPromptMode {
        #if DEBUG
        if let taskOverride {
            return taskOverride
        }
        // Unit tests must not inherit the developer's persisted app preference. Tests that exercise a specific
        // policy use a task or UserDefaults override explicitly.
        if userDefaults == nil,
           self.taskApplicationUserDefaultsOverride == nil,
           KeychainTestSafety.shouldIsolateUserStateUnderTests()
        {
            return .onlyOnUserAction
        }
        #endif
        let userDefaults = userDefaults ?? self.applicationUserDefaults
        if let raw = userDefaults.string(forKey: self.userDefaultsKey),
           let mode = ClaudeOAuthKeychainPromptMode(rawValue: raw)
        {
            return mode
        }
        return .onlyOnUserAction
    }

    public static func isApplicable(
        readStrategy: ClaudeOAuthKeychainReadStrategy = ClaudeOAuthKeychainReadStrategyPreference.current()) -> Bool
    {
        readStrategy == .securityFramework
    }

    public static func effectiveMode(
        userDefaults: UserDefaults? = nil,
        readStrategy: ClaudeOAuthKeychainReadStrategy = ClaudeOAuthKeychainReadStrategyPreference.current())
        -> ClaudeOAuthKeychainPromptMode
    {
        guard self.isApplicable(readStrategy: readStrategy) else {
            return .always
        }
        return self.storedMode(userDefaults: userDefaults)
    }

    public static func securityFrameworkFallbackMode(
        userDefaults: UserDefaults? = nil,
        readStrategy: ClaudeOAuthKeychainReadStrategy = ClaudeOAuthKeychainReadStrategyPreference.current())
        -> ClaudeOAuthKeychainPromptMode
    {
        if readStrategy == .securityCLIExperimental {
            return self.storedMode(userDefaults: userDefaults)
        }
        return self.effectiveMode(userDefaults: userDefaults, readStrategy: readStrategy)
    }

    static var applicationUserDefaults: UserDefaults {
        self.userDefaults(or: ClaudeOAuthApplicationDefaults.resolveForCurrentProcess(
            domain: self.applicationDefaultsDomain))
    }

    static func userDefaults(or fallback: @autoclosure () -> UserDefaults) -> UserDefaults {
        #if DEBUG
        if let taskApplicationUserDefaultsOverride {
            return taskApplicationUserDefaultsOverride.value
        }
        if let taskImplicitApplicationUserDefaultsOverride {
            return taskImplicitApplicationUserDefaultsOverride.value
        }
        #endif
        return fallback()
    }

    static func resolveApplicationDefaultsDomain(
        bundleIdentifier: String?,
        bundleURL: URL?,
        executableURL: URL?,
        invocationURL: URL?,
        bundleIdentifierForApp: (URL) -> String? = { Bundle(url: $0)?.bundleIdentifier },
        declaredDomainForApp: (URL) -> String? = { url in
            Bundle(url: url)?.object(forInfoDictionaryKey: ClaudeOAuthKeychainPromptPreference.defaultsDomainInfoKey)
                as? String
        }) -> String
    {
        if let domain = self.defaultsDomain(forBundleIdentifier: bundleIdentifier) {
            return domain
        }
        if let domain = self.declaredDefaultsDomain(
            bundleIdentifier: bundleIdentifier,
            executableURL: executableURL,
            bundleIdentifierForApp: bundleIdentifierForApp,
            declaredDomainForApp: declaredDomainForApp)
        {
            return domain
        }

        let candidates = [bundleURL, executableURL, invocationURL].compactMap(\.self)
        var visitedPaths = Set<String>()
        for candidate in candidates {
            var current = candidate.standardizedFileURL.resolvingSymlinksInPath()
            let ancestorCount = current.pathComponents.count
            for _ in 0..<ancestorCount {
                if current.pathExtension == "app",
                   visitedPaths.insert(current.path).inserted,
                   let domain = self.defaultsDomain(forBundleIdentifier: bundleIdentifierForApp(current))
                {
                    return domain
                }
                current.deleteLastPathComponent()
            }
        }
        return self.releaseApplicationDefaultsDomain
    }

    /// The domain a rebranded app declares, for its main executable or a bundled helper.
    ///
    /// Only the running executable's resolved path selects the app: it must sit directly in the app's
    /// `Contents/MacOS` or `Contents/Helpers`. The invocation path never does. The declaration counts only
    /// when it equals that app's own bundle identifier and lies outside upstream's namespace, so it can
    /// name no domain other than the one the app's Settings write to.
    private static func declaredDefaultsDomain(
        bundleIdentifier: String?,
        executableURL: URL?,
        bundleIdentifierForApp: (URL) -> String?,
        declaredDomainForApp: (URL) -> String?) -> String?
    {
        guard let executableURL else { return nil }
        let executableDirectory = executableURL.standardizedFileURL.resolvingSymlinksInPath()
            .deletingLastPathComponent()
        let contentsURL = executableDirectory.deletingLastPathComponent()
        let appURL = contentsURL.deletingLastPathComponent()
        guard ["MacOS", "Helpers"].contains(executableDirectory.lastPathComponent),
              contentsURL.lastPathComponent == "Contents",
              appURL.pathExtension == "app",
              let appIdentifier = bundleIdentifierForApp(appURL), !appIdentifier.isEmpty,
              declaredDomainForApp(appURL) == appIdentifier,
              !self.isReservedDefaultsDomain(appIdentifier)
        else { return nil }
        // A process with its own bundle identity must be that app, not another bundle placed inside it.
        if let bundleIdentifier, bundleIdentifier != appIdentifier {
            return nil
        }
        return appIdentifier
    }

    /// Upstream's release and debug domains and their children. Case-insensitive, as defaults files are.
    private static func isReservedDefaultsDomain(_ domain: String) -> Bool {
        let lowered = domain.lowercased()
        return [self.releaseApplicationDefaultsDomain, self.debugApplicationDefaultsDomain].contains { reserved in
            lowered == reserved || lowered.hasPrefix("\(reserved).")
        }
    }

    private static func defaultsDomain(forBundleIdentifier bundleIdentifier: String?) -> String? {
        guard let bundleIdentifier else { return nil }
        // Check debug first because its identifier is a child of the release identifier.
        if bundleIdentifier == self.debugApplicationDefaultsDomain
            || bundleIdentifier.hasPrefix("\(self.debugApplicationDefaultsDomain).")
        {
            return self.debugApplicationDefaultsDomain
        }
        if bundleIdentifier == self.releaseApplicationDefaultsDomain
            || bundleIdentifier.hasPrefix("\(self.releaseApplicationDefaultsDomain).")
        {
            return self.releaseApplicationDefaultsDomain
        }
        return nil
    }

    #if DEBUG
    public static func withTaskOverrideForTesting<T>(
        _ mode: ClaudeOAuthKeychainPromptMode?,
        operation: () throws -> T) rethrows -> T
    {
        try self.$taskOverride.withValue(mode) {
            try operation()
        }
    }

    public static func withTaskOverrideForTesting<T>(
        _ mode: ClaudeOAuthKeychainPromptMode?,
        isolation _: isolated (any Actor)? = #isolation,
        operation: () async throws -> T) async rethrows -> T
    {
        try await self.$taskOverride.withValue(mode) {
            try await operation()
        }
    }

    public static var currentTaskOverrideForTesting: ClaudeOAuthKeychainPromptMode? {
        self.taskOverride
    }

    static var applicationUserDefaultsOverrideForTesting: UserDefaults? {
        self.taskApplicationUserDefaultsOverride?.value ?? self.taskImplicitApplicationUserDefaultsOverride?.value
    }

    static func withApplicationUserDefaultsOverrideForTesting<T>(
        _ userDefaults: UserDefaults?,
        operation: () throws -> T) rethrows -> T
    {
        try self.$taskApplicationUserDefaultsOverride.withValue(userDefaults.map(UserDefaultsBox.init)) {
            try operation()
        }
    }

    static func withApplicationUserDefaultsOverrideForTesting<T>(
        _ userDefaults: UserDefaults?,
        operation: () async throws -> T) async rethrows -> T
    {
        try await self.$taskApplicationUserDefaultsOverride.withValue(userDefaults.map(UserDefaultsBox.init)) {
            try await operation()
        }
    }

    static func withImplicitApplicationUserDefaultsOverrideForTesting<T>(
        _ userDefaults: UserDefaults?,
        operation: () throws -> T) rethrows -> T
    {
        try self.$taskImplicitApplicationUserDefaultsOverride.withValue(userDefaults.map(UserDefaultsBox.init)) {
            try operation()
        }
    }
    #endif
}
