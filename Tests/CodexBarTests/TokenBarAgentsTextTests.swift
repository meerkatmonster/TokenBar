import Foundation
import Testing
import TokenBarDock
@testable import CodexBar

/// The Orca agents UI takes its words from the app's tables through `DockAgentsText`. These tests read the tables
/// directly and never install a lookup, so other suites keep seeing English.
struct TokenBarAgentsTextTests {
    static let locales = [
        "ar", "ca", "de", "es", "fa", "fr", "gl", "id", "it", "ja", "ko", "nl", "pl", "pt-BR", "ru", "sv", "th", "tr",
        "uk", "vi", "zh-Hans", "zh-Hant",
    ]

    @Test
    func `the app's English table matches the agents text catalog`() {
        for (key, english) in DockAgentsText.catalog {
            #expect(L(key, language: "en") == english, "\(key)")
        }
        let english = Locale(identifier: "en_US_POSIX")
        for (key, forms) in DockAgentsText.pluralCatalog {
            let format = L(key, language: "en")
            #expect(String(format: format, locale: english, arguments: [1]) == String(format: forms.one, 1), "\(key)")
            #expect(String(format: format, locale: english, arguments: [3]) == String(format: forms.other, 3), "\(key)")
        }
    }

    @Test
    func `every language has every agents string and picks plural forms by count`() {
        for language in Self.locales {
            for key in DockAgentsText.catalog.keys {
                #expect(!L(key, language: language).isEmpty, "\(language) \(key)")
            }
            let locale = Locale(identifier: language)
            for key in DockAgentsText.pluralCatalog.keys {
                let format = L(key, language: language)
                #expect(format != key, "\(language) \(key)")
                for count in [1, 2, 5, 21] {
                    let text = String(format: format, locale: locale, arguments: [count])
                    #expect(!text.contains("%"), "\(language) \(key) \(count): \(text)")
                }
            }
        }
        // Russian picks a different form for one, a few and many.
        let format = L("dock_agents_frozen_count", language: "ru")
        let ru = Locale(identifier: "ru")
        let forms = [1, 3, 5].map { String(format: format, locale: ru, arguments: [$0]) }
        #expect(Set(forms.map { $0.replacingOccurrences(of: "\\d", with: "", options: .regularExpression) }).count == 3)
    }
}
