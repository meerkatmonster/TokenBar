import AppKit
import CodexBarCore
import Testing
@testable import CodexBar

struct TokenBarProviderIconTests {
    @Test
    func `initials use whole characters and ignore punctuation`() {
        #expect(TokenBarMonogram.initials("Claude") == "CL")
        #expect(TokenBarMonogram.initials("OpenAI API") == "OA")
        #expect(TokenBarMonogram.initials(" v0 ") == "V0")
        #expect(TokenBarMonogram.initials("字") == "字")
        #expect(TokenBarMonogram.initials("...") == "?")
    }

    #if DEBUG
    @Test
    @MainActor
    func `Token Bar always returns template monograms without replacing upstream artwork`() throws {
        let upstream = try TokenBarBuild.withOverrideForTesting(false) {
            try #require(ProviderBrandIcon.image(for: .codex, style: .brand))
        }
        #expect(!upstream.isTemplate)
        TokenBarBuild.withOverrideForTesting(true) {
            for provider in UsageProvider.allCases {
                let name = ProviderDescriptorRegistry.descriptor(for: provider).metadata.displayName
                let expected = TokenBarProviderIcon.image(name)
                #expect(expected.isTemplate)
                #expect(ProviderBrandIcon.image(for: provider) === expected)
                #expect(ProviderBrandIcon.image(for: provider, style: .brand) === expected)
            }
        }
        TokenBarBuild.withOverrideForTesting(false) {
            #expect(ProviderBrandIcon.image(for: .codex, style: .brand) === upstream)
        }
    }
    #endif
}
