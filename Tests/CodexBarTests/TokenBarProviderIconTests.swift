import AppKit
import CodexBarCore
import CryptoKit
import Foundation
import Testing
@testable import CodexBar
@testable import CodexBarCLI

struct TokenBarProviderIconTests {
    private static let officialProviders: Set<UsageProvider> = [.codex, .openai, .claude, .claudeplatform]

    @Test
    func `initials use whole characters and ignore punctuation`() {
        #expect(TokenBarMonogram.initials("Claude") == "CL")
        #expect(TokenBarMonogram.initials("OpenAI API") == "OA")
        #expect(TokenBarMonogram.initials(" v0 ") == "V0")
        #expect(TokenBarMonogram.initials("字") == "字")
        #expect(TokenBarMonogram.initials("...") == "?")
    }

    @Test
    func `only OpenAI's services and the Claude family are allowlisted for official artwork`() {
        let allowed = Set(UsageProvider.allCases.filter { TokenBarOfficialLogo.logo(for: $0) != nil })
        #expect(allowed == Self.officialProviders)
        #expect(TokenBarOfficialLogo.logo(for: .claude) == .claudeSpark)
        #expect(TokenBarOfficialLogo.logo(for: .claudeplatform) == .claudeSpark)
        #expect(TokenBarOfficialLogo.logo(for: .codex) == .openAIBlossom)
        #expect(TokenBarOfficialLogo.logo(for: .azureopenai) == nil)
    }

