import Foundation

/// Token Bar: whether this process runs from a Token Bar bundle. `Scripts/package_tokenbar.sh` marks the bundles it
/// rebrands with `TokenBarFeatures` in Info.plist; developers can opt a build in or out for one launch with
/// `TOKENBAR_FEATURES=1` or `0` in the environment.
public enum TokenBarBuild {
    public static let infoKey = "TokenBarFeatures"
    public static let environmentKey = "TOKENBAR_FEATURES"

    public static let isTokenBar: Bool = resolve(
        infoDictionary: Bundle.main.infoDictionary,
        environment: ProcessInfo.processInfo.environment)

    public static func resolve(infoDictionary: [String: Any]?, environment: [String: String]) -> Bool {
        switch environment[self.environmentKey] {
        case "1": return true
        case "0": return false
        default: return (infoDictionary?[self.infoKey] as? Bool) == true
        }
    }
}

/// Token Bar: the web addresses the app shows. A Token Bar build sends people to the fork, so that nobody asks
/// CodexBar's author about a build they did not make; every other build keeps upstream's addresses.
public enum ProjectLinks {
    public static let upstreamRepository = "https://github.com/steipete/CodexBar"
    public static let tokenBarRepository = "https://github.com/meerkatmonster/TokenBar"
    public static let tokenBarIssues = tokenBarRepository + "/issues"

    public static func repository(isTokenBar: Bool = TokenBarBuild.isTokenBar) -> String {
        isTokenBar ? self.tokenBarRepository : self.upstreamRepository
    }

    /// A file on `main` of the repository this build came from, such as `docs/cli.md#install`.
    public static func documentation(_ path: String, isTokenBar: Bool = TokenBarBuild.isTokenBar) -> String {
        "\(self.repository(isTokenBar: isTokenBar))/blob/main/\(path)"
    }
}
