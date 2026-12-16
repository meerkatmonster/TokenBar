import CodexBarCore
import Foundation

/// Compiled instead of the generated artwork table in a Token Bar package.
enum CLIServeProviderIcons {
    static let base64ByResourceName: [String: String] = {
        var icons: [String: String] = [:]
        for provider in UsageProvider.allCases {
            let descriptor = ProviderDescriptorRegistry.descriptor(for: provider)
            let letters = TokenBarMonogram.initials(descriptor.metadata.displayName)
            let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32">
            <rect x="1" y="1" width="30" height="30" rx="8" fill="none" stroke="black" stroke-width="2"/>
            <text x="16" y="21" text-anchor="middle" font-family="sans-serif" font-size="14"
                  font-weight="bold">\(letters)</text></svg>
            """
            icons[provider.rawValue] = Data(svg.utf8).base64EncodedString()
        }
        // The official files, unmodified; TokenBarWebLogos points the providers allowed to use them at these.
        icons.merge(TokenBarOfficialLogoData.base64ByFileName) { monogram, _ in monogram }
        return icons
    }()
}
