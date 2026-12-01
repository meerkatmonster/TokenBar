import Foundation
import TokenBarDock

/// Token Bar: this executable doubles as the Dock reader helper (`DockBarHelper`).
///
/// When the Dock refuses Accessibility requests from the app although it is trusted (the Dock's one
/// check of the app failed at login), the panels read the Dock through a child copy started with
/// `--tokenbar-dock-reader`. That copy must do nothing else, so `main()` hands it over before any setup.
enum TokenBarDockReaderHelper {
    /// Runs from `main()` first thing. Returns true when this process was the helper and must exit. Only a
    /// Token Bar build answers: the helper inherits the app's Info.plist and environment, so it sees the
    /// same feature gate as the app that started it.
    static func runIfRequested() -> Bool {
        guard TokenBarFeatures.isEnabled else { return false }
        return DockBarHelper.runIfRequested()
    }

    /// Names this executable as the helper the panels may start.
    static func enable() {
        DockBarHelper.executableURL = Bundle.main.executableURL
    }
}
