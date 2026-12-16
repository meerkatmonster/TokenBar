import AppKit
import ApplicationServices

// Verification tool for Best Dock Energy's Dock panels. Run it through Scripts/tokenbar_verify.sh.
//
// The panels are borderless, non-activating windows. Accessibility lists each one as a window holding a
// labelled button with the panel's readout as its value, but the button has no press action, and events
// posted straight to the process never reach the panels. The only way to exercise them is a real
// (HID-level) click, so `click` and `context-menu` move the pointer for a fraction of a second and put it
// back. They need Accessibility access for the terminal that runs them; `capture` and `click … out.png`
// need Screen Recording access.
//
// The tool looks for the app by bundle identifier: io.github.meerkatmonster.BestDockEnergy, or TOKENBAR_BUNDLE_ID when a
// build was packaged with another one.
//
//   dock                         Print where the Dock is and whether it is on screen
//   windows                      List Best Dock Energy's on-screen windows
//   dialogs                      List pending system prompts (Keychain, permissions)
//   wait-visible [seconds] [usage|widgets]
//                                Wait until the panels (default both) are listed on screen, on a display and
//                                uncovered at their center (default 120 s); print each panel's state; exit 2
//                                if one never is
//   capture <out.png> [usage|widgets]
//                                Screenshot the Dock and panels on the chosen panel's display (default usage)
//   click <usage|widgets> [out.png] [--timeout seconds]
//                                Time a new menu opening, optionally screenshot it, then dismiss it and
//                                check no rebuilt menu took its place
//   context-menu <usage|widgets> <item prefix> [--timeout seconds]
//                                Right-click and invoke the uniquely matching enabled Accessibility item
//
// Menu timeout defaults to 6 seconds. Clicks require the original panel to be the topmost window at its center.
// Exit codes: 0 success, 1 app not running, 2 panel hidden, 3 menu timeout, 4 unsafe click target,
// 5 screenshot failure, 6 permission unavailable or system prompt visible, 7 menu or item unverified,
// 64 invalid arguments.

let bundleIdentifier = ProcessInfo.processInfo.environment["TOKENBAR_BUNDLE_ID"].flatMap { $0.isEmpty ? nil : $0 }
    ?? "io.github.meerkatmonster.BestDockEnergy"
let panelTitles = ["usage": "Best Dock Energy Usage", "widgets": "Best Dock Energy Widgets"]
/// Window layer AppKit gives pop-up menus.
let menuLayer = 101
let promptOwners = ["SecurityAgent", "UserNotificationCenter", "coreautha", "CoreServicesUIAgent"]

struct WindowInfo {
    var name: String
    var owner: String
    var ownerPID: pid_t
    var bounds: CGRect
    var layer: Int
    var number: Int
    var alpha: CGFloat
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
            number: window[kCGWindowNumber as String] as? Int ?? 0,
            alpha: window[kCGWindowAlpha as String] as? CGFloat ?? 1)
    }
}

func reportError(_ message: String) {
    FileHandle.standardError.write(Data((message + "\n").utf8))
}

/// Where to put the pointer back after a click, and when: a click needs the pointer in place briefly, but
/// observing the menu starts right away.
var pendingPointerRestore: (point: CGPoint, notBefore: TimeInterval)?
let pointerRestoreDelay: TimeInterval = 0.06

func restorePointer(waiting: Bool) {
    guard let pending = pendingPointerRestore else { return }
    let remaining = pending.notBefore - ProcessInfo.processInfo.systemUptime
    guard remaining <= 0 || waiting else { return }
    if remaining > 0 { Thread.sleep(forTimeInterval: remaining) }
    CGWarpMouseCursorPosition(pending.point)
    pendingPointerRestore = nil
}

func fail(_ message: String, code: Int32) -> Never {
    restorePointer(waiting: true)
    reportError(message)
    exit(code)
}

func tokenBarPID() -> pid_t {
    guard let app = NSWorkspace.shared.runningApplications.first(where: { $0.bundleIdentifier == bundleIdentifier })
    else { fail("Best Dock Energy (\(bundleIdentifier)) is not running", code: 1) }
    return app.processIdentifier
}

func tokenBarWindows() -> [WindowInfo] {
    let pid = tokenBarPID()
    return onScreenWindows().filter { $0.ownerPID == pid }
}

func panel(_ key: String) -> WindowInfo {
    guard let title = panelTitles[key] else { fail("Unknown panel '\(key)'; use usage or widgets", code: 64) }
    guard let window = tokenBarWindows().first(where: { $0.name == title && $0.alpha > 0 }) else {
        fail("The \(key) panel is not on screen (full-screen Space, locked screen, or switched off)", code: 2)
    }
    return window
}

