import AppKit
import CodexBarCore
import TokenBarDock

extension StatusItemController {
    /// The usage menu the menu bar icon opens, filled and ready to measure, for presenting from the
    /// Dock panel instead.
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
        guard let menu else { return nil }
        self.prepareMenuForDockPanel(menu)
        return menu
    }

    /// Fills the menu the way opening it from the menu bar would, before the panel measures it.
    ///
    /// The status item path fills the menu from `menuWillOpen(_:)` (and, for the merged menu,
    /// `menuNeedsUpdate(_:)`). Neither helps the panel: `NSMenu.update()` does not call
    /// `menuNeedsUpdate(_:)`, and `menuWillOpen(_:)` runs only once `popUp` has already placed the
    /// menu, so a menu never opened before was measured empty (16 x 10) and shown in the wrong place.
    /// `refreshMenuForOpenIfNeeded(_:provider:)` is the step both callbacks use; running it here
    /// leaves the menu fresh, so `menuWillOpen(_:)` does not rebuild it again.
    private func prepareMenuForDockPanel(_ menu: NSMenu) {
        let start = ProcessInfo.processInfo.systemUptime
        let itemsBefore = menu.numberOfItems
        let neededRefresh = self.menuNeedsRefresh(menu)
        self.refreshMenuForOpenIfNeeded(menu, provider: self.menuProvider(for: menu))
        DockClickTrace.log(
            "menuPrepare neededRefresh=\(neededRefresh) itemsBefore=\(itemsBefore) "
                + "items=\(menu.numberOfItems) "
                + "ms=\(DockClickTrace.milliseconds(ProcessInfo.processInfo.systemUptime - start))")
    }

    /// Reports, while the Dock panel shows `menu`, any code that cancels the menu's tracking. Pass nil
    /// once the menu has closed. Upstream cancels tracking only to close a menu on purpose (Settings,
    /// Quit, a card's action, the menu shortcut, app shutdown), so such a close must not be undone.
    func observeDockPanelMenuCancellation(_ menu: NSMenu, _ handler: (() -> Void)?) {
        (menu as? StatusItemMenu)?.onCancelTracking = handler
    }

    /// Opens the usage menu from its menu bar icon, for when the Dock panel has no menu it can show.
    /// Returns false when that icon is not on screen, so a click on it would show nothing useful.
    func openMenuBarMenuForDockPanel() -> Bool {
        let item = self.shouldMergeIcons ? self.statusItem : self.lazyStatusItem(for: self.dockPanelMenuProvider())
        guard item.isVisible, let button = item.button, button.window?.isVisible == true else { return false }
        button.performClick(nil)
        return true
    }

    /// With separate menu bar icons there is one menu per provider; open the one used last.
    private func dockPanelMenuProvider() -> UsageProvider {
        if let last = self.lastMenuProvider?.firstPartyProvider, self.isEnabled(last) {
            return last
        }
        return self.store.enabledFirstPartyProviders().first ?? .codex
    }
}
