import Testing
import TokenBarDock
@testable import CodexBar

/// The panels' missing-permission words come from the app's tables, like the agents text.
struct TokenBarAccessibilityTextTests {
    @Test
    func `the app's English table matches the notice catalog`() {
        for (key, english) in DockAccessibilityNotice.catalog {
            #expect(L(key, language: "en") == english, "\(key)")
        }
    }

    @Test
    func `every language translates the notice`() {
        for language in TokenBarAgentsTextTests.locales {
            for (key, english) in DockAccessibilityNotice.catalog {
                let text = L(key, language: language)
                #expect(!text.isEmpty && text != key && text != english, "\(language) \(key)")
            }
        }
    }
}
