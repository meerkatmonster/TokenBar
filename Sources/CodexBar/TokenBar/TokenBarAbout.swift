import CodexBarCore
import SwiftUI

/// What Settings → About shows in a Token Bar build in place of upstream's contact links: where this build's source
/// and support are, its privacy statement and licence, whose app it is based on, and that nobody listed there
/// endorses it. The third-party notices are the Acknowledgements row below these links.
///
/// The names are passed into the translated sentences, never written into them: the packaging renames every
/// "CodexBar" in the string tables, which would otherwise turn the attribution into one to Token Bar itself.
enum TokenBarAbout {
    static let upstreamAuthor = "Peter Steinberger"

    struct Link: Equatable {
        let icon: String
        let title: String
        let url: String
    }

    static func links() -> [Link] {
        [
            Link(
                icon: "chevron.left.slash.chevron.right",
                title: L("link_github"),
                url: ProjectLinks.tokenBarRepository),
            Link(
                icon: "exclamationmark.bubble",
                title: L("tokenbar_about_issues"),
                url: ProjectLinks.tokenBarIssues),
            Link(
                icon: "hand.raised",
                title: L("tokenbar_about_privacy"),
                url: ProjectLinks.tokenBarPrivacy),
            Link(
                icon: "doc.text",
                title: L("tokenbar_about_license"),
                url: ProjectLinks.tokenBarLicense),
            Link(
                icon: "arrow.triangle.branch",
                title: L("tokenbar_about_based_on", AppBrand.upstreamName, self.upstreamAuthor),
                url: ProjectLinks.upstreamRepository),
        ]
    }

    /// "Token Bar changes © 2026 the Token Bar contributors", also at the top of Acknowledgements.
    static func changesCopyright(appName: String = AppBrand.name) -> String {
        L("tokenbar_about_changes_copyright", appName)
    }

    static func footer(appName: String = AppBrand.name) -> String {
        [
            self.changesCopyright(appName: appName),
            // Upstream's own line: "© 2026 Peter Steinberger. MIT License."
            "\(AppBrand.upstreamName) \(L("copyright"))",
            L("tokenbar_about_not_affiliated", AppBrand.upstreamName),
        ].joined(separator: "\n")
    }
}

@MainActor
struct TokenBarAboutLinkRows: View {
    var body: some View {
        ForEach(TokenBarAbout.links(), id: \.url) { link in
            AboutLinkRow(icon: link.icon, title: link.title, url: link.url)
        }
    }
}

/// The notices a Token Bar build shows: CodexBar's own licence, which upstream's list of its dependencies has no
/// reason to carry, followed by that list. `Scripts/tokenbar_notices.py` writes the resource from `LICENSE`.
enum TokenBarNotices {
    static let resource = "TokenBarAcknowledgements"

    static func acknowledgements(
        bundle: Bundle = codexBarLocalizationResourceBundle(),
        thirdParty: [Acknowledgement] = Acknowledgement.load()) -> [Acknowledgement]
    {
        Acknowledgement.load(bundle: bundle, resource: self.resource) + thirdParty
    }
}

/// The places upstream code points at CodexBar itself, and what a Token Bar build does there instead.
enum TokenBarUpstreamPointers {
    /// The Homebrew updater reads CodexBar's cask and runs `brew upgrade --cask codexbar`.
    static func usesHomebrewUpdater(
        appBundleURL: URL,
        caskroomURLs: [URL] = InstallOrigin.caskroomURLs,
        isTokenBar: Bool = TokenBarFeatures.isEnabled) -> Bool
    {
        !isTokenBar && InstallOrigin.isHomebrewCask(appBundleURL: appBundleURL, caskroomURLs: caskroomURLs)
    }

    /// Settings → Advanced links the bundled CLI as `codexbar`, the name CodexBar's own CLI has.
    static func offersCLIInstall(isTokenBar: Bool = TokenBarFeatures.isEnabled) -> Bool {
        !isTokenBar
    }

    /// Some provider errors, written as literals that no string table holds, ask the user to update CodexBar.
    /// Only that advice is renamed: "Update CodexBar on that host" means a real CodexBar elsewhere.
    static func errorMessage(
        _ message: String,
        appName: String = AppBrand.name,
        isTokenBar: Bool = TokenBarFeatures.isEnabled) -> String
    {
        guard isTokenBar else { return message }
        return ["Update", "update"].reduce(message) { result, verb in
            ["or report", "and try again"].reduce(result) { text, ending in
                text.replacingOccurrences(
                    of: "\(verb) \(AppBrand.upstreamName) \(ending)",
                    with: "\(verb) \(appName) \(ending)")
            }
        }
    }
}
