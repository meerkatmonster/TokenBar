import Foundation
import Testing
@testable import CodexBarCore

/// Which defaults domain holds the Claude direct-read consent and prompt policy for each kind of build.
@Suite(.serialized)
struct ClaudeOAuthDefaultsDomainResolutionTests {
    private static let forkIdentifier = "dev.tokenbar.TokenBar"

    private struct AppFixture {
        let appURL: URL
        let mainExecutableURL: URL
        let helperURL: URL
    }

    private func makeTemporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("claude-oauth-domain-\(UUID().uuidString)", isDirectory: true)
            .resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// Writes a minimal app bundle with a main executable and a bundled CLI helper.
    private func makeApp(
        in directory: URL,
        name: String,
        bundleIdentifier: String,
        declaredDomain: String?) throws -> AppFixture
    {
        let appURL = directory.appendingPathComponent("\(name).app", isDirectory: true)
        let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
        let macOSURL = contentsURL.appendingPathComponent("MacOS", isDirectory: true)
        let helpersURL = contentsURL.appendingPathComponent("Helpers", isDirectory: true)
        try FileManager.default.createDirectory(at: macOSURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: helpersURL, withIntermediateDirectories: true)

        var info: [String: Any] = [
            "CFBundleExecutable": name,
            "CFBundleIdentifier": bundleIdentifier,
            "CFBundlePackageType": "APPL",
        ]
        if let declaredDomain {
            info[ClaudeOAuthKeychainPromptPreference.defaultsDomainInfoKey] = declaredDomain
        }
        let infoData = try PropertyListSerialization.data(fromPropertyList: info, format: .xml, options: 0)
        try infoData.write(to: contentsURL.appendingPathComponent("Info.plist"))

        let mainExecutableURL = macOSURL.appendingPathComponent(name)
        let helperURL = helpersURL.appendingPathComponent("CodexBarCLI")
        try Data().write(to: mainExecutableURL)
        try Data().write(to: helperURL)
        return AppFixture(appURL: appURL, mainExecutableURL: mainExecutableURL, helperURL: helperURL)
    }

    private func resolveMainApp(_ app: AppFixture, bundleIdentifier: String) -> String {
        ClaudeOAuthKeychainPromptPreference.resolveApplicationDefaultsDomain(
            bundleIdentifier: bundleIdentifier,
            bundleURL: app.appURL,
            executableURL: app.mainExecutableURL,
            invocationURL: app.mainExecutableURL)
    }

    /// A bare helper has no bundle identifier; `Bundle.main.bundleURL` is the directory holding the executable.
    private func resolveHelper(executableURL: URL, invocationURL: URL? = nil) -> String {
        ClaudeOAuthKeychainPromptPreference.resolveApplicationDefaultsDomain(
            bundleIdentifier: nil,
            bundleURL: executableURL.deletingLastPathComponent(),
            executableURL: executableURL,
            invocationURL: invocationURL ?? executableURL)
    }

    // MARK: - Consent and prompt-policy domain

    @Test
    func `upstream release app keeps the release domain even when it declares another`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let release = ClaudeOAuthKeychainPromptPreference.releaseApplicationDefaultsDomain
        let app = try self.makeApp(
            in: directory,
            name: "CodexBar",
            bundleIdentifier: release,
            declaredDomain: "dev.example.Elsewhere")

