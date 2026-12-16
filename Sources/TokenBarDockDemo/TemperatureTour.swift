import AppKit
import TokenBarDock

/// Saves screenshots of the widget strip over a light and a dark backdrop, of the widget menu, and of its Temperature
/// History submenu, then quits. Only the strip over its backdrop and the demo's own menu windows are captured.
@MainActor
final class TemperatureTour {
    private let panel: DockPanelController
    private let menu: @MainActor () -> NSMenu
    private let folder: URL
    private var backdrop: NSWindow?

    init(panel: DockPanelController, menu: @escaping @MainActor () -> NSMenu, folder: String) {
        self.panel = panel
        self.menu = menu
        self.folder = URL(fileURLWithPath: folder, isDirectory: true)
    }

    func start() {
        try? FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
        // Wait for the first layout and for a CPU reading, which needs two samples.
        self.after(5) { self.showBackdrop(.dark) }
        self.after(6.2) { self.captureStrip("strip-dark") }
        self.after(6.4) { self.showBackdrop(.light) }
        self.after(7.6) { self.captureStrip("strip-light") }
        self.after(8) {
            self.backdrop?.orderOut(nil)
            self.captureMenus()
        }
    }

    private func after(_ seconds: TimeInterval, _ action: @escaping @MainActor () -> Void) {
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
            MainActor.assumeIsolated(action)
        }
    }

    private func captureMenus() {
        let menu = self.menu()
        let history = menu.items.first { $0.title == "Temperature History" }
        let submenu = history?.submenu
        self.popUp(menu, name: "menu")
        if let submenu {
            history?.submenu = nil
            self.popUp(submenu, name: "menu-temperature-history")
        }
        print("tour=done")
        fflush(stdout)
        NSApp.terminate(nil)
    }

    /// Opens `menu`, captures its window while it tracks, and closes it.
    private func popUp(_ menu: NSMenu, name: String) {
        let url = self.folder.appendingPathComponent("\(name).png")
        // The timer fires on the main run loop, where the menu lives.
        nonisolated(unsafe) let tracked = menu
        let timer = Timer(timeInterval: 1.2, repeats: false) { _ in
            MainActor.assumeIsolated {
                if let window = Self.menuWindow() {
                    Self.screencapture(["-o", "-l\(window)"], to: url)
                } else {
                    print("capture failed: no menu window")
                }
                tracked.cancelTracking()
            }
        }
        // The menu tracks in its own run loop mode.
        RunLoop.main.add(timer, forMode: .common)
        self.panel.popUp(menu: menu)
    }

    /// The demo's open menu: its window at the pop-up menu level.
    private static func menuWindow() -> CGWindowID? {
        let windows = CGWindowListCopyWindowInfo(.optionOnScreenOnly, kCGNullWindowID) as? [[String: Any]] ?? []
        let level = Int(CGWindowLevelForKey(.popUpMenuWindow))
        let match = windows.first { window in
            window[kCGWindowOwnerPID as String] as? pid_t == getpid()
                && window[kCGWindowLayer as String] as? Int == level
        }
        return match?[kCGWindowNumber as String] as? CGWindowID
    }

    private func showBackdrop(_ kind: AttentionTour.Backdrop) {
        let window = self.backdrop ?? {
            let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isOpaque = true
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.isReleasedWhenClosed = false
            self.backdrop = window
            return window
        }()
        window.contentView = BackdropView(kind: kind)
        window.setFrame(self.panel.frame.insetBy(dx: -44, dy: -30), display: true)
        // Directly beneath the demo's strip, above anything else at the Dock's level.
        if let strip = NSApp.windows.first(where: { $0.title == "Best Dock Energy Widgets" }) {
            window.order(.below, relativeTo: strip.windowNumber)
        } else {
            window.orderFrontRegardless()
        }
    }

    private func captureStrip(_ name: String) {
        guard let main = NSScreen.screens.first else { return }
        let frame = self.panel.frame.insetBy(dx: -10, dy: -8)
        // screencapture takes points from the main display's top-left corner.
        let region = "\(Int(frame.minX)),\(Int(main.frame.maxY - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))"
        Self.screencapture(["-R", region], to: self.folder.appendingPathComponent("\(name).png"))
    }

    private static func screencapture(_ arguments: [String], to url: URL) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x"] + arguments + [url.path]
        do {
            try process.run()
            process.waitUntilExit()
            print("captured=\(url.path) status=\(process.terminationStatus)")
        } catch {
            print("capture failed: \(error)")
        }
        fflush(stdout)
    }
}
