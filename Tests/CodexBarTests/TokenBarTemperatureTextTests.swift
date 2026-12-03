import Foundation
import Testing
import TokenBarDock
@testable import CodexBar

/// The temperature history's words come from the app's tables through `DockTemperatureText`. These tests read the
/// tables directly and never install a lookup, so other suites keep seeing English.
struct TokenBarTemperatureTextTests {
    @Test
    func `the app's English table matches the temperature text catalog`() {
        for (key, english) in DockTemperatureText.catalog {
            #expect(L(key, language: "en") == english, "\(key)")
        }
    }

    @Test
    func `every language has every temperature string with the same placeholders`() {
        func placeholders(_ text: String) -> [String] {
            let pattern = /%(?:\d\$)?@/
            return text.matches(of: pattern).map { String($0.output) }.sorted()
        }
        for language in TokenBarAgentsTextTests.locales {
            for (key, english) in DockTemperatureText.catalog {
                let text = L(key, language: language)
                #expect(!text.isEmpty && text != key, "\(language) \(key)")
                #expect(placeholders(text) == placeholders(english), "\(language) \(key): \(text)")
            }
        }
    }
}