    @Test
    func `the bundled and embedded files are the published files byte for byte`() throws {
        let resources = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources/CodexBar/Resources/TokenBar")
        #expect(TokenBarOfficialLogo.allFiles.count == 3)
        #expect(Set(TokenBarOfficialLogoData.base64ByFileName.keys) == Set(TokenBarOfficialLogo.allFiles.map(\.name)))
        for file in TokenBarOfficialLogo.allFiles {
            let data = try Data(contentsOf: resources.appendingPathComponent("\(file.name).\(file.fileExtension)"))
            #expect(Self.sha256(data) == file.sha256, "\(file.name)")
            let embedded = try #require(TokenBarOfficialLogoData.base64ByFileName[file.name].flatMap {
                Data(base64Encoded: $0)
            })
            #expect(embedded == data, "\(file.name)")
        }
    }

    @Test
    func `upstream's dashboard gets no official logo URLs`() {
        // Upstream's generated table does not carry the official files, so nothing changes there.
        #expect(TokenBarWebLogos.urls().isEmpty)
        #expect(TokenBarWebLogos.json() == "{}")
        let html = String(decoding: CLIServeWebUI.response().body, as: UTF8.self)
        #expect(!html.contains("__PROVIDER_LOGO_URLS__"))
        #expect(html.contains("const providerLogoURLs = {};"))
    }

    #if DEBUG
    @Test
    @MainActor
    func `Token Bar draws official artwork for the allowlist and monograms for the rest`() throws {
        TokenBarProviderIcon.resetCacheForTesting()
        let upstream = try TokenBarBuild.withOverrideForTesting(false) {
            try #require(ProviderBrandIcon.image(for: .codex, style: .brand))
        }
        #expect(!upstream.isTemplate)
        #expect(!(upstream is TokenBarOfficialLogoImage))
        TokenBarBuild.withOverrideForTesting(true) {
            for provider in UsageProvider.allCases {
                let monogram = TokenBarProviderIcon.monogram(for: provider)
                #expect(monogram.isTemplate)
                #expect(ProviderBrandIcon.menuBarImage(for: provider) === monogram, "\(provider)")
                for style in [ProviderBrandIcon.Style.monochrome, .brand] {
                    let image = ProviderBrandIcon.image(for: provider, style: style)
                    if Self.officialProviders.contains(provider) {
                        #expect(image is TokenBarOfficialLogoImage, "\(provider)")
                        #expect(image?.isTemplate == false, "\(provider)")
                    } else {
                        #expect(image === monogram, "\(provider)")
                    }
                }
            }
        }
        TokenBarBuild.withOverrideForTesting(false) {
            #expect(ProviderBrandIcon.image(for: .codex, style: .brand) === upstream)
            #expect(ProviderBrandIcon.menuBarImage(for: .codex) === ProviderBrandIcon.image(for: .codex))
        }
    }

    @Test
    @MainActor
    func `official artwork is the kit's black file on light and white file on dark`() throws {
        TokenBarProviderIcon.resetCacheForTesting()
        let image = try #require(TokenBarProviderIcon.official(.openAIBlossom, bundle: ProviderBrandIcon.resourceBundle))
        let light = try #require(Self.darkestAndLightest(image, appearance: .aqua))
        let dark = try #require(Self.darkestAndLightest(image, appearance: .darkAqua))
        #expect(light.darkest < 0.1)
        #expect(light.lightest < 0.1)
        #expect(dark.darkest > 0.9)
        #expect(dark.lightest > 0.9)
    }

    @Test
    @MainActor
    func `a light rendering is not reused when the same logo is later drawn on dark`() throws {
        TokenBarProviderIcon.resetCacheForTesting()
        let image = try #require(TokenBarProviderIcon.official(.openAIBlossom, bundle: ProviderBrandIcon.resourceBundle))
        #expect(image.cacheMode == .never)
        // A light menu draws it first, then the always-dark Dock panel, both at the icon's Retina size.
        let light = try #require(Self.darkestAndLightest(image, appearance: .aqua, pixels: 36))
        let dark = try #require(Self.darkestAndLightest(image, appearance: .darkAqua, pixels: 36))
        #expect(light.lightest < 0.1)
        #expect(dark.darkest > 0.9)
    }

    @Test
    @MainActor
    func `the OpenAI mark fills most of its slot`() throws {
        TokenBarProviderIcon.resetCacheForTesting()
        let image = try #require(TokenBarProviderIcon.official(.openAIBlossom, bundle: ProviderBrandIcon.resourceBundle))
        let span = try #require(Self.opaqueSpan(image, appearance: .darkAqua, pixels: 72))
        // The file's own clear space would leave the mark under half the slot.
        #expect(span > 58, "mark spans \(span) of 72 pixels")
        #expect(span <= 72)
    }

    @Test
    @MainActor
    func `the Claude symbol is the kit's single Clay file on light and dark`() throws {
        TokenBarProviderIcon.resetCacheForTesting()
        let image = try #require(TokenBarProviderIcon.official(.claudeSpark, bundle: ProviderBrandIcon.resourceBundle))
        #expect(!image.isTemplate)
        #expect(TokenBarOfficialLogo.claudeSpark.onLight == TokenBarOfficialLogo.claudeSpark.onDark)
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            let clay = try #require(Self.opaqueColour(image, appearance: appearance))
            // #D97757 as published, never tinted.
            #expect(abs(clay.red - 0xD9 / 255) < 0.03 && abs(clay.green - 0x77 / 255) < 0.03, "\(appearance)")
            #expect(abs(clay.blue - 0x57 / 255) < 0.03, "\(appearance)")
        }
    }

    @Test
    @MainActor
    func `a missing or altered file falls back to the monogram`() throws {
        TokenBarProviderIcon.resetCacheForTesting()
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let bundle = try #require(Bundle(path: folder.path))
        #expect(TokenBarProviderIcon.official(.openAIBlossom, bundle: bundle) == nil)
        for file in TokenBarOfficialLogo.allFiles {
            let recoloured = Data(#"<svg xmlns="http://www.w3.org/2000/svg"><path fill="teal"/></svg>"#.utf8)
            try recoloured.write(to: folder.appendingPathComponent("\(file.name).\(file.fileExtension)"))
        }
        #expect(TokenBarProviderIcon.official(.openAIBlossom, bundle: bundle) == nil)
        #expect(TokenBarProviderIcon.official(.claudeSpark, bundle: bundle) == nil)
        #expect(TokenBarProviderIcon.image(for: .codex, bundle: bundle) === TokenBarProviderIcon.monogram(for: .codex))
        #expect(TokenBarProviderIcon.image(for: .claude, bundle: bundle) === TokenBarProviderIcon.monogram(for: .claude))
        TokenBarProviderIcon.resetCacheForTesting()
    }
    #endif

    private static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// The colour of a fully opaque pixel drawn under an appearance, in sRGB.
    @MainActor
    private static func opaqueColour(
        _ image: NSImage,
        appearance: NSAppearance.Name) -> (red: CGFloat, green: CGFloat, blue: CGFloat)?
    {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: 72, pixelsHigh: 72, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap),
            let named = NSAppearance(named: appearance)
        else { return nil }
        named.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: NSRect(x: 0, y: 0, width: 72, height: 72))
            NSGraphicsContext.restoreGraphicsState()
        }
        for x in 0..<72 {
            for y in 0..<72 {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB),
                      color.alphaComponent > 0.99 else { continue }
                return (color.redComponent, color.greenComponent, color.blueComponent)
            }
        }
        return nil
    }

    /// Width in pixels between the leftmost and rightmost visible (alpha > 0.5) pixels drawn under an appearance.
    @MainActor
    private static func opaqueSpan(_ image: NSImage, appearance: NSAppearance.Name, pixels: Int) -> Int? {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap),
            let named = NSAppearance(named: appearance)
        else { return nil }
        named.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
            NSGraphicsContext.restoreGraphicsState()
        }
        var columns: [Int] = []
        for x in 0..<pixels where (0..<pixels).contains(where: { (bitmap.colorAt(x: x, y: $0)?.alphaComponent ?? 0) > 0.5 }) {
            columns.append(x)
        }
        guard let first = columns.first, let last = columns.last else { return nil }
        return last - first + 1
    }

    /// Luminance of the darkest and lightest opaque pixels drawn under an appearance.
    @MainActor
    private static func darkestAndLightest(
        _ image: NSImage,
        appearance: NSAppearance.Name,
        pixels: Int = 72) -> (darkest: CGFloat, lightest: CGFloat)?
    {
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
            let context = NSGraphicsContext(bitmapImageRep: bitmap),
            let named = NSAppearance(named: appearance)
        else { return nil }
        named.performAsCurrentDrawingAppearance {
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = context
            image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
            NSGraphicsContext.restoreGraphicsState()
        }
        var darkest: CGFloat = 1
        var lightest: CGFloat = 0
        var opaque = 0
        for x in 0..<pixels {
            for y in 0..<pixels {
                guard let color = bitmap.colorAt(x: x, y: y), color.alphaComponent > 0.99 else { continue }
                opaque += 1
                let luminance = (color.redComponent + color.greenComponent + color.blueComponent) / 3
                darkest = min(darkest, luminance)
                lightest = max(lightest, luminance)
            }
        }
        return opaque > 0 ? (darkest, lightest) : nil
    }
}
