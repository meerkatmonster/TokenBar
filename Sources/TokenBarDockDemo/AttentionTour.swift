import AppKit
import TokenBarDock

/// Steps the usage panel through every attention look, severity and width over a light and a dark backdrop, and
/// saves a screenshot of each to a folder. Only the panel and its backdrop are captured, never the rest of the
/// screen.
@MainActor
final class AttentionTour {
    private weak var delegate: DemoDelegate?
    private let folder: URL
    private var backdrop: NSWindow?
    private var steps: [(wait: TimeInterval, action: () -> Void)] = []

    init(delegate: DemoDelegate, folder: String) {
        self.delegate = delegate
        self.folder = URL(fileURLWithPath: folder, isDirectory: true)
    }

    func start() {
        try? FileManager.default.createDirectory(at: self.folder, withIntermediateDirectories: true)
        self.plan()
        // Wait for the first layout.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in self?.next() }
    }

    private func next() {
        guard !self.steps.isEmpty else {
            print("tour=done")
            fflush(stdout)
            NSApp.terminate(nil)
            return
        }
        let step = self.steps.removeFirst()
        step.action()
        DispatchQueue.main.asyncAfter(deadline: .now() + step.wait) { [weak self] in self?.next() }
    }

    private var controller: DockPanelController? {
        self.delegate?.controller
    }

    // MARK: - Plan

    private func plan() {
        let settle: TimeInterval = 1.6
        for backdrop in Backdrop.allCases {
            self.step(0.6) { self.showBackdrop(backdrop) }
            for tiles in [6, 3, 2] {
                self.step(settle) {
                    self.set(tiles: tiles, agents: .idle, style: .standard, options: nil)
                }
                self.step(0.2) { self.capture("\(backdrop.rawValue)-\(tiles)w-normal") }
                for style in DockAttentionStyle.allCases {
                    self.step(settle) { self.set(tiles: tiles, agents: .busy, style: style, options: nil) }
                    self.step(0.2) { self.capture("\(backdrop.rawValue)-\(tiles)w-\(style.rawValue)-needs-you") }
                    self.step(settle) { self.set(tiles: tiles, agents: .ended, style: style, options: nil) }
                    self.step(0.2) { self.capture("\(backdrop.rawValue)-\(tiles)w-\(style.rawValue)-ended") }
                    self.step(settle) { self.set(tiles: tiles, agents: .idle, style: style, options: nil) }
                }
            }
            // The accessibility adjustments, at the middle width.
            let adjustments: [(name: String, options: DockAttentionDisplayOptions)] = [
                ("increase-contrast", DockAttentionDisplayOptions(increaseContrast: true)),
                ("reduce-transparency", DockAttentionDisplayOptions(reduceTransparency: true)),
            ]
            for adjustment in adjustments {
                for style in DockAttentionStyle.allCases {
                    self.step(settle) {
                        self.set(tiles: 3, agents: .busy, style: style, options: adjustment.options)
                    }
                    self.step(0.2) {
                        self.capture("\(backdrop.rawValue)-3w-\(style.rawValue)-needs-you-\(adjustment.name)")
                    }
                    self.step(settle) {
                        self.set(tiles: 3, agents: .idle, style: style, options: adjustment.options)
                    }
                }
            }
            // Halfway through the fade in, to show the transition.
            for style in DockAttentionStyle.allCases {
                self.step(DockAttentionTransition.duration * 0.5) {
                    self.set(tiles: 3, agents: .busy, style: style, options: DockAttentionDisplayOptions())
                }
                self.step(settle) { self.capture("\(backdrop.rawValue)-3w-\(style.rawValue)-mid-fade") }
                self.step(settle) {
                    self.set(tiles: 3, agents: .idle, style: style, options: DockAttentionDisplayOptions())
                }
            }
        }
    }

    private func step(_ wait: TimeInterval, _ action: @escaping () -> Void) {
        self.steps.append((wait, action))
    }

