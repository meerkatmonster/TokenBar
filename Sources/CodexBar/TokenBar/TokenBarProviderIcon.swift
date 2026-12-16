import AppKit
import CodexBarCore

@MainActor
enum TokenBarProviderIcon {
    /// Separate from the artwork cache so a build override cannot reuse a brand image.
    private static var cache: [String: NSImage] = [:]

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
}
