import Foundation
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
    func `the app's English plurals match the usage catalog, and every language picks forms by count`() {
        let english = Locale(identifier: "en_US_POSIX")
        for (key, forms) in DockUsageText.pluralCatalog {
            let format = L(key, language: "en")
            #expect(String(format: format, locale: english, arguments: [1]) == String(format: forms.one, 1), "\(key)")
            #expect(String(format: format, locale: english, arguments: [3]) == String(format: forms.other, 3), "\(key)")
            for language in TokenBarAgentsTextTests.locales {
                let format = L(key, language: language)
                #expect(format != key, "\(language) \(key)")
                for count in [1, 2, 5, 21] {
                    let text = String(format: format, locale: Locale(identifier: language), arguments: [count])
                    #expect(!text.contains("%"), "\(language) \(key) \(count): \(text)")
                }
            }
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
