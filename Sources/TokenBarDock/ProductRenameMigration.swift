import Foundation
import os
import TokenBarPauseKit

// MARK: - Settings migration

/// The few `UserDefaults` calls the migrations make, so tests can use a dictionary instead of a real domain.
public protocol RenameDefaultsStore: AnyObject {
    func persistentDomain(forName domainName: String) -> [String: Any]?
    func object(forKey defaultName: String) -> Any?
    func set(_ value: Any?, forKey defaultName: String)
}

extension UserDefaults: RenameDefaultsStore {}

/// Copies the settings the app saved under its development bundle identifier (`dev.tokenbar.TokenBar`) into the
/// new one's domain, once.
///
/// It copies only when the new domain holds none of the app's own keys, takes only the app's own keys (never
/// `NSWindow…` frames, Apple or other system keys, Sparkle's bookkeeping, or the markers below), and never deletes or
/// changes the old domain. Whatever it decides is final and recorded with ``markerKey``.
public enum SettingsRenameMigration {
    public static let markerKey = "productRenameSettingsMigrated"

    /// Keys written by AppKit, Apple frameworks or Sparkle, not by the app's own settings.
    static let foreignKeyPrefixes = ["NS", "Apple", "com.apple.", "AK", "Web", "MSApp", "SU", "PK", "_"]

    public enum Plan: Equatable, Sendable {
        /// Copy these keys, then record the marker.
        case copy(keys: [String])
        /// Already done (the marker is set): nothing to do, nothing to record.
        case alreadyDone
        /// The new domain already has settings of its own: record the marker only.
        case newDomainInUse
        /// No old settings to copy: record the marker only.
        case nothingToCopy
    }

    public static func isAppKey(_ key: String) -> Bool {
        guard key != self.markerKey, key != ApplicationSupportRenameMigrationMarker.key else { return false }
        return !self.foreignKeyPrefixes.contains { key.hasPrefix($0) }
    }

    public static func plan(oldDomain: [String: Any]?, newDomain: [String: Any]) -> Plan {
        if newDomain[self.markerKey] != nil { return .alreadyDone }
        if newDomain.keys.contains(where: self.isAppKey) { return .newDomainInUse }
        let keys = (oldDomain ?? [:]).keys.filter(self.isAppKey).sorted()
        return keys.isEmpty ? .nothingToCopy : .copy(keys: keys)
    }

    /// Applies ``plan(oldDomain:newDomain:)`` to `defaults`, whose own domain is `newDomainName`. Only that persistent
    /// domain is examined: the global domain's keys would otherwise look like settings of the app's own.
    @discardableResult
    public static func run(
        defaults: some RenameDefaultsStore,
        newDomainName: String,
        oldDomainName: String = TokenBarProduct.previousBundleIdentifier) -> Plan
    {
        let oldDomain = defaults.persistentDomain(forName: oldDomainName)
        let newDomain = defaults.persistentDomain(forName: newDomainName) ?? [:]
        let plan = self.plan(oldDomain: oldDomain, newDomain: newDomain)
        switch plan {
        case .alreadyDone:
            return plan
        case let .copy(keys):
            for key in keys {
                defaults.set(oldDomain?[key], forKey: key)
            }
        case .newDomainInUse, .nothingToCopy:
            break
        }
        defaults.set(Date(), forKey: self.markerKey)
        return plan
    }
}

/// The marker of the Application Support move, kept in the new defaults domain.
public enum ApplicationSupportRenameMigrationMarker {
    public static let key = "productRenameSupportFolderMigrated"
}

// MARK: - At launch

/// Runs both rename migrations once, from `main()`, before the app reads a setting or opens a history file. Only the
/// bundle packaged with ``TokenBarProduct/bundleIdentifier`` migrates; a development or debug variant never takes
/// over the owner's settings.
public enum ProductRenameMigration {
    private static let logger = Logger(subsystem: TokenBarProduct.logSubsystem, category: "rename")

    public static func runAtLaunch(
        bundleIdentifier: String? = Bundle.main.bundleIdentifier,
        defaults: some RenameDefaultsStore = UserDefaults.standard,
        home: URL = FileManager.default.homeDirectoryForCurrentUser)
    {
        guard bundleIdentifier == TokenBarProduct.bundleIdentifier else { return }

        let settings = SettingsRenameMigration.run(defaults: defaults, newDomainName: TokenBarProduct.bundleIdentifier)
        if case let .copy(keys) = settings {
            self.logger.notice("Copied \(keys.count) settings from \(TokenBarProduct.previousBundleIdentifier)")
        }

        guard defaults.object(forKey: ApplicationSupportRenameMigrationMarker.key) == nil else { return }
        let outcome = ApplicationSupportRenameMigration.run(home: home)
        self.logger.notice("Application Support migration: \(String(describing: outcome), privacy: .public)")
        if outcome.isFinal {
            defaults.set(Date(), forKey: ApplicationSupportRenameMigrationMarker.key)
        }
    }
}