func activeDisplays() -> [CGRect] {
    var count: UInt32 = 0
    guard CGGetActiveDisplayList(0, nil, &count) == .success else { return [] }
    var ids = [CGDirectDisplayID](repeating: 0, count: Int(count))
    guard CGGetActiveDisplayList(count, &ids, &count) == .success else { return [] }
    return ids.prefix(Int(count)).map(CGDisplayBounds)
}

func displayForPanel(_ panel: WindowInfo) -> CGRect? {
    activeDisplays().first { $0.contains(panel.bounds.center) }
}

func screenshot(_ rect: CGRect, to path: String) -> String? {
    guard CGPreflightScreenCaptureAccess() else { return "Screen Recording access is unavailable" }
    guard !rect.isEmpty, !rect.isNull else { return "Screenshot region is outside the panel's display" }
    let region = rect.integral
    let task = Process()
    task.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
    let coordinates = "\(Int(region.minX)),\(Int(region.minY)),\(Int(region.width)),\(Int(region.height))"
    let output = URL(fileURLWithPath: path).path
    task.arguments = ["-x", "-R", coordinates, output]
    let errors = Pipe()
    task.standardError = errors
    do {
        try task.run()
    } catch {
        return "Could not launch screencapture: \(error.localizedDescription)"
    }
    let diagnostic = String(decoding: errors.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)
    task.waitUntilExit()
    // screencapture can report a write failure on stderr and still exit with status zero.
    guard task.terminationReason == .exit, task.terminationStatus == 0, diagnostic.isEmpty,
          FileManager.default.isReadableFile(atPath: output) else {
        let details = diagnostic.isEmpty ? "" : ": \(diagnostic)"
        return "screencapture failed for \(path) (status \(task.terminationStatus))\(details)"
    }
    return nil
}

let eventSource = CGEventSource(stateID: .hidSystemState)

func checkForPrompts(in windows: [WindowInfo]) {
    if let prompt = windows.first(where: { $0.alpha > 0 && promptOwners.contains($0.owner) }) {
        fail("System prompt from \(prompt.owner) is visible", code: 6)
    }
}

/// Core Graphics lists windows front to back. Include any visible covering window, regardless of owner.
func topWindow(at point: CGPoint, in windows: [WindowInfo]) -> WindowInfo? {
    windows.first { $0.alpha > 0 && $0.bounds.contains(point) }
}

func menuWindows(in windows: [WindowInfo]) -> [WindowInfo] {
    windows.filter { $0.layer == menuLayer && $0.number > 0 && $0.alpha > 0 && !$0.bounds.isEmpty }
}

/// Validates the exact window immediately before posting the click and records the pre-click menu IDs.
func click(_ target: WindowInfo, right: Bool) -> (started: TimeInterval, existingMenus: Set<Int>, display: CGRect) {
    guard AXIsProcessTrusted(), CGPreflightPostEventAccess() else {
        fail("Accessibility access for posting events is unavailable", code: 6)
    }
    let point = target.bounds.center
    guard let original = CGEvent(source: nil)?.location else {
        fail("Cannot determine the pointer's original location", code: 6)
    }
    let (down, up, button): (CGEventType, CGEventType, CGMouseButton) = right
        ? (.rightMouseDown, .rightMouseUp, .right)
        : (.leftMouseDown, .leftMouseUp, .left)
    guard let moveEvent = CGEvent(
        mouseEventSource: eventSource, mouseType: .mouseMoved, mouseCursorPosition: point, mouseButton: button),
        let downEvent = CGEvent(
            mouseEventSource: eventSource, mouseType: down, mouseCursorPosition: point, mouseButton: button),
        let upEvent = CGEvent(
            mouseEventSource: eventSource, mouseType: up, mouseCursorPosition: point, mouseButton: button)
    else { fail("Could not create mouse events", code: 6) }

    guard let display = displayForPanel(target), target.number > 0 else {
        fail("Cannot click: the target has no valid window ID or its center is outside the active displays", code: 4)
    }
    let windows = onScreenWindows()
    checkForPrompts(in: windows)
    let existingMenus = Set(menuWindows(in: windows).filter { $0.ownerPID == target.ownerPID }.map(\.number))
    guard let top = topWindow(at: point, in: windows),
          top.ownerPID == target.ownerPID, top.number == target.number, top.name == target.name
    else {
        fail("Cannot click: the original \(target.name) window is not topmost at its center", code: 4)
    }

    moveEvent.post(tap: .cghidEventTap)
    downEvent.post(tap: .cghidEventTap)
    let started = ProcessInfo.processInfo.systemUptime
    upEvent.post(tap: .cghidEventTap)
    // Observation starts now; the pointer goes back once the click has had time to land.
    pendingPointerRestore = (original, started + pointerRestoreDelay)
    return (started, existingMenus, display)
}

