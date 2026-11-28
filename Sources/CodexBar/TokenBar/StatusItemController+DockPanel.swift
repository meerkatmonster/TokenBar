import AppKit
import CodexBarCore
import TokenBarDock

extension StatusItemController {
    /// The usage menu the menu bar icon opens, for presenting from the Dock panel instead.
    func menuForDockPanel() -> NSMenu? {
        // A menu cannot really be open here: a click that lands while one is tracking is consumed by
        // that menu and never reaches the panel. Any menu still recorded as open is a leftover from a
        // menu dismissed without its close callback, so it is cleared rather than treated as a
        // reason to swallow this click (which is what the keyboard shortcut's toggle would do).
        let believedOpen = self.openMenus.count
        let closedLeftovers = self.closeOpenMenusFromShortcutIfNeeded()
        let menu: NSMenu? = if self.shouldMergeIcons {
            self.statusItem.menu ?? self.mergedMenu
        } else {
            self.lazyStatusItem(for: self.dockPanelMenuProvider()).menu
        }
        DockClickTrace.log(
            "menuLookup believedOpen=\(believedOpen) closedLeftovers=\(closedLeftovers) "
                + "merged=\(self.shouldMergeIcons) menu=\(menu == nil ? "nil" : "returned") "
                + "items=\(menu?.numberOfItems ?? 0)")
        return menu
    }

    /// With separate menu bar icons there is one menu per provider; open the one used last.
    private func dockPanelMenuProvider() -> UsageProvider {
        if let last = self.lastMenuProvider?.firstPartyProvider, self.isEnabled(last) {
            return last
        }
        return self.store.enabledFirstPartyProviders().first ?? .codex
    }
}
