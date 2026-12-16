import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

/// The app-side glue Token Bar adds to CodexBar: which builds run its features, when Sparkle may start, and
/// which usage menu the Dock panel opens.
struct TokenBarAppGlueTests {
    // MARK: - Feature gate

    @Test
    func `only a bundle marked by the Token Bar packaging runs its features`() {
        #expect(TokenBarFeatures.resolve(infoDictionary: ["TokenBarFeatures": true], environment: [:]))
        #expect(!TokenBarFeatures.resolve(infoDictionary: ["TokenBarFeatures": false], environment: [:]))
        #expect(!TokenBarFeatures.resolve(infoDictionary: ["TokenBarFeatures": "YES"], environment: [:]))
        #expect(!TokenBarFeatures.resolve(
            infoDictionary: ["CFBundleIdentifier": "com.steipete.codexbar", "CFBundleName": "CodexBar"],
            environment: [:]))
        #expect(!TokenBarFeatures.resolve(infoDictionary: nil, environment: [:]))
    }

    @Test
    func `the environment opts a developer build in or out`() {
        #expect(TokenBarFeatures.resolve(infoDictionary: nil, environment: ["TOKENBAR_FEATURES": "1"]))
        #expect(!TokenBarFeatures.resolve(
            infoDictionary: ["TokenBarFeatures": true],
            environment: ["TOKENBAR_FEATURES": "0"]))
        #expect(TokenBarFeatures.resolve(
            infoDictionary: ["TokenBarFeatures": true],
            environment: ["TOKENBAR_FEATURES": "maybe"]))
    }

    // MARK: - Updater

    @Test
    func `sparkle needs a feed url in the bundle`() {
        #expect(UpdateFeed.isConfigured(infoDictionary: ["SUFeedURL": "https://example.com/appcast.xml"]))
        #expect(!UpdateFeed.isConfigured(infoDictionary: ["SUPublicEDKey": "c2FtcGxl"]))
        #expect(!UpdateFeed.isConfigured(infoDictionary: ["SUFeedURL": "  "]))
        #expect(!UpdateFeed.isConfigured(infoDictionary: ["SUFeedURL": "appcast.xml"]))
        #expect(!UpdateFeed.isConfigured(infoDictionary: nil))
    }

    // MARK: - Usage menu

    @Test
    func `the dock panel opens the menu used last while its icon is shown`() {
        #expect(StatusItemController.dockPanelMenuProvider(
            lastUsed: .claude,
            displayed: [.codex, .claude],
            fallback: nil) == .claude)
        #expect(StatusItemController.dockPanelMenuProvider(
            lastUsed: .gemini,
            displayed: [.codex, .claude],
            fallback: nil) == .codex)
    }

    @Test
    func `a provider fed only by iCloud is chosen over a codex icon that is not shown`() {
        // Upstream gives a fleet-backed provider its own icon and no fallback icon to Codex.
        #expect(StatusItemController.dockPanelMenuProvider(
            lastUsed: nil,
            displayed: [.claude],
            fallback: nil) == .claude)
    }

    @Test
    func `with nothing set up the panel opens the fallback menu`() {
        #expect(StatusItemController.dockPanelMenuProvider(lastUsed: nil, displayed: [], fallback: .codex) == .codex)
        #expect(StatusItemController.dockPanelMenuProvider(lastUsed: nil, displayed: [], fallback: nil) == nil)
    }

    @Test
    func `a click on a provider's row opens that provider's menu while it has an icon`() {
        #expect(StatusItemController.dockPanelMenuProvider(
            clicked: .claude,
            lastUsed: .codex,
            displayed: [.codex, .claude],
            fallback: nil) == .claude)
        // A row without an icon of its own falls back to the usual choice.
        #expect(StatusItemController.dockPanelMenuProvider(
            clicked: .gemini,
            lastUsed: .claude,
            displayed: [.codex, .claude],
            fallback: nil) == .claude)
        #expect(StatusItemController.dockPanelMenuProvider(
            clicked: nil,
            lastUsed: .codex,
            displayed: [.codex, .claude],
            fallback: nil) == .codex)
    }

    // MARK: - Brand

    @Test
    func `a packaged bundle reports its own name and anything else stays CodexBar`() {
        let app = URL(fileURLWithPath: "/Applications/Best Dock Energy.app")
        #expect(AppBrand.resolveName(bundleURL: app, infoDictionary: ["CFBundleDisplayName": "Best Dock Energy"]) ==
            "Best Dock Energy")
        #expect(AppBrand.resolveName(bundleURL: app, infoDictionary: ["CFBundleDisplayName": " "]) == "CodexBar")
        #expect(AppBrand.resolveName(
            bundleURL: URL(fileURLWithPath: "/tmp/.build/debug"),
            infoDictionary: ["CFBundleDisplayName": "Best Dock Energy"]) == "CodexBar")
    }
}