    private func set(tiles: Int, agents: DemoAgents, style: DockAttentionStyle, options: DockAttentionDisplayOptions?) {
        guard let controller else { return }
        // Style and options first, so the agents change below makes the one fade.
        controller.highlightsAttention = true
        controller.attentionStyle = style
        controller.attentionDisplayOptionsOverride = options ?? DockAttentionDisplayOptions()
        if controller.configuration.widthInTiles != tiles {
            controller.configuration.widthInTiles = tiles
        }
        var snapshot = controller.snapshot
        snapshot.agents = agents.summary(now: Date())
        controller.snapshot = snapshot
        // The panel may have moved or resized.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in self?.placeBackdrop() }
    }

    // MARK: - Backdrop

    enum Backdrop: String, CaseIterable {
        case dark
        case light
    }

    private func showBackdrop(_ kind: Backdrop) {
        let window = self.backdrop ?? {
            let window = NSWindow(contentRect: .zero, styleMask: [.borderless], backing: .buffered, defer: false)
            window.isOpaque = true
            window.hasShadow = false
            window.ignoresMouseEvents = true
            window.level = NSWindow.Level(rawValue: Int(CGWindowLevelForKey(.dockWindow)))
            window.collectionBehavior = [.canJoinAllSpaces, .stationary, .fullScreenAuxiliary, .ignoresCycle]
            window.isReleasedWhenClosed = false
            self.backdrop = window
            return window
        }()
        let view = BackdropView(kind: kind)
        window.contentView = view
        self.placeBackdrop()
    }

    private func placeBackdrop() {
        guard let backdrop, let controller else { return }
        backdrop.setFrame(controller.frame.insetBy(dx: -44, dy: -30), display: true)
        // Directly beneath the demo panel, above anything else at the Dock's level.
        if let panel = NSApp.windows.first(where: { $0.title == "Token Bar Usage" }) {
            backdrop.order(.below, relativeTo: panel.windowNumber)
        } else {
            backdrop.orderFrontRegardless()
        }
    }

    // MARK: - Capture

    private func capture(_ name: String) {
        guard let controller, let main = NSScreen.screens.first else { return }
        let frame = controller.frame.insetBy(dx: -18, dy: -14)
        // screencapture takes points from the main display's top-left corner.
        let region = "\(Int(frame.minX)),\(Int(main.frame.maxY - frame.maxY)),\(Int(frame.width)),\(Int(frame.height))"
        let url = self.folder.appendingPathComponent("\(name).png")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-R", region, url.path]
        do {
            try process.run()
            process.waitUntilExit()
            print("captured=\(url.path) level=\(controller.attentionLevel)")
        } catch {
            print("capture failed: \(error)")
        }
        fflush(stdout)
    }
}

/// A plain stand-in for a light or a dark wallpaper.
private final class BackdropView: NSView {
    let kind: AttentionTour.Backdrop

    init(kind: AttentionTour.Backdrop) {
        self.kind = kind
        super.init(frame: .zero)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    override func draw(_ dirtyRect: NSRect) {
        let colors: [NSColor] = switch self.kind {
        case .light: [
                NSColor(srgbRed: 0.80, green: 0.88, blue: 0.97, alpha: 1),
                NSColor(srgbRed: 0.97, green: 0.93, blue: 0.86, alpha: 1),
            ]
        case .dark: [
                NSColor(srgbRed: 0.07, green: 0.08, blue: 0.15, alpha: 1),
                NSColor(srgbRed: 0.16, green: 0.11, blue: 0.24, alpha: 1),
            ]
        }
        NSGradient(colors: colors)?.draw(in: self.bounds, angle: 20)
        // A soft shape, so the glass has something to refract.
        let blob = NSColor(srgbRed: 0.35, green: 0.55, blue: 0.85, alpha: self.kind == .light ? 0.35 : 0.3)
        blob.setFill()
        NSBezierPath(ovalIn: CGRect(
            x: self.bounds.width * 0.55,
            y: -self.bounds.height * 0.3,
            width: self.bounds.width * 0.5,
            height: self.bounds.height * 1.1)).fill()
    }
}
