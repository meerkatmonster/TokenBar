import AppKit
import Testing
@testable import TokenBarDock

@MainActor
struct DockAccessibilityNoticeTests {
    private static let sentence = "Best Dock Energy needs Accessibility permission to follow the Dock"

    @Test
    func `the usage panel's tooltip and value lead with the sentence only while untrusted`() {
        let view = DockUsageContentView(frame: CGRect(x: 0, y: 0, width: 256, height: 72))
        view.snapshot = DockPanelSnapshot(providers: [])
        let plain = view.contentDescription
        #expect(view.toolTip == plain)

        view.needsAccessibility = true
        #expect(view.toolTip == Self.sentence + "\n" + plain)
        #expect(view.accessibilityValue() as? String == Self.sentence + "\n" + plain)
        #expect(view.toolTipText(for: .usage).hasPrefix(Self.sentence + "\n"))

        view.needsAccessibility = false
        #expect(view.toolTip == plain)
        #expect(view.accessibilityValue() as? String == plain)
        #expect(!view.toolTipText(for: .usage).contains(Self.sentence))
    }

    @Test
    func `the widget strip's tooltip and value lead with the sentence only while untrusted`() {
        let view = DockWidgetsContentView(frame: CGRect(x: 0, y: 0, width: 256, height: 72))
        view.needsAccessibility = true
        // Even with no room for a widget there is something to say.
        #expect(view.toolTip == Self.sentence)
        #expect(view.accessibilityValue() as? String == Self.sentence)

        view.kinds = [.cpu]
        #expect(view.toolTip?.hasPrefix(Self.sentence + "\n") == true)
        #expect((view.accessibilityValue() as? String)?.hasPrefix(Self.sentence + "\n") == true)

        view.needsAccessibility = false
        #expect(view.toolTip?.contains(Self.sentence) == false)
        #expect((view.accessibilityValue() as? String)?.contains(Self.sentence) == false)
    }

    @Test
    func `a panel controller passes the state to its content`() {
        for content in [DockPanelContent.usage, .widgets] {
            let controller = DockPanelController(content: content)
            #expect(!controller.needsAccessibility)
            controller.needsAccessibility = true
            #expect(controller.needsAccessibility)
        }
    }

    @Test
    func `the menu offers to allow Accessibility only while untrusted`() throws {
        #expect(DockAccessibilityNotice.menuItems(needsAccessibility: false, open: {}).isEmpty)

        var opened = 0
        let items = DockAccessibilityNotice.menuItems(needsAccessibility: true) { opened += 1 }
        #expect(items.map(\.title) == ["Allow Accessibility…", ""])
        #expect(items.last?.isSeparatorItem == true)
        let item = try #require(items.first)
        let action = try #require(item.action)
        _ = (item.target as? NSObject)?.perform(action)
        #expect(opened == 1)
    }

    @Test
    func `settings open at the current address, then the older one`() {
        var tried: [String] = []
        #expect(DockAccessibilityNotice.openSettings { url in
            tried.append(url.absoluteString)
            return true
        })
        #expect(tried == [
            "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
        ])

        tried = []
        #expect(!DockAccessibilityNotice.openSettings { url in
            tried.append(url.absoluteString)
            return false
        })
        #expect(tried.last == "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        #expect(tried.count == 2)
    }
}
