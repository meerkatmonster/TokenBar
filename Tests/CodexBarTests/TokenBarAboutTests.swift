import CodexBarCore
import Foundation
import Testing
@testable import CodexBar

/// What a Token Bar build shows in place of upstream's own pointers: About, the notices, documentation links, the
/// Homebrew updater and the CLI link.
struct TokenBarAboutTests {
    private static let root = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    private static let keys = [
        "tokenbar_about_issues",
        "tokenbar_about_based_on",
        "tokenbar_about_changes_copyright",
        "tokenbar_about_not_affiliated",
        "tokenbar_about_privacy",
        "tokenbar_about_license",
    ]

    // MARK: - About

    @Test
    func `about links point to the fork and credit upstream`() {
        CodexBarLocalizationOverride.$appLanguage.withValue("en") {
            let links = TokenBarAbout.links()
            #expect(links.map(\.url) == [
                "https://github.com/meerkatmonster/best-dock-energy",
                "https://github.com/meerkatmonster/best-dock-energy/issues",
                "https://github.com/meerkatmonster/best-dock-energy/blob/main/PRIVACY.md",
                "https://github.com/meerkatmonster/best-dock-energy/blob/main/LICENSE",
                "https://github.com/steipete/CodexBar",
            ])
            #expect(links.map(\.title) == [
                "GitHub",
                "Report an issue",
                "Privacy statement",
                "License",
                "Based on CodexBar by Peter Steinberger (MIT)",
            ])
            for link in links {
                #expect(!link.url.hasPrefix("mailto:"))
                #expect(!link.url.contains("twitter.com"))
                #expect(!link.url.contains("codexbar.app"))
            }
        }
    }

    @Test
    func `about footer keeps both copyright lines and disclaims affiliation`() {
        CodexBarLocalizationOverride.$appLanguage.withValue("en") {
            let lines = TokenBarAbout.footer(appName: "Best Dock Energy").components(separatedBy: "\n")
            #expect(lines.count == 3)
            #expect(lines.first == "Best Dock Energy changes © 2026 the Best Dock Energy contributors")
            #expect(lines.dropFirst().first == "CodexBar © 2026 Peter Steinberger. MIT License.")
            #expect(lines.last?.hasPrefix("Not affiliated with CodexBar, Anthropic, OpenAI, Stably AI") == true)
        }
    }

    /// The packaging renames every "CodexBar" in the string tables, so none of these may contain it.
    @Test
    func `about strings are in every locale and take the names as arguments`() throws {
        let resources = Self.root.appendingPathComponent("Sources/CodexBar/Resources")
        let languages = try FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "lproj" }
        #expect(languages.count == 23)
        for language in languages {
            let identifier = language.deletingPathExtension().lastPathComponent
            let table = try #require(NSDictionary(
                contentsOf: language.appendingPathComponent("Localizable.strings")) as? [String: String])
            for key in Self.keys {
                let value = try #require(table[key], "\(identifier) \(key)")
                #expect(!value.contains("CodexBar"), "\(identifier) \(key)")
                if identifier != "en" {
                    #expect(value != Self.english[key], "\(identifier) \(key)")
                }
            }
            CodexBarLocalizationOverride.$appLanguage.withValue(identifier) {
                let basedOn = L("tokenbar_about_based_on", "CodexBar", "Peter Steinberger")
                #expect(basedOn.contains("CodexBar") && basedOn.contains("Peter Steinberger"), "\(identifier)")
                let changes = TokenBarAbout.changesCopyright(appName: "Best Dock Energy")
                #expect(changes.components(separatedBy: "Best Dock Energy").count == 3, "\(identifier): \(changes)")
                #expect(changes.contains("© 2026"), "\(identifier)")
                #expect(L("tokenbar_about_not_affiliated", "CodexBar").contains("CodexBar"), "\(identifier)")
            }
        }
    }

    private static let english: [String: String] = {
        let url = root.appendingPathComponent("Sources/CodexBar/Resources/en.lproj/Localizable.strings")
        return (NSDictionary(contentsOf: url) as? [String: String]) ?? [:]
    }()

    // MARK: - Notices

    @Test
    func `acknowledgements start with CodexBar's whole licence`() throws {
        let licence = try String(contentsOf: Self.root.appendingPathComponent("LICENSE"), encoding: .utf8)
        let notices = TokenBarNotices.acknowledgements()
        let first = try #require(notices.first)

        #expect(first.name == "CodexBar")
        #expect(first.authors == ["Peter Steinberger"])
        #expect(first.license == "MIT")
        #expect(first.text == licence)
        let credit = try #require(notices.dropFirst().first)
        #expect(credit.name == "ccusage")
        #expect(credit.text.contains("Copyright (c) 2025 ryoppippi"))
        #expect(Array(notices.dropFirst(2)) == Acknowledgement.load())
        #expect(Set(notices.map(\.name)).count == notices.count)
        for name in ["Sparkle", "KeyboardShortcuts", "SweetCookieKit", "QuickJS", "Vortex", "Commander"] {
            #expect(notices.contains { $0.name == name }, "\(name)")
        }
    }

    /// Fails after an upstream merge changes a dependency until `Scripts/tokenbar_notices.py` runs again.
    @Test
    func `the plain text notices carry every licence and the fork's copyright line`() throws {
        let text = try String(
            contentsOf: Self.root.appendingPathComponent("Sources/CodexBar/Resources/TokenBar/THIRD_PARTY_NOTICES.txt"),
            encoding: .utf8)

        #expect(text.contains("Best Dock Energy changes © 2026 the Best Dock Energy contributors"))
        for acknowledgement in TokenBarNotices.acknowledgements() {
            #expect(text.contains("\(acknowledgement.name) (\(acknowledgement.license))"), "\(acknowledgement.name)")
        }
        let source = try Data(contentsOf: Self.root.appendingPathComponent(
            "Sources/CodexBarCore/Resources/Acknowledgements.json"))
        let entries = try #require(JSONSerialization.jsonObject(with: source) as? [[String: Any]])
        for entry in entries {
            for notice in try #require(entry["sources"] as? [[String: String]]) {
                let body = try #require(notice["text"]).trimmingCharacters(in: .newlines)
                #expect(text.contains(body), "\(entry["name"] ?? "?"): \(notice["path"] ?? "?")")
            }
        }
        let pins = try Data(contentsOf: Self.root.appendingPathComponent("Package.resolved"))
        let resolved = try #require(JSONSerialization.jsonObject(with: pins) as? [String: Any])
        for pin in try #require(resolved["pins"] as? [[String: Any]]) {
            let location = try #require(pin["location"] as? String).replacingOccurrences(of: ".git", with: "")
            #expect(text.contains(location), "\(location)")
        }
    }

    // MARK: - Inherited pointers

    @Test
    func `documentation links follow the build`() {
        #expect(ProjectLinks.documentation("docs/cli.md#install", isTokenBar: true) ==
            "https://github.com/meerkatmonster/best-dock-energy/blob/main/docs/cli.md#install")
        #expect(ProjectLinks.documentation("docs/cli.md#install", isTokenBar: false) ==
            "https://github.com/steipete/CodexBar/blob/main/docs/cli.md#install")
        for path in ["README.md", "docs/cli.md", "docs/keychain-prompts.md", "docs/devin.md"] {
            #expect(FileManager.default.fileExists(atPath: Self.root.appendingPathComponent(path).path), "\(path)")
        }
    }

    @Test
    func `a Token Bar build never uses CodexBar's Homebrew updater`() throws {
        let temporary = FileManager.default.temporaryDirectory
            .appendingPathComponent("tokenbar-about-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let caskroom = temporary.appendingPathComponent("Caskroom", isDirectory: true)
        let app = caskroom.appendingPathComponent("codexbar/1.0/CodexBar.app", isDirectory: true)
        try FileManager.default.createDirectory(at: app, withIntermediateDirectories: true)

        #expect(TokenBarUpstreamPointers.usesHomebrewUpdater(
            appBundleURL: app,
            caskroomURLs: [caskroom],
            isTokenBar: false))
        #expect(!TokenBarUpstreamPointers.usesHomebrewUpdater(
            appBundleURL: app,
            caskroomURLs: [caskroom],
            isTokenBar: true))
    }

    @Test
    func `a Token Bar build does not link a CLI named after CodexBar's`() {
        #expect(TokenBarUpstreamPointers.offersCLIInstall(isTokenBar: false))
        #expect(!TokenBarUpstreamPointers.offersCLIInstall(isTokenBar: true))
    }

    @Test
    func `provider advice to update CodexBar names the running app`() {
        func shown(_ message: String, isTokenBar: Bool = true) -> String {
            TokenBarUpstreamPointers.errorMessage(message, appName: "Best Dock Energy", isTokenBar: isTokenBar)
        }
        #expect(shown("Response changed. Update CodexBar or report this.") ==
            "Response changed. Update Best Dock Energy or report this.")
        #expect(shown("The format may have changed; update CodexBar or report this.") ==
            "The format may have changed; update Best Dock Energy or report this.")
        #expect(shown("Update CodexBar and try again.") == "Update Best Dock Energy and try again.")
        // A real CodexBar on another Mac keeps its name.
        let remote = "Invalid cost summary. Update CodexBar on that host."
        #expect(shown(remote) == remote)
        let upstream = "Update CodexBar and try again."
        #expect(shown(upstream, isTokenBar: false) == upstream)
    }
}
