import Foundation
import Testing
import TokenBarPauseKit
@testable import TokenBarDock

/// Dictionary-backed stand-in for `UserDefaults`: persistent domains by name, writes into `ownDomain`. No real
/// defaults domain is read or written.
private final class DictionaryDefaults: RenameDefaultsStore {
    var domains: [String: [String: Any]]
    let ownDomain: String

    init(domains: [String: [String: Any]], ownDomain: String = TokenBarProduct.bundleIdentifier) {
        self.domains = domains
        self.ownDomain = ownDomain
    }

    var own: [String: Any] { self.domains[self.ownDomain] ?? [:] }

    func persistentDomain(forName domainName: String) -> [String: Any]? { self.domains[domainName] }
    func object(forKey defaultName: String) -> Any? { self.own[defaultName] }
    func set(_ value: Any?, forKey defaultName: String) {
        var domain = self.own
        domain[defaultName] = value
        self.domains[self.ownDomain] = domain
    }
}

struct SettingsRenameMigrationTests {
    private static let old = TokenBarProduct.previousBundleIdentifier
    private static let new = TokenBarProduct.bundleIdentifier

    private static var oldSettings: [String: Any] { [
        "tokenBarDockEnabled": true,
        "refreshFrequency": "fiveMinutes",
        "KeyboardShortcuts_toggleMenu": "{\"carbonKeyCode\":0}",
        "NSWindow Frame Settings": "10 10 600 400",
        "NSStatusItem Preferred Position Item-0": 300,
        "AppleLanguages": ["en"],
        "com.apple.SwiftUI.Settings.selectedTabIndex": 2,
        "SUHasLaunchedBefore": true,
    ] }

    @Test
    func `the first launch copies the app's own keys and nothing else`() {
        let defaults = DictionaryDefaults(domains: [Self.old: Self.oldSettings])
        let plan = SettingsRenameMigration.run(defaults: defaults, newDomainName: Self.new)

        #expect(plan == .copy(keys: ["KeyboardShortcuts_toggleMenu", "refreshFrequency", "tokenBarDockEnabled"]))
        #expect(defaults.own["tokenBarDockEnabled"] as? Bool == true)
        #expect(defaults.own["refreshFrequency"] as? String == "fiveMinutes")
        #expect(defaults.own["NSWindow Frame Settings"] == nil)
        #expect(defaults.own["NSStatusItem Preferred Position Item-0"] == nil)
        #expect(defaults.own["AppleLanguages"] == nil)
        #expect(defaults.own["com.apple.SwiftUI.Settings.selectedTabIndex"] == nil)
        #expect(defaults.own["SUHasLaunchedBefore"] == nil)
        #expect(defaults.own[SettingsRenameMigration.markerKey] != nil)
        // The old domain is never changed.
        #expect(defaults.domains[Self.old]?.count == Self.oldSettings.count)
    }

    @Test
    func `a second launch changes nothing`() {
        let defaults = DictionaryDefaults(domains: [Self.old: Self.oldSettings])
        SettingsRenameMigration.run(defaults: defaults, newDomainName: Self.new)
        defaults.set("oneMinute", forKey: "refreshFrequency")
        let marker = defaults.own[SettingsRenameMigration.markerKey] as? Date

        #expect(SettingsRenameMigration.run(defaults: defaults, newDomainName: Self.new) == .alreadyDone)
        #expect(defaults.own["refreshFrequency"] as? String == "oneMinute")
        #expect(defaults.own[SettingsRenameMigration.markerKey] as? Date == marker)
    }

    @Test
    func `a new domain with settings of its own is left as it is`() {
        let defaults = DictionaryDefaults(domains: [
            Self.old: Self.oldSettings,
            Self.new: ["refreshFrequency": "oneMinute", "NSWindow Frame Main": "0 0 1 1"],
        ])
        #expect(SettingsRenameMigration.run(defaults: defaults, newDomainName: Self.new) == .newDomainInUse)
        #expect(defaults.own["refreshFrequency"] as? String == "oneMinute")
        #expect(defaults.own["tokenBarDockEnabled"] == nil)
        #expect(defaults.own[SettingsRenameMigration.markerKey] != nil)
    }

