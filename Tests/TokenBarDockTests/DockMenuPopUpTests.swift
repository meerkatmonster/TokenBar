import AppKit
import Testing
@testable import TokenBarDock

struct DockMenuPopUpTests {
    private static func result(
        shown: Bool = true,
        choseItem: Bool = false,
        inputEvents: Int = 0,
        itemChanges: Int = 18) -> DockMenuPopUpResult
    {
        DockMenuPopUpResult(
            shown: shown,
            choseItem: choseItem,
            inputEvents: inputEvents,
            itemChanges: itemChanges,
            duration: 0.42)
    }

    @Test
    func `a menu rebuilt while open that closes with no input was closed by the rebuild`() {
        #expect(Self.result().closedByRebuild(trackingCancelledByApp: false))
    }

    @Test
    func `anything the user did or a deliberate close rules out a reopen`() {
        #expect(!Self.result(choseItem: true).closedByRebuild(trackingCancelledByApp: false))
        #expect(!Self.result(inputEvents: 1).closedByRebuild(trackingCancelledByApp: false))
        #expect(!Self.result().closedByRebuild(trackingCancelledByApp: true))
    }

    @Test
    func `a menu that was not rebuilt or not shown is never reopened`() {
        #expect(!Self.result(itemChanges: 0).closedByRebuild(trackingCancelledByApp: false))
        #expect(!DockMenuPopUpResult.notShown.closedByRebuild(trackingCancelledByApp: false))
        #expect(!Self.result(shown: false).closedByRebuild(trackingCancelledByApp: false))
    }

    @Test
    func `input counters add up every dismissing event type and survive wraparound`() {
        var counts: [CGEventType: UInt32] = [.leftMouseDown: 10, .rightMouseDown: 2, .otherMouseDown: 0, .keyDown: .max]
        let before = DockInputCounters.current { counts[$0] ?? 0 }
        #expect(before.values.count == DockInputCounters.eventTypes.count)
        #expect(DockInputCounters.current { counts[$0] ?? 0 }.events(since: before) == 0)

        counts[.leftMouseDown] = 11
        counts[.keyDown] = 1 // wrapped from UInt32.max: two key presses
        #expect(DockInputCounters.current { counts[$0] ?? 0 }.events(since: before) == 3)
    }

    @Test
    func `mouse moves and scrolling are not counted as dismissing input`() {
        #expect(!DockInputCounters.eventTypes.contains(.mouseMoved))
        #expect(!DockInputCounters.eventTypes.contains(.scrollWheel))
    }

    @MainActor
    @Test
    func `the item change counter sees in-place rebuilds of its menu only`() {
        let menu = NSMenu()
        for index in 0..<3 {
            menu.addItem(withTitle: "Row \(index)", action: nil, keyEquivalent: "")
        }
        let submenu = NSMenu()
        menu.items[0].submenu = submenu
        let center = NotificationCenter.default
        let counter = DockMenuItemChangeCounter(menu: menu, center: center)

        menu.items[1].title = "Renamed" // a change, not a rebuild
        submenu.addItem(withTitle: "Nested", action: nil, keyEquivalent: "")
        #expect(counter.finish() == 0)

        let rebuilt = DockMenuItemChangeCounter(menu: menu, center: center)
        menu.removeAllItems()
        menu.addItem(withTitle: "New", action: nil, keyEquivalent: "")
        menu.removeItem(at: 0)
        #expect(rebuilt.finish() == 3)

        menu.addItem(withTitle: "After", action: nil, keyEquivalent: "")
        #expect(rebuilt.finish() == 3)
    }

    @Test
    func `stack lines are reduced to their symbol names`() {
        let stack = [
            "0   TokenBarDock   0x0000000100001000 closure #1 in Coordinator.popUp() + 12",
            "1   CodexBar       0x0000000100002000 $s8CodexBar14StatusItemMenuC14cancelTrackingyyF + 40",
            "2   CodexBar       0x0000000100003000 $s8CodexBar20StatusItemControllerC4quityyF + 88",
            "3   AppKit         0x0000000100004000 -[NSApplication sendAction:to:from:] + 460",
            "4   AppKit         0x0000000100005000 -[NSMenu performActionForItemAtIndex:] + 20",
        ]
        #expect(DockClickTrace.symbolName(fromStackLine: stack[3]) == "-[NSApplication sendAction:to:from:]")
        #expect(DockClickTrace.callers(skipping: 2, count: 2, stack: stack)
            == "$s8CodexBar20StatusItemControllerC4quityyF < -[NSApplication sendAction:to:from:]")
        #expect(DockClickTrace.symbolName(fromStackLine: "garbled") == "garbled")
    }
}
