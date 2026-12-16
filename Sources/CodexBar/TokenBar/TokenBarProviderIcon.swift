import AppKit
import CodexBarCore
import CryptoKit

/// Official artwork, drawn as published: never a template, so no view can tint it, and the kit's black or white file
/// is chosen by the appearance it is drawn in.
final class TokenBarOfficialLogoImage: NSImage {}

@MainActor
enum TokenBarProviderIcon {
    /// Separate from the artwork cache so a build override cannot reuse a brand image.
    private static var cache: [String: NSImage] = [:]
    private static var officialCache: [TokenBarOfficialLogo: NSImage] = [:]

    /// The official artwork for a provider its owner's guidelines allow it for, otherwise the monogram.
    static func image(for provider: UsageProvider, bundle: Bundle) -> NSImage {
        if let logo = TokenBarOfficialLogo.logo(for: provider), let image = self.official(logo, bundle: bundle) {
            return image
        }
        return self.monogram(for: provider)
    }

    static func monogram(for provider: UsageProvider) -> NSImage {
        self.image(ProviderDescriptorRegistry.descriptor(for: provider).metadata.displayName)
    }

    /// Both files, or nil when either is missing or is not the published file byte for byte.
    static func official(_ logo: TokenBarOfficialLogo, bundle: Bundle) -> NSImage? {
        if let cached = self.officialCache[logo] { return cached }
        guard let onLight = self.load(logo.onLight, bundle: bundle),
              let onDark = self.load(logo.onDark, bundle: bundle)
        else { return nil }
        // The file scaled uniformly, never recoloured or reshaped. OpenAI's file is about half empty clear space, which
        // left the mark an unreadable dot in an icon slot, so (owner's decision, 16 December 2026) it is drawn larger
        // and its clear space is cut off at the slot's edge. See docs/token-bar.md, "Provider icons".
        let scale = Self.markScale(logo)
        let image = TokenBarOfficialLogoImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            let isDark = NSAppearance.currentDrawing().bestMatch(from: [.aqua, .darkAqua]) == .darkAqua
            let target = rect.insetBy(dx: -rect.width * (scale - 1) / 2, dy: -rect.height * (scale - 1) / 2)
            (isDark ? onDark : onLight).draw(in: target, from: .zero, operation: .sourceOver, fraction: 1)
            return true
        }
        image.isTemplate = false
        // Never reuse a rendering: the first draw (often a light menu) would otherwise fix the colour for every later
        // surface, such as the always-dark Dock panel.
        image.cacheMode = .never
        self.officialCache[logo] = image
        return image
    }

    /// How much larger than the slot the whole file is drawn. The Blossom's mark spans about 49% of its file
    /// (x 183–532 of 716), so 1.9 makes it fill about 93% of the slot, as the Claude symbol does.
    static func markScale(_ logo: TokenBarOfficialLogo) -> CGFloat {
        switch logo {
        case .openAIBlossom: 1.9
        case .claudeSpark: 1
        }
    }

    private static func load(_ file: TokenBarOfficialLogo.File, bundle: Bundle) -> NSImage? {
        guard let url = bundle.url(forResource: file.name, withExtension: file.fileExtension),
              let data = try? Data(contentsOf: url),
              SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == file.sha256
        else { return nil }
        return NSImage(data: data)
    }

    static func image(_ name: String) -> NSImage {
        let letters = TokenBarMonogram.initials(name)
        if let cached = self.cache[letters] { return cached }
        let image = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { rect in
            NSColor.black.setStroke()
            let outline = NSBezierPath(roundedRect: rect.insetBy(dx: 0.75, dy: 0.75), xRadius: 4, yRadius: 4)
            outline.lineWidth = 1.25
            outline.stroke()
            let text = NSAttributedString(string: letters, attributes: [
                .font: NSFont.systemFont(ofSize: 10, weight: .bold),
                .foregroundColor: NSColor.black,
            ])
            let size = text.size()
            let scale = min(1, 14 / max(1, size.width))
            let target = NSRect(
                x: rect.midX - size.width * scale / 2,
                y: rect.midY - size.height * scale / 2,
                width: size.width * scale,
                height: size.height * scale)
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            NSGraphicsContext.current?.cgContext.translateBy(x: target.minX, y: target.minY)
            NSGraphicsContext.current?.cgContext.scaleBy(x: scale, y: scale)
            text.draw(at: .zero)
            return true
        }
        image.isTemplate = true
        self.cache[letters] = image
        return image
    }

    static func resetCacheForTesting() {
        self.officialCache.removeAll()
    }
}
