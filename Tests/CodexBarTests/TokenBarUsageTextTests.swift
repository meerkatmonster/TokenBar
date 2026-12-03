import Testing
import TokenBarDock
@testable import CodexBar

/// The usage figures' words come from the app's tables, like the agents text.
struct TokenBarUsageTextTests {
    @Test
    func `the app's English table matches the usage catalog`() {
        for (key, english) in DockUsageText.catalog {
            #expect(L(key, language: "en") == english, "\(key)")
        }
    }

    @Test
    func `every language translates the usage words and keeps their placeholders`() {
        for language in TokenBarAgentsTextTests.locales {
            for (key, english) in DockUsageText.catalog {
                let text = L(key, language: language)
                #expect(!text.isEmpty && text != key && text != english, "\(language) \(key)")
                for placeholder in ["%@", "%1$@", "%2$@"] {
                    #expect(text.contains(placeholder) == english.contains(placeholder), "\(language) \(key)")
                }
            }
        }
    }
}
