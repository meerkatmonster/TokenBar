import AppKit
import ApplicationServices

// Verification tool for Token Bar's Dock panels. Run it through Scripts/tokenbar_verify.sh.
//
// The panels are borderless, non-activating windows: they are absent from the accessibility tree,
// and events posted straight to the process never reach them. The only way to exercise them is a
// real (HID-level) click, so `click` and `context-menu` move the pointer for a fraction of a second
// and put it back. They need Accessibility access for the terminal that runs them.
//
//   dock                         Print where the Dock is and whether it is on screen
//   windows                      List Token Bar's on-screen windows
//   dialogs                      List pending system prompts (Keychain, permissions)
//   wait-visible [seconds]       Wait until both panels can be seen (default 120); exit 2 if not
//   capture <out.png>            Screenshot the Dock strip with the panels
//   click <usage|widgets> [out.png]
//                                Click a panel, report whether a menu opened, screenshot it, dismiss it
//   context-menu <usage|widgets> <item prefix>
//                                Right-click a panel and choose the item starting with that text
//
// Exit codes: 0 success, 1 Token Bar not running, 2 panel not on screen, 3 expected menu did not open.

let bundleIdentifier = "dev.tokenbar.TokenBar"
let panelTitles = ["usage": "Token Bar Usage", "widgets": "Token Bar Widgets"]
/// Window layer AppKit gives pop-up menus.
let menuLayer = 101

struct WindowInfo {
    var name: String
    var owner: String
    var ownerPID: pid_t
    var bounds: CGRect
    var layer: Int
    var number: Int
}

func onScreenWindows() -> [WindowInfo] {
    guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
        return []
    }
    return list.map { window in
        let bounds = window[kCGWindowBounds as String] as? [String: CGFloat] ?? [:]
        return WindowInfo(
            name: window[kCGWindowName as String] as? String ?? "",
            owner: window[kCGWindowOwnerName as String] as? String ?? "",
            ownerPID: window[kCGWindowOwnerPID as String] as? pid_t ?? 0,
            bounds: CGRect(
                x: bounds["X"] ?? 0, y: bounds["Y"] ?? 0, width: bounds["Width"] ?? 0, height: bounds["Height"] ?? 0),
            layer: window[kCGWindowLayer as String] as? Int ?? 0,
            number: window[kCGWindowNumber as String] as? Int ?? 0)
    }
}

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func tokenBarPID() -> pid_t {
    guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleIdentifier })
    else { fail("Token Bar is not running", code: 1) }
    return app.processIdentifier
}

func tokenBarWindows() -> [WindowInfo] {
    let pid = tokenBarPID()
    return onScreenWindows().filter { $0.ownerPID == pid }
}

func panel(_ key: String) -> WindowInfo {
    guard let title = panelTitles[key] else { fail("Unknown panel '\(key)'; use usage or widgets", code: 64) }
    guard let window = tokenBarWindows().first(where: { $0.name == title }) else {
        fail("The \(key) panel is not on screen (full-screen Space, locked screen, or switched off)", code: 2)
    }
    return window
}

func openMenus() -> [WindowInfo] {
    tokenBarWindows().filter { $0.layer == menuLayer }
}

func screenshot(_ rect: CGRect, to path: String) {
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    task.arguments = [
        "-x", "-R", "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))", path,
    ]
    try? task.run()
    task.waitUntilExit()
}

let eventSource = CGEventSource(stateID: .hidSystemState)

/// Clicks at a point with real events, then returns the pointer to where the user had it.
func click(at point: CGPoint, right: Bool) {
    let original = CGEvent(source: nil)?.location ?? point
    let (down, up, button): (CGEventType, CGEventType, CGMouseButton) = right
        ? (.rightMouseDown, .rightMouseUp, .right)
        : (.leftMouseDown, .leftMouseUp, .left)
    CGEvent(mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: .left)?
        .post(tap: .cghidEventTap)
    usleep(40000)
    CGEvent(mouseEventSource: eventSource, mouseType: down, mouseCursorPosition: point, mouseButton: button)?
        .post(tap: .cghidEventTap)
    usleep(50000)
    CGEvent(mouseEventSource: eventSource, mouseType: up, mouseCursorPosition: point, mouseButton: button)?
        .post(tap: .cghidEventTap)
    usleep(60000)
    CGWarpMouseCursorPosition(original)
}

func pressKey(_ code: CGKeyCode) {
    for isDown in [true, false] {
        CGEvent(keyboardEventSource: eventSource, virtualKey: code, keyDown: isDown)?.post(tap: .cghidEventTap)
        usleep(45000)
    }
}

/// ANSI key codes for the letters used to type-select a menu item.
let keyCodes: [Character: CGKeyCode] = [
    "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7, "c": 8, "v": 9, "b": 11, "q": 12, "w": 13,
    "e": 14, "r": 15, "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37, "j": 38, "k": 40, "n": 45,
    "m": 46, " ": 49,
]
let returnKey: CGKeyCode = 36
let escapeKey: CGKeyCode = 53

