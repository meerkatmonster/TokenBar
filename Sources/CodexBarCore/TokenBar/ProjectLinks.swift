import Foundation

/// Best Dock Energy (Token Bar during development): the web addresses the app shows. Such a build sends people to the fork, so that nobody asks
/// CodexBar's author about a build they did not make; every other build keeps upstream's addresses.
public enum ProjectLinks {
    public static let upstreamRepository = "https://github.com/steipete/CodexBar"
    public static let tokenBarRepository = "https://github.com/meerkatmonster/best-dock-energy"
    public static let tokenBarIssues = tokenBarRepository + "/issues"
    /// The MIT licence and the privacy statement, as published on the fork's `main`.
    public static let tokenBarLicense = tokenBarRepository + "/blob/main/LICENSE"
    public static let tokenBarPrivacy = tokenBarRepository + "/blob/main/PRIVACY.md"

    public static func repository(isTokenBar: Bool = TokenBarBuild.isTokenBar) -> String {
        isTokenBar ? self.tokenBarRepository : self.upstreamRepository
    }

    /// A file on `main` of the repository this build came from, such as `docs/cli.md#install`.
    public static func documentation(_ path: String, isTokenBar: Bool = TokenBarBuild.isTokenBar) -> String {
        "\(self.repository(isTokenBar: isTokenBar))/blob/main/\(path)"
    }
}