        #expect(self.resolveMainApp(app, bundleIdentifier: release) == release)
        #expect(self.resolveHelper(executableURL: app.helperURL) == release)
    }

    @Test
    func `upstream debug app keeps the debug domain even when it declares another`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let debug = ClaudeOAuthKeychainPromptPreference.debugApplicationDefaultsDomain
        let app = try self.makeApp(
            in: directory,
            name: "CodexBar",
            bundleIdentifier: debug,
            declaredDomain: "dev.example.Elsewhere")

        #expect(self.resolveMainApp(app, bundleIdentifier: debug) == debug)
        #expect(self.resolveHelper(executableURL: app.helperURL) == debug)
    }

    @Test
    func `fork app uses its own bundle identifier when it declares it`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try self.makeApp(
            in: directory,
            name: "Token Bar",
            bundleIdentifier: Self.forkIdentifier,
            declaredDomain: Self.forkIdentifier)

        #expect(self.resolveMainApp(app, bundleIdentifier: Self.forkIdentifier) == Self.forkIdentifier)
    }

    @Test
    func `fork bundled helper uses the enclosing app's declared identifier`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try self.makeApp(
            in: directory,
            name: "Token Bar",
            bundleIdentifier: Self.forkIdentifier,
            declaredDomain: Self.forkIdentifier)

        #expect(self.resolveHelper(executableURL: app.helperURL) == Self.forkIdentifier)
        // The helper's invocation text is irrelevant once its real path names the app.
        #expect(self.resolveHelper(
            executableURL: app.helperURL,
            invocationURL: URL(fileURLWithPath: "/usr/local/bin/codexbar")) == Self.forkIdentifier)
    }

    @Test
    func `fork app without the declaration falls back to the release domain as upstream did`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try self.makeApp(
            in: directory,
            name: "Token Bar",
            bundleIdentifier: Self.forkIdentifier,
            declaredDomain: nil)
        let release = ClaudeOAuthKeychainPromptPreference.releaseApplicationDefaultsDomain

        #expect(self.resolveMainApp(app, bundleIdentifier: Self.forkIdentifier) == release)
        #expect(self.resolveHelper(executableURL: app.helperURL) == release)
    }

    @Test
    func `declared domain that differs from the bundle identifier is ignored`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try self.makeApp(
            in: directory,
            name: "Token Bar",
            bundleIdentifier: Self.forkIdentifier,
            declaredDomain: "dev.example.PermissiveSuite")
        let release = ClaudeOAuthKeychainPromptPreference.releaseApplicationDefaultsDomain

        #expect(self.resolveMainApp(app, bundleIdentifier: Self.forkIdentifier) == release)
        #expect(self.resolveHelper(executableURL: app.helperURL) == release)
    }

    @Test
    func `declared domain in upstream's reserved namespace is ignored`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let release = ClaudeOAuthKeychainPromptPreference.releaseApplicationDefaultsDomain
        // Spelled differently from upstream's identifiers so the upstream match does not claim it first;
        // defaults domains are case-insensitive on disk, so this would still alias upstream's domain.
        for identifier in ["COM.STEIPETE.CODEXBAR.DEBUG", "Com.Steipete.CodexBar", "com.steipete.CodexBar.fork"] {
            let app = try self.makeApp(
                in: directory.appendingPathComponent(UUID().uuidString, isDirectory: true),
                name: "Token Bar",
                bundleIdentifier: identifier,
                declaredDomain: identifier)

            #expect(self.resolveMainApp(app, bundleIdentifier: identifier) == release)
            #expect(self.resolveHelper(executableURL: app.helperURL) == release)
        }
    }

    @Test
    func `unrelated app reached only through the invocation path cannot select its declared domain`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let other = try self.makeApp(
            in: directory,
            name: "Other",
            bundleIdentifier: "dev.example.Other",
            declaredDomain: "dev.example.Other")
        let standaloneExecutable = directory.appendingPathComponent("bin/codexbar")
        try FileManager.default.createDirectory(
            at: standaloneExecutable.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data().write(to: standaloneExecutable)

        let domain = ClaudeOAuthKeychainPromptPreference.resolveApplicationDefaultsDomain(
            bundleIdentifier: nil,
            bundleURL: standaloneExecutable.deletingLastPathComponent(),
            executableURL: standaloneExecutable,
            invocationURL: other.helperURL)
        #expect(domain == ClaudeOAuthKeychainPromptPreference.releaseApplicationDefaultsDomain)
    }

    @Test
    func `real symlink to a bundled helper resolves to the helper's own app`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fork = try self.makeApp(
            in: directory,
            name: "Token Bar",
            bundleIdentifier: Self.forkIdentifier,
            declaredDomain: Self.forkIdentifier)
        // The link sits inside another declaring app; only the link's target may count.
        let decoy = try self.makeApp(
            in: directory,
            name: "Decoy",
            bundleIdentifier: "dev.example.Decoy",
            declaredDomain: "dev.example.Decoy")
        let linkURL = decoy.appURL.appendingPathComponent("Contents/Helpers/codexbar")
        try FileManager.default.createSymbolicLink(at: linkURL, withDestinationURL: fork.helperURL)

        // A symlinked launch reports the link's path as the executable and the directory holding it as the bundle.
        #expect(self.resolveHelper(executableURL: linkURL) == Self.forkIdentifier)
    }

    @Test
    func `process with its own identity inside a declaring app does not inherit the app's domain`() throws {
        let directory = try self.makeTemporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let app = try self.makeApp(
            in: directory,
            name: "Token Bar",
            bundleIdentifier: Self.forkIdentifier,
            declaredDomain: Self.forkIdentifier)

        let domain = ClaudeOAuthKeychainPromptPreference.resolveApplicationDefaultsDomain(
            bundleIdentifier: "dev.example.Nested",
            bundleURL: app.helperURL.deletingLastPathComponent(),
            executableURL: app.helperURL,
            invocationURL: app.helperURL)
        #expect(domain == ClaudeOAuthKeychainPromptPreference.releaseApplicationDefaultsDomain)
    }
}