func waitForNewMenus(
    after click: (started: TimeInterval, existingMenus: Set<Int>, display: CGRect), pid: pid_t, timeout: Double)
    -> [WindowInfo]
{
    let deadline = click.started + timeout
    while true {
        let windows = onScreenWindows()
        let elapsed = ProcessInfo.processInfo.systemUptime - click.started
        restorePointer(waiting: false)
        checkForPrompts(in: windows)
        guard elapsed <= timeout else { break }
        let menus = menuWindows(in: windows).filter {
            $0.ownerPID == pid && !click.existingMenus.contains($0.number) && click.display.intersects($0.bounds)
        }
        if !menus.isEmpty {
            restorePointer(waiting: true)
            print("menusOpened=\(menus.count) timeToOpenMs=\(Int((elapsed * 1000).rounded()))")
            return menus
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { break }
        // Poll tightly at first so a menu that opens and closes quickly is still seen.
        Thread.sleep(forTimeInterval: min(elapsed < 0.25 ? 0.01 : 0.05, remaining))
    }
    print("menusOpened=0")
    fail("No new Best Dock Energy menu appeared within \(timeout)s", code: 3)
}

/// Only a menu from this click may receive input. A newer menu from another action takes precedence.
func isCurrentMenu(_ menu: WindowInfo, in windows: [WindowInfo]) -> Bool {
    guard let front = menuWindows(in: windows).first,
          front.number == menu.number, front.ownerPID == menu.ownerPID else { return false }
    return topWindow(at: front.bounds.center, in: windows)?.number == front.number
}

/// Sends Escape to the clicked menu and waits until it is gone. Best Dock Energy can rebuild an open usage menu and show it
/// again, so the menu only counts as dismissed when no menu that was not open before the click appears in its
/// place for a short while afterwards.
func dismiss(_ menu: WindowInfo, existingMenus: Set<Int>) {
    let escapeKey: CGKeyCode = 53
    guard let down = CGEvent(keyboardEventSource: eventSource, virtualKey: escapeKey, keyDown: true),
          let up = CGEvent(keyboardEventSource: eventSource, virtualKey: escapeKey, keyDown: false)
    else { fail("Could not create Escape key events", code: 6) }
    let windows = onScreenWindows()
    checkForPrompts(in: windows)
    guard isCurrentMenu(menu, in: windows) else { fail("Cannot verify the clicked menu for Escape", code: 7) }
    down.post(tap: .cghidEventTap)
    up.post(tap: .cghidEventTap)
    let deadline = ProcessInfo.processInfo.systemUptime + 0.5
    let settleTime: TimeInterval = 0.4
    var closedAt: TimeInterval?
    while true {
        let windows = onScreenWindows()
        checkForPrompts(in: windows)
        let now = ProcessInfo.processInfo.systemUptime
        let remaining = menuWindows(in: windows).filter { $0.ownerPID == menu.ownerPID }
        let replacement = remaining.first { !existingMenus.contains($0.number) && $0.number != menu.number }
        if let replacement {
            fail("A new Best Dock Energy menu (window \(replacement.number)) opened after Escape", code: 7)
        }
        if remaining.contains(where: { $0.number == menu.number }) {
            guard now < deadline else { fail("The clicked menu is still open after Escape", code: 7) }
        } else if let closedAt {
            if now - closedAt >= settleTime {
                print("menusAfterEscape=\(remaining.count)")
                return
            }
        } else {
            closedAt = now
        }
        usleep(25000)
    }
}

func accessibilityAttribute(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, name as CFString, &value) == .success else { return nil }
    return value
}

func accessibilityMenu(for window: WindowInfo) -> AXUIElement? {
    var hit: AXUIElement?
    let point = window.bounds.center
    guard AXUIElementCopyElementAtPosition(AXUIElementCreateSystemWide(), Float(point.x), Float(point.y), &hit)
        == .success else { return nil }
    // The center can hit a menu item or one of its children. Walk up to its containing menu.
    for _ in 0..<8 {
        guard let element = hit else { return nil }
        var pid: pid_t = 0
        guard AXUIElementGetPid(element, &pid) == .success, pid == window.ownerPID else { return nil }
        if accessibilityAttribute(element, kAXRoleAttribute) as? String == kAXMenuRole { return element }
        guard let parent = accessibilityAttribute(element, kAXParentAttribute),
              CFGetTypeID(parent) == AXUIElementGetTypeID() else { return nil }
        hit = (parent as! AXUIElement)
    }
    return nil
}

