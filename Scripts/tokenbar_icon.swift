// Renders Best Dock Energy's app icon ("The Regular") and the repository's social-preview banner from the SVG source.
// Run through Scripts/tokenbar_icon.sh, which regenerates every derived file; AppKit only, no dependencies.
//
//   swift Scripts/tokenbar_icon.swift png <svg> <out.png> <pixels>
//   swift Scripts/tokenbar_icon.swift banner <svg> <out.png>
import AppKit

func fail(_ message: String) -> Never {
    FileHandle.standardError.write(Data("ERROR: \(message)\n".utf8))
    exit(1)
}

func loadSVG(_ path: String) -> NSImage {
    guard let image = NSImage(contentsOf: URL(fileURLWithPath: path)) else { fail("Cannot load \(path)") }
    return image
}

/// Draws into an sRGB bitmap of the given pixel size, with AppKit's origin at the bottom left.
func render(width: Int, height: Int, to path: String, draw: (CGContext) -> Void) {
    guard let space = CGColorSpace(name: CGColorSpace.sRGB),
          let context = CGContext(
              data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)
    else { fail("Cannot create a \(width)×\(height) bitmap") }
    context.interpolationQuality = .high
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    draw(context)
    NSGraphicsContext.restoreGraphicsState()
    guard let image = context.makeImage() else { fail("Cannot finish \(path)") }
    let rep = NSBitmapImageRep(cgImage: image)
    guard let data = rep.representation(using: .png, properties: [:]) else { fail("Cannot encode \(path)") }
    do {
        try data.write(to: URL(fileURLWithPath: path), options: .atomic)
    } catch {
        fail("Cannot write \(path): \(error.localizedDescription)")
    }
}

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func renderIcon(svg: String, out: String, pixels: Int) {
    let image = loadSVG(svg)
    render(width: pixels, height: pixels, to: out) { _ in
        image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    }
}

/// 1280×640, GitHub's social-preview size: the icon under a soft spotlight, the name and one line beside it.
func renderBanner(svg: String, out: String) {
    let width = 1280, height = 640
    let icon = loadSVG(svg)
    render(width: width, height: height, to: out) { context in
        let bounds = NSRect(x: 0, y: 0, width: width, height: height)
        NSGradient(colors: [color(0x1E0C19), color(0x0B060A)])!.draw(in: bounds, angle: -90)

        // A warm pool of light behind the icon, echoing the spotlight in the artwork.
        let iconSize: CGFloat = 400
        let iconRect = NSRect(x: 92, y: (CGFloat(height) - iconSize) / 2 - 6, width: iconSize, height: iconSize)
        let glowCenter = CGPoint(x: iconRect.midX, y: iconRect.midY + 40)
        let glow = NSGradient(colors: [color(0xFFD27F, 0.20), color(0x8A2F52, 0.10), color(0x8A2F52, 0)])!
        glow.draw(fromCenter: glowCenter, radius: 0, toCenter: glowCenter, radius: 420, options: [])

        // The icon's own squircle has a margin; let it cast a soft shadow onto the backdrop.
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -14), blur: 36, color: NSColor.black.withAlphaComponent(0.55).cgColor)
        icon.draw(in: iconRect)
        context.restoreGState()

        let textX: CGFloat = 540
        let textWidth = CGFloat(width) - textX - 72
        var titleFontSize: CGFloat = 112
        var title: NSAttributedString
        repeat {
            title = NSAttributedString(string: "Best Dock Energy", attributes: [
                .font: NSFont.systemFont(ofSize: titleFontSize, weight: .bold),
                .foregroundColor: color(0xFFF6EC),
                .kern: -2.0,
            ])
            titleFontSize -= 2
        } while title.size().width > textWidth && titleFontSize > 48
        var taglineSize: CGFloat = 36
        var tagline: NSAttributedString
        repeat {
            tagline = NSAttributedString(string: "AI usage and agents, right beside your Dock", attributes: [
                .font: NSFont.systemFont(ofSize: taglineSize, weight: .medium),
                .foregroundColor: color(0xE7D3DA, 0.82),
            ])
            taglineSize -= 1
        } while tagline.size().width > textWidth && taglineSize > 20

        let titleSize = title.size()
        let gap: CGFloat = 30
        let rule: CGFloat = 4
        let blockHeight = titleSize.height + gap + rule + gap + tagline.size().height
        let top = (CGFloat(height) + blockHeight) / 2
        title.draw(at: NSPoint(x: textX - 4, y: top - titleSize.height))

        // A short gold rule between the name and the line, in the coin's colours.
        let ruleRect = NSRect(x: textX, y: top - titleSize.height - gap - rule, width: 96, height: rule)
        NSGradient(colors: [color(0xFFF3B0), color(0xF7C53C), color(0xC27F0C)])!
            .draw(in: NSBezierPath(roundedRect: ruleRect, xRadius: 2, yRadius: 2), angle: 0)

        tagline.draw(at: NSPoint(x: textX, y: ruleRect.minY - gap - tagline.size().height))
    }
}

let arguments = CommandLine.arguments
switch arguments.dropFirst().first {
case "png" where arguments.count == 5:
    guard let pixels = Int(arguments[4]), (16...2048).contains(pixels) else { fail("Invalid size \(arguments[4])") }
    renderIcon(svg: arguments[2], out: arguments[3], pixels: pixels)
case "banner" where arguments.count == 4:
    renderBanner(svg: arguments[2], out: arguments[3])
default:
    fail("Usage: tokenbar_icon.swift png <svg> <out.png> <pixels> | banner <svg> <out.png>")
}