func dockFrame() -> CGRect? {
    guard AXIsProcessTrusted(),
          let dock = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.dock").first
    else { return nil }
    let application = AXUIElementCreateApplication(dock.processIdentifier)
    var children: CFTypeRef?
    guard AXUIElementCopyAttributeValue(application, kAXChildrenAttribute as CFString, &children) == .success,
          let elements = children as? [AXUIElement]
    else { return nil }
    for element in elements {
        var role: CFTypeRef?
        var position: CFTypeRef?
        var size: CFTypeRef?
        AXUIElementCopyAttributeValue(element, kAXRoleAttribute as CFString, &role)
        guard (role as? String) == (kAXListRole as String),
              AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success
        else { continue }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        // Both attributes are AXValues by contract.
        AXValueGetValue(position as! AXValue, .cgPoint, &origin)
        AXValueGetValue(size as! AXValue, .cgSize, &extent)
        return CGRect(origin: origin, size: extent)
    }
    return nil
}

let mainDisplay = CGDisplayBounds(CGMainDisplayID())
let arguments = Array(CommandLine.arguments.dropFirst())

switch arguments.first {
case "dock":
    print("accessibilityTrusted=\(AXIsProcessTrusted())")
    if let frame = dockFrame() {
        // A hidden Dock (auto-hide, full-screen Space) reports a frame slid off the screen edge.
        let isVisible = mainDisplay.intersects(frame)
        print("dockFrame=\(frame) visible=\(isVisible)")
    } else {
        print("dockFrame=unknown")
    }

case "windows":
    for window in tokenBarWindows() {
        print("layer=\(window.layer) name=\"\(window.name)\" bounds=\(window.bounds)")
    }

case "dialogs":
    let agents = ["SecurityAgent", "UserNotificationCenter", "coreautha", "CoreServicesUIAgent"]
    for window in onScreenWindows() where agents.contains(window.owner) {
        print("dialog owner=\(window.owner) size=\(Int(window.bounds.width))x\(Int(window.bounds.height))")
    }

case "wait-visible":
    let timeout = arguments.dropFirst().first.flatMap(Double.init) ?? 120
    let deadline = Date().addingTimeInterval(timeout)
    let titles = Set(panelTitles.values)
    while Date() < deadline {
        if Set(tokenBarWindows().map(\.name)).intersection(titles).count == titles.count {
            print("panels visible")
            exit(0)
        }
        sleep(3)
    }
    fail("Panels did not become visible within \(Int(timeout))s", code: 2)

case "capture":
    guard arguments.count >= 2 else { fail("usage: capture <out.png>", code: 64) }
    let stripHeight: CGFloat = 110
    screenshot(
        CGRect(x: mainDisplay.minX, y: mainDisplay.maxY - stripHeight, width: mainDisplay.width, height: stripHeight),
        to: arguments[1])
    print("captured \(arguments[1])")

case "click":
    guard arguments.count >= 2 else { fail("usage: click <usage|widgets> [out.png]", code: 64) }
    let target = panel(arguments[1])
    click(at: CGPoint(x: target.bounds.midX, y: target.bounds.midY), right: false)
    usleep(1_500_000)
    let menus = openMenus()
    print("menusOpened=\(menus.count)")
    for menu in menus {
        print("  menuBounds=\(menu.bounds)")
    }
    if arguments.count >= 3, let tallest = menus.max(by: { $0.bounds.height < $1.bounds.height }) {
        let region = tallest.bounds.union(target.bounds).intersection(mainDisplay)
        screenshot(region, to: arguments[2])
        print("captured \(arguments[2])")
    }
    pressKey(escapeKey)
    usleep(700_000)
    print("menusAfterEscape=\(openMenus().count)")
    exit(menus.isEmpty ? 3 : 0)

case "context-menu":
    guard arguments.count >= 3 else { fail("usage: context-menu <usage|widgets> <item prefix>", code: 64) }
    let target = panel(arguments[1])
    click(at: CGPoint(x: target.bounds.midX, y: target.bounds.midY), right: true)
    usleep(900_000)
    guard !openMenus().isEmpty else { fail("The context menu did not open", code: 3) }
    // Menus select the first item whose title starts with what is typed.
    for character in arguments[2].lowercased() {
        guard let code = keyCodes[character] else { continue }
        pressKey(code)
        usleep(80000)
    }
    pressKey(returnKey)
    usleep(2_000_000)
    print("chose item starting with \"\(arguments[2])\"")
    for window in tokenBarWindows() where window.layer == 0 {
        print("window number=\(window.number) name=\"\(window.name)\" bounds=\(window.bounds)")
    }

default:
    fail("usage: tokenbar_verify <dock|windows|dialogs|wait-visible|capture|click|context-menu> …", code: 64)
}