    @Test
    func `only system keys in the new domain still count as empty`() {
        let defaults = DictionaryDefaults(domains: [
            Self.old: Self.oldSettings,
            Self.new: ["NSWindow Frame Main": "0 0 1 1", "AppleLanguages": ["de"]],
        ])
        let plan = SettingsRenameMigration.run(defaults: defaults, newDomainName: Self.new)
        #expect(plan == .copy(keys: ["KeyboardShortcuts_toggleMenu", "refreshFrequency", "tokenBarDockEnabled"]))
    }

    @Test
    func `without old settings only the marker is recorded`() {
        let defaults = DictionaryDefaults(domains: [:])
        #expect(SettingsRenameMigration.run(defaults: defaults, newDomainName: Self.new) == .nothingToCopy)
        #expect(defaults.own.keys.sorted() == [SettingsRenameMigration.markerKey])

        let systemOnly = DictionaryDefaults(domains: [Self.old: ["NSWindow Frame Main": "0 0 1 1"]])
        #expect(SettingsRenameMigration.run(defaults: systemOnly, newDomainName: Self.new) == .nothingToCopy)
    }

    @Test
    func `a bundle with another identifier never migrates`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.makeOldFolder(files: ["capacity-history.json": 0o600])
        let defaults = DictionaryDefaults(domains: [Self.old: Self.oldSettings], ownDomain: "dev.example.debugVariant")

        ProductRenameMigration.runAtLaunch(
            bundleIdentifier: "dev.example.debugVariant",
            defaults: defaults,
            home: home.url)

        #expect(defaults.own.isEmpty)
        #expect(home.exists(home.oldFolder))
        #expect(!home.exists(home.newFolder))
    }

    @Test
    func `the launch hook moves the folder once and records both markers`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.makeOldFolder(files: ["capacity-history.json": 0o600])
        let defaults = DictionaryDefaults(domains: [Self.old: Self.oldSettings])

        ProductRenameMigration.runAtLaunch(bundleIdentifier: Self.new, defaults: defaults, home: home.url)

        #expect(defaults.own["tokenBarDockEnabled"] as? Bool == true)
        #expect(defaults.own[ApplicationSupportRenameMigrationMarker.key] != nil)
        #expect(home.exists(home.newFolder.appendingPathComponent("capacity-history.json")))
        #expect(!home.exists(home.oldFolder))

        // A Token Bar folder that reappears later (an old build run again) is never merged in.
        try home.makeOldFolder(files: ["capacity-history.json": 0o600])
        try FileManager.default.removeItem(at: home.newFolder)
        ProductRenameMigration.runAtLaunch(bundleIdentifier: Self.new, defaults: defaults, home: home.url)
        #expect(home.exists(home.oldFolder))
        #expect(!home.exists(home.newFolder))
    }

    @Test
    func `the launch hook tries the folder again after a pause journal blocked it`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.makeOldFolder(files: ["capacity-history.json": 0o600, "paused.json": 0o600])
        let defaults = DictionaryDefaults(domains: [:])

        ProductRenameMigration.runAtLaunch(bundleIdentifier: Self.new, defaults: defaults, home: home.url)
        #expect(defaults.own[ApplicationSupportRenameMigrationMarker.key] == nil)
        #expect(home.exists(home.oldFolder))

        try FileManager.default.removeItem(at: home.oldFolder.appendingPathComponent("paused.json"))
        ProductRenameMigration.runAtLaunch(bundleIdentifier: Self.new, defaults: defaults, home: home.url)
        #expect(defaults.own[ApplicationSupportRenameMigrationMarker.key] != nil)
        #expect(home.exists(home.newFolder.appendingPathComponent("capacity-history.json")))
    }
}

struct ApplicationSupportRenameMigrationTests {
    @Test
    func `the folder moves with its files and owner-only modes`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.makeOldFolder(
            files: ["capacity-history.json": 0o644, "agent-activity.json": 0o600, "pause.lock": 0o600],
            folderMode: 0o755)