func verifiedMenuItem(startingWith prefix: String, in menu: WindowInfo) -> AXUIElement {
    let initialWindows = onScreenWindows()
    checkForPrompts(in: initialWindows)
    guard isCurrentMenu(menu, in: initialWindows),
          let accessibilityMenu = accessibilityMenu(for: menu),
          let children = accessibilityAttribute(accessibilityMenu, kAXChildrenAttribute) as? [AXUIElement]
    else { fail("Cannot verify the clicked context menu through Accessibility", code: 7) }

    let items = children.filter { item in
        guard accessibilityAttribute(item, kAXRoleAttribute) as? String == kAXMenuItemRole,
              let title = accessibilityAttribute(item, kAXTitleAttribute) as? String else { return false }
        return title.range(of: prefix, options: [.anchored, .caseInsensitive]) != nil
    }
    guard items.count == 1, let item = items.first,
          accessibilityAttribute(item, kAXEnabledAttribute) as? Bool == true else {
        fail("Expected one enabled context menu item starting with \"\(prefix)\"", code: 7)
    }
    var actions: CFArray?
    guard AXUIElementCopyActionNames(item, &actions) == .success,
          (actions as? [String])?.contains(kAXPressAction) == true else {
        fail("The matched item does not expose an Accessibility press action", code: 7)
    }
    return item
}

func invokeItem(startingWith prefix: String, in menu: WindowInfo) {
    let item = verifiedMenuItem(startingWith: prefix, in: menu)
    let windows = onScreenWindows()
    checkForPrompts(in: windows)
    guard isCurrentMenu(menu, in: windows) else { fail("The clicked context menu is no longer open", code: 7) }
    guard AXUIElementPerformAction(item, kAXPressAction as CFString) == .success else {
        fail("Accessibility could not confirm the item action", code: 7)
    }
    checkForPrompts(in: onScreenWindows())
    print("chose item starting with \"\(prefix)\"")
}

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

extension CGRect {
    var center: CGPoint { CGPoint(x: self.midX, y: self.midY) }
}

/// What `wait-visible` knows about one panel. Being listed by the window server and lying on a display does not
/// mean the panel can be seen: an opaque window can cover it, which is what `uncovered` checks.
struct PanelState {
    var key: String
    var listed: Bool
    var onDisplay: Bool
    var coveredBy: String?

    var isVisible: Bool { self.listed && self.onDisplay && self.coveredBy == nil }

    var line: String {
        let uncovered = self.listed && self.coveredBy == nil
        return "\(self.key) listed=\(self.listed) onDisplay=\(self.onDisplay) uncovered=\(uncovered)"
            + (self.coveredBy.map { " coveredBy=\"\($0)\"" } ?? "")
    }
}

func panelState(_ key: String, pid: pid_t, windows: [WindowInfo], displays: [CGRect]) -> PanelState {
    guard let title = panelTitles[key],
          let window = windows.first(where: { $0.ownerPID == pid && $0.name == title && $0.alpha > 0 })
    else { return PanelState(key: key, listed: false, onDisplay: false, coveredBy: nil) }
    let center = window.bounds.center
    let top = topWindow(at: center, in: windows)
    let covered = top.map { $0.number != window.number } ?? false
    return PanelState(
        key: key,
        listed: true,
        onDisplay: displays.contains { $0.contains(center) },
        coveredBy: covered ? (top.map { $0.owner.isEmpty ? "window \($0.number)" : $0.owner }) : nil)
}

func positiveSeconds(_ raw: String) -> Double {
    guard let seconds = Double(raw), seconds.isFinite, seconds > 0 else {
        fail("Expected a positive timeout in seconds, got '\(raw)'", code: 64)
    }
    return seconds
}

var arguments = Array(CommandLine.arguments.dropFirst())
var menuTimeout: Double = 6
if let index = arguments.firstIndex(of: "--timeout") {
    guard arguments.first == "click" || arguments.first == "context-menu", index == arguments.count - 2 else {
        fail("Use --timeout seconds at the end of click or context-menu", code: 64)
    }
    menuTimeout = positiveSeconds(arguments[index + 1])
    arguments.removeLast(2)
}

