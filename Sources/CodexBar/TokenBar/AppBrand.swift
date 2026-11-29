import Foundation

/// The name the running app goes by. A rebranded bundle (Token Bar) reports its own name; anything
/// that is not a packaged app, such as a test run, keeps the upstream name.
enum AppBrand {
    static let upstreamName = "CodexBar"

    static let name: String = resolveName(
        bundleURL: Bundle.main.bundleURL,
        infoDictionary: Bundle.main.infoDictionary)

    static func resolveName(bundleURL: URL, infoDictionary: [String: Any]?) -> String {
        guard bundleURL.pathExtension == "app" else { return self.upstreamName }
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = (infoDictionary?[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
               !name.isEmpty
            {
                return name
            }
        }
        return self.upstreamName
    }
}

/// Whether this build runs Token Bar's own features: the Dock panels, with their capacity recording, Calendar
/// and Accessibility requests, and the Settings → Dock pane. `Scripts/package_tokenbar.sh` marks the bundles it
/// rebrands with `TokenBarFeatures` in Info.plist; any other build of this source (upstream's
/// `package_app.sh`, `compile_and_run.sh`, a bare `swift run`) behaves like CodexBar. Developers can opt a
/// build in or out for one launch with `TOKENBAR_FEATURES=1` or `0` in the environment.
enum TokenBarFeatures {
    static let infoKey = "TokenBarFeatures"
    static let environmentKey = "TOKENBAR_FEATURES"

    static let isEnabled: Bool = resolve(
        infoDictionary: Bundle.main.infoDictionary,
        environment: ProcessInfo.processInfo.environment)

    static func resolve(infoDictionary: [String: Any]?, environment: [String: String]) -> Bool {
        switch environment[self.environmentKey] {
        case "1": return true
        case "0": return false
        default: return (infoDictionary?[self.infoKey] as? Bool) == true
        }
    }
}

/// Whether the bundle names an update feed. Token Bar's packaging removes `SUFeedURL`, so without this check a
/// Developer ID–signed Token Bar would start Sparkle with nothing to check and report that the updater failed.
enum UpdateFeed {
    static func isConfigured(infoDictionary: [String: Any]?) -> Bool {
        guard let feed = (infoDictionary?["SUFeedURL"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
              let url = URL(string: feed), url.scheme != nil
        else { return false }
        return true
    }
}
