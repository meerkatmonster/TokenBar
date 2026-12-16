import TokenBarDock

/// Best Dock Energy: carries the settings and histories saved under the development name (Token Bar) over to the
/// renamed bundle, once, before anything reads them. See ``ProductRenameMigration``.
enum TokenBarRenameLaunch {
    @MainActor
    static func migrateIfNeeded() {
        guard TokenBarFeatures.isEnabled, !SettingsStore.isRunningTests else { return }
        ProductRenameMigration.runAtLaunch()
    }
}
