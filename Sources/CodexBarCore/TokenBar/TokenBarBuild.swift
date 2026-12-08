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
        guard let executableURL else { return false }
        let directory = executableURL.standardizedFileURL.resolvingSymlinksInPath().deletingLastPathComponent()
        let contents = directory.deletingLastPathComponent()
        let app = contents.deletingLastPathComponent()
        guard ["MacOS", "Helpers"].contains(directory.lastPathComponent),
              contents.lastPathComponent == "Contents",
              app.pathExtension == "app"
        else { return false }
        return (appInfoDictionary(app)?[self.infoKey] as? Bool) == true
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
