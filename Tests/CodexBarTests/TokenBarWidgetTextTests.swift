import Foundation
import Testing
import TokenBarDock
@testable import CodexBar

/// The widget strip's and widget menu's words come from the app's tables through `DockWidgetText`. These tests read
/// the tables directly and never install a lookup, so other suites keep seeing English.
struct TokenBarWidgetTextTests {
    @Test
    func `the app's English table matches the widget text catalog`() {
        for (key, english) in DockWidgetText.catalog {
            #expect(L(key, language: "en") == english, "\(key)")
        }
    }

    @Test
    func `every language has every widget string with the same placeholders`() {
        func placeholders(_ text: String) -> [String] {
            let pattern = /%(?:\d\$)?[@d]/
            return text.matches(of: pattern).map { String($0.output) }.sorted()
        }
        for language in TokenBarAgentsTextTests.locales {
            for (key, english) in DockWidgetText.catalog {
                let text = L(key, language: language)
                #expect(!text.isEmpty && text != key, "\(language) \(key)")
                #expect(placeholders(text) == placeholders(english), "\(language) \(key): \(text)")
            }
        }
    }

    @Test
    func `the widget menu titles the capacity section as Settings does`() {
        for language in TokenBarAgentsTextTests.locales {
            #expect(
                L("dock_widget_menu_capacity", language: language) == L("dock_section_capacity", language: language),
                "\(language)")
        }
    }
}
