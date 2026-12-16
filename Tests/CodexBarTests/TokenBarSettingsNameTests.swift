import CodexBarCore
import Foundation
import Testing

/// Messages that send the user to System Settings name the app as System Settings lists it: Best Dock Energy in a
/// fork build, CodexBar in any other build.
struct TokenBarSettingsNameTests {
    private static var forkInfo: [String: Any] {
        [
            "CFBundleDisplayName": "Best Dock Energy",
            "CFBundleName": "Best Dock Energy",
            TokenBarBuild.infoKey: true,
        ]
    }

    @Test
    func `a fork build and its bundled helpers use the app's display name`() {
        let app = URL(fileURLWithPath: "/Applications/Best Dock Energy.app")
        for executable in ["Contents/MacOS/CodexBar", "Contents/Helpers/CodexBarCLI"] {
            let name = TokenBarBuild.appName(
                isTokenBar: true,
                executableURL: app.appendingPathComponent(executable),
                appInfoDictionary: { $0.lastPathComponent == app.lastPathComponent ? Self.forkInfo : nil })
            #expect(name == "Best Dock Energy", "\(executable)")
        }
    }

    @Test
    func `upstream builds and loose executables keep CodexBar`() {
        let app = URL(fileURLWithPath: "/Applications/Best Dock Energy.app/Contents/MacOS/CodexBar")
        #expect(TokenBarBuild.appName(isTokenBar: false, executableURL: app, appInfoDictionary: { _ in Self.forkInfo })
            == "CodexBar")
        let loose = URL(fileURLWithPath: "/usr/local/bin/codexbar")
        #expect(TokenBarBuild.appName(isTokenBar: true, executableURL: loose, appInfoDictionary: { _ in Self.forkInfo })
            == "CodexBar")
        #expect(TokenBarBuild.appName(isTokenBar: true, executableURL: app, appInfoDictionary: { _ in [:] })
            == "CodexBar")
    }

    @Test
    func `upstream's Full Disk Access messages are unchanged outside a fork build`() {
        TokenBarBuild.withOverrideForTesting(false) {
            #expect(TokenBarBuild.appName == "CodexBar")
            #expect(OllamaUsageError.safariCookieAccessDenied.errorDescription
                == "Safari cookies need Full Disk Access for CodexBar (System Settings > Privacy & Security).")
        }
    }

    @Test
    func `the menu bar visibility alert is in the string tables the packaging renames`() throws {
        let root = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let table = try String(
            contentsOf: root.appendingPathComponent("Sources/CodexBar/Resources/en.lproj/Localizable.strings"),
            encoding: .utf8)
        #expect(table.contains("\"CodexBar can't show its menu bar icon\" = "))
        #expect(table.contains("Open Menu Bar settings and turn CodexBar on.\" = "))
    }
}
