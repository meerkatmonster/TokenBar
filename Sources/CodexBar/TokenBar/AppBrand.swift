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