switch arguments.first {
case "dock":
    print("accessibilityTrusted=\(AXIsProcessTrusted())")
    if let frame = dockFrame() {
        // A hidden Dock (auto-hide, full-screen Space) reports a frame slid off the screen edge.
        let isVisible = activeDisplays().contains { $0.intersects(frame) }
        print("dockFrame=\(frame) visible=\(isVisible)")
    } else {
        print("dockFrame=unknown")
    }

case "windows":
    for window in tokenBarWindows() {
        print("layer=\(window.layer) name=\"\(window.name)\" bounds=\(window.bounds)")
    }

case "dialogs":
    for window in onScreenWindows() where window.alpha > 0 && promptOwners.contains(window.owner) {
        print("dialog owner=\(window.owner) size=\(Int(window.bounds.width))x\(Int(window.bounds.height))")
    }

case "wait-visible":
    guard arguments.count <= 3 else { fail("usage: wait-visible [seconds] [usage|widgets]", code: 64) }
    var waitArguments = Array(arguments.dropFirst())
    var keys = panelTitles.keys.sorted()
    if let last = waitArguments.last, panelTitles[last] != nil {
        keys = [last]
        waitArguments.removeLast()
    }
    guard waitArguments.count <= 1 else { fail("usage: wait-visible [seconds] [usage|widgets]", code: 64) }
    let timeout = waitArguments.first.map(positiveSeconds) ?? 120
    let deadline = ProcessInfo.processInfo.systemUptime + timeout
    let pid = tokenBarPID()
    var states: [PanelState] = []
    while true {
        let windows = onScreenWindows()
        checkForPrompts(in: windows)
        let displays = activeDisplays()
        states = keys.map { panelState($0, pid: pid, windows: windows, displays: displays) }
        if states.allSatisfy(\.isVisible) {
            states.forEach { print($0.line) }
            print("panels visible")
            exit(0)
        }
        let remaining = deadline - ProcessInfo.processInfo.systemUptime
        guard remaining > 0 else { break }
        Thread.sleep(forTimeInterval: min(3, remaining))
    }
    states.forEach { print($0.line) }
    fail(
        "Panels did not become visible within \(timeout)s. A panel that is not listed is hidden (full-screen Space, "
            + "locked screen) or switched off; pass usage or widgets to wait for one panel only.",
        code: 2)

case "capture":
    guard (2...3).contains(arguments.count) else { fail("usage: capture <out.png> [usage|widgets]", code: 64) }
    let target = panel(arguments.count == 3 ? arguments[2] : "usage")
    guard let display = displayForPanel(target) else { fail("The panel is outside the active displays", code: 2) }
    let windows = onScreenWindows()
    checkForPrompts(in: windows)
    var region = target.bounds
    for window in windows where window.ownerPID == target.ownerPID && window.alpha > 0
        && panelTitles.values.contains(window.name) && display.intersects(window.bounds)
    {
        region = region.union(window.bounds.intersection(display))
    }
    if let dock = dockFrame(), display.intersects(dock) {
        region = region.union(dock.intersection(display))
    }
    if let error = screenshot(region.insetBy(dx: -8, dy: -8).intersection(display), to: arguments[1]) {
        fail(error, code: 5)
    }
    print("captured \(arguments[1])")

case "click":
    guard (2...3).contains(arguments.count) else {
        fail("usage: click <usage|widgets> [out.png] [--timeout seconds]", code: 64)
    }
    let target = panel(arguments[1])
    let timing = click(target, right: false)
    let menus = waitForNewMenus(after: timing, pid: target.ownerPID, timeout: menuTimeout)
    for menu in menus {
        print("  menuBounds=\(menu.bounds)")
    }
    let menu = menus[0]
    var captureError: String?
    if arguments.count == 3 {
        let windows = onScreenWindows()
        checkForPrompts(in: windows)
        guard isCurrentMenu(menu, in: windows) else { fail("The clicked menu is no longer open", code: 7) }
        let region = menu.bounds.union(target.bounds).intersection(timing.display)
        captureError = screenshot(region, to: arguments[2])
        if let captureError { reportError(captureError) } else { print("captured \(arguments[2])") }
    }
    dismiss(menu, existingMenus: timing.existingMenus)
    if captureError != nil { exit(5) }

case "context-menu":
    guard arguments.count == 3, !arguments[2].isEmpty else {
        fail("usage: context-menu <usage|widgets> <item prefix> [--timeout seconds]", code: 64)
    }
    let target = panel(arguments[1])
    let timing = click(target, right: true)
    let menus = waitForNewMenus(after: timing, pid: target.ownerPID, timeout: menuTimeout)
    invokeItem(startingWith: arguments[2], in: menus[0])
    for window in tokenBarWindows() where window.layer == 0 {
        print("window number=\(window.number) name=\"\(window.name)\" bounds=\(window.bounds)")
    }

default:
    fail("usage: tokenbar_verify <dock|windows|dialogs|wait-visible|capture|click|context-menu> …", code: 64)
}