        #expect(ApplicationSupportRenameMigration.run(home: home.url) == .moved)

        #expect(!home.exists(home.oldFolder))
        #expect(try home.mode(of: home.newFolder) == 0o700)
        for name in ["capacity-history.json", "agent-activity.json", "pause.lock"] {
            #expect(try home.mode(of: home.newFolder.appendingPathComponent(name)) == 0o600, "\(name)")
        }
        #expect(home.newFolder.lastPathComponent == "Best Dock Energy")
        #expect(PauseJournalStore.defaultDirectory(home: home.url) == home.newFolder)
    }

    @Test
    func `a pause journal blocks the move`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.makeOldFolder(files: ["paused.json": 0o600])

        let outcome = ApplicationSupportRenameMigration.run(home: home.url)
        #expect(outcome == .pausedJournalPresent)
        #expect(!outcome.isFinal)
        #expect(home.exists(home.oldFolder.appendingPathComponent("paused.json")))
        #expect(!home.exists(home.newFolder))
    }

    @Test
    func `an existing new folder is never replaced`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.makeOldFolder(files: ["capacity-history.json": 0o600])
        try FileManager.default.createDirectory(at: home.newFolder, withIntermediateDirectories: true)

        #expect(ApplicationSupportRenameMigration.run(home: home.url) == .newFolderExists)
        #expect(home.exists(home.oldFolder.appendingPathComponent("capacity-history.json")))
        #expect(!home.exists(home.newFolder.appendingPathComponent("capacity-history.json")))
    }

    @Test
    func `no old folder means nothing to move`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        #expect(ApplicationSupportRenameMigration.run(home: home.url) == .nothingToMove)
        #expect(!home.exists(home.newFolder))
    }

    @Test
    func `a symbolic link in the old folder's place is not followed`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        let elsewhere = home.url.appendingPathComponent("elsewhere", isDirectory: true)
        try FileManager.default.createDirectory(at: elsewhere, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(
            at: home.oldFolder.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(at: home.oldFolder, withDestinationURL: elsewhere)

        #expect(ApplicationSupportRenameMigration.run(home: home.url) == .oldFolderUntrusted)
        #expect(!home.exists(home.newFolder))
        #expect(home.exists(elsewhere))
    }

    @Test
    func `a symbolic link inside the folder is moved but its target is left alone`() throws {
        let home = try TemporaryHome()
        defer { home.remove() }
        try home.makeOldFolder(files: [:])
        let target = home.url.appendingPathComponent("target.txt")
        try Data("x".utf8).write(to: target)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: target.path)
        try FileManager.default.createSymbolicLink(
            at: home.oldFolder.appendingPathComponent("capacity-history.json"),
            withDestinationURL: target)

        #expect(ApplicationSupportRenameMigration.run(home: home.url) == .moved)
        #expect(try home.mode(of: target) == 0o644)
    }
}

/// A temporary folder standing in for the home folder.
private struct TemporaryHome {
    let url: URL

    init() throws {
        self.url = FileManager.default.temporaryDirectory
            .appendingPathComponent("rename-home-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: self.url, withIntermediateDirectories: true)
    }

    var oldFolder: URL { self.url.appendingPathComponent("Library/Application Support/Token Bar", isDirectory: true) }
    var newFolder: URL { TokenBarProduct.applicationSupportDirectory(home: self.url) }

    func makeOldFolder(files: [String: Int], folderMode: Int = 0o700) throws {
        try FileManager.default.createDirectory(at: self.oldFolder, withIntermediateDirectories: true)
        for (name, mode) in files {
            let file = self.oldFolder.appendingPathComponent(name)
            try Data("{}".utf8).write(to: file)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: file.path)
        }
        try FileManager.default.setAttributes([.posixPermissions: folderMode], ofItemAtPath: self.oldFolder.path)
    }

    func exists(_ url: URL) -> Bool {
        var status = stat()
        return lstat(url.path, &status) == 0
    }

    func mode(of url: URL) throws -> Int {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        return ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? -1) & 0o7777
    }

    func remove() {
        try? FileManager.default.removeItem(at: self.url)
    }
}
