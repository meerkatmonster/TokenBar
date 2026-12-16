import Foundation

/// Whether this process belongs to a Token Bar build: a bundle `Scripts/package_tokenbar.sh` marked with
/// `TokenBarFeatures` in Info.plist, or a helper inside one. Setting `TOKENBAR_FEATURES` to `1` or `0` overrides it
/// for one launch. The app's `TokenBarFeatures` and the credential defaults below both ask here.
public enum TokenBarBuild {
    public static let infoKey = "TokenBarFeatures"
    public static let environmentKey = "TOKENBAR_FEATURES"

    public static var isCurrentProcess: Bool {
        #if DEBUG
        if let override = self.overrideForTesting { return override }
        #endif
        return self.resolvedForProcess
    }

    /// The same answer as ``isCurrentProcess``, under the name the link and About code uses.
    public static var isTokenBar: Bool { self.isCurrentProcess }

    /// The bundle's own marker or the environment override only, for callers without an executable to inspect.
    public static func resolve(infoDictionary: [String: Any]?, environment: [String: String]) -> Bool {
        self.resolve(infoDictionary: infoDictionary, executableURL: nil, environment: environment)
    }

    private static let resolvedForProcess: Bool = resolve(
        infoDictionary: Bundle.main.infoDictionary,
        executableURL: Bundle.main.executableURL,
        environment: ProcessInfo.processInfo.environment)

    /// A bundled helper such as `CodexBarCLI` has no Info.plist of its own, so it takes the marker of the app whose
    /// `Contents/Helpers` or `Contents/MacOS` holds its symlink-resolved executable.
    public static func resolve(
        infoDictionary: [String: Any]?,
        executableURL: URL?,
        environment: [String: String],
        appInfoDictionary: (URL) -> [String: Any]? = { Bundle(url: $0)?.infoDictionary }) -> Bool
    {
        switch environment[self.environmentKey] {
        case "1": return true
        case "0": return false
        default: break
        }
        if (infoDictionary?[self.infoKey] as? Bool) == true { return true }
        guard let app = self.enclosingApp(of: executableURL) else { return false }
        return (appInfoDictionary(app)?[self.infoKey] as? Bool) == true
    }

    /// The `.app` whose `Contents/MacOS` or `Contents/Helpers` holds the symlink-resolved executable.
    static func enclosingApp(of executableURL: URL?) -> URL? {
        guard let executableURL else { return nil }
        let directory = executableURL.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = directory.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard ["MacOS", "Helpers"].contains(directory.lastPathComponent),
              contents.lastPathComponent == "Contents",
              app.pathExtension == "app"
        else { return nil }
        return app
    }

    // MARK: - The name System Settings shows

    public static let upstreamName = "CodexBar"

    /// The name System Settings lists this app under (Full Disk Access, Menu Bar), for messages that send the user
    /// there: the enclosing app's display name in a Best Dock Energy build, "CodexBar" in any other build. Core
    /// cannot reach the app target's `AppBrand`, so it reads the same Info.plist keys.
    public static var appName: String {
        self.appName(isTokenBar: self.isCurrentProcess)
    }

    public static func appName(
        isTokenBar: Bool,
        executableURL: URL? = Bundle.main.executableURL,
        appInfoDictionary: (URL) -> [String: Any]? = { Bundle(url: $0)?.infoDictionary }) -> String
    {
        guard isTokenBar,
              let app = self.enclosingApp(of: executableURL),
              let info = appInfoDictionary(app)
        else { return self.upstreamName }
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = (info[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty {
                return name
            }
        }
        return self.upstreamName
    }

    #if DEBUG
    @TaskLocal private static var overrideForTesting: Bool?

    public static func withOverrideForTesting<T>(_ isTokenBar: Bool, operation: () throws -> T) rethrows -> T {
        try self.$overrideForTesting.withValue(isTokenBar) {
            try operation()
        }
    }

    public static func withOverrideForTesting<T>(
        _ isTokenBar: Bool,
        isolation _: isolated (any Actor)? = #isolation,
        operation: () async throws -> T) async rethrows -> T
    {
        try await self.$overrideForTesting.withValue(isTokenBar) {
            try await operation()
        }
    }
    #endif
}
