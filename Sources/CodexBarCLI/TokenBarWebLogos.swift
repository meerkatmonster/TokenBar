import CodexBarCore
import Foundation

/// Provider ID → the official file for light and dark pages, for providers allowed to show one. Empty unless the icon
/// table carries the files, which only a Best Dock Energy package's does, so upstream's dashboard is unchanged.
enum TokenBarWebLogos {
    static func urls() -> [String: [String: String]] {
        var urls: [String: [String: String]] = [:]
        for provider in UsageProvider.allCases {
            guard let logo = TokenBarOfficialLogo.logo(for: provider),
                  CLIServeProviderIcons.base64ByResourceName[logo.onLight.name] != nil,
                  CLIServeProviderIcons.base64ByResourceName[logo.onDark.name] != nil
            else { continue }
            urls[provider.rawValue] = [
                "light": "/icons/\(logo.onLight.name).svg",
                "dark": "/icons/\(logo.onDark.name).svg",
            ]
        }
        return urls
    }

    static func json() -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        return (try? encoder.encode(self.urls())).flatMap { String(bytes: $0, encoding: .utf8) } ?? "{}"
    }
}
