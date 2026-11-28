import AppKit
import CodexBarCore

extension StatusItemController {
    /// The usage menu the menu bar icon opens, for presenting from the Dock panel instead.
    func menuForDockPanel() -> NSMenu? {
        // A menu cannot really be open here: a click that lands while one is tracking is consumed by
        // that menu and never reaches the panel. Any menu still recorded as open is a leftover from a
        // menu dismissed without its close callback, so it is cleared rather than treated as a
        // reason to swallow this click (which is what the keyboard shortcut's toggle would do).
        _ = self.closeOpenMenusFromShortcutIfNeeded()
        if self.shouldMergeIcons {
            return self.statusItem.menu ?? self.mergedMenu
        }
        return self.lazyStatusItem(for: self.dockPanelMenuProvider()).menu
    }

    /// With separate menu bar icons there is one menu per provider; open the one used last.
    private func dockPanelMenuProvider() -> UsageProvider {
        if let last = self.lastMenuProvider?.firstPartyProvider, self.isEnabled(last) {
            return last
        }
        return self.store.enabledFirstPartyProviders().first ?? .codex
    }
}
