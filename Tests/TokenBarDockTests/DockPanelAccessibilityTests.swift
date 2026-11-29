import AppKit
import Testing
@testable import TokenBarDock

@MainActor
struct DockPanelAccessibilityTests {
    private static func settle() async {
        for _ in 0..<5 {
            await Task.yield()
        }
    }

    @Test
    func `pressing the panel through accessibility runs the click after answering`() async {
        let view = DockPanelContentView(frame: CGRect(x: 0, y: 0, width: 128, height: 72))
        #expect(!view.accessibilityPerformPress())

        var clicks = 0
        view.onClick = { clicks += 1 }
        #expect(view.accessibilityPerformPress())
        // The click may open a menu that blocks, so it runs after the press has been answered.
        #expect(clicks == 0)
        await Self.settle()
        #expect(clicks == 1)
    }

    @Test
    func `the context menu can be opened without a right click`() async {
        let view = DockPanelContentView(frame: CGRect(x: 0, y: 0, width: 128, height: 72))
        #expect(!view.accessibilityPerformShowMenu())

        let menu = NSMenu(title: "Context")
        menu.addItem(withTitle: "Settings…", action: nil, keyEquivalent: "")
        var shown: [NSMenu] = []
        view.menuProvider = { menu }
        view.onShowMenu = { shown.append($0) }
        #expect(view.accessibilityPerformShowMenu())
        await Self.settle()
        #expect(shown.count == 1)
        #expect(shown.first === menu)
    }

    @Test
    func `the panel is a floating window that takes key only for a menu`() {
        let window = DockPanelWindow(
            contentRect: CGRect(x: 0, y: 0, width: 128, height: 72),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: true)
        #expect(window.accessibilitySubrole() == .floatingWindow)
        #expect(!window.canBecomeKey)
        #expect(!window.canBecomeMain)
        window.acceptsKeyForMenu = true
        #expect(window.canBecomeKey)
        #expect(!window.canBecomeMain)
    }
}
