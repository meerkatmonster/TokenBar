import AppKit
import TokenBarDock

// Development harness for the Dock panel. Shows the panel with sample data so its look and
// placement can be checked without building the full app.
//
//   swift run --disable-sandbox TokenBarDockDemo [--tiles N] [--style glass|dark]
//       [--placement leading|trailing|free:0.5] [--providers N] [--seconds N] [--used] [--low]
//       [--over-fullscreen] [--no-stats] [--dock-tile-size N] [--match-dock-size]
//       [--widgets cpu,memory,network,...] [--world-clock-zone Asia/Tokyo]
//
// With only Command Line Tools installed, add `--build-system native` after `swift run`. `--dock-tile-size`
// previews another Dock size on the Dock's real edge, bottom or side. Usage numbers are sample data; the widget
// strip at the Dock's other end is live. The layout is printed once the panels have settled.

struct DemoOptions {
    var tiles = 2
    var style = DockPanelStyle.glass
    var placement = DockPanelPlacement.dockTrailing
    var providerCount = 2
    var seconds: Double?
    var showsUsed = false
    var low = false
    var overFullScreen = false
    var showsStats = true
    /// Pretend the Dock uses this icon size, to preview other Dock sizes without changing the Dock.
    var dockTileSize: CGFloat?
    var matchesDockSize = false
    /// Widgets for the strip, in priority order.
    var widgets = DockWidgetKind.defaultOrder
    /// Zone for the world clock widget, as a `TimeZone` identifier.
    var worldClockZone = DockWorldClock.defaultTimeZoneIdentifier

    init(arguments: [String]) {
        var iterator = arguments.dropFirst().makeIterator()
        while let argument = iterator.next() {
            switch argument {
            case "--tiles": self.tiles = iterator.next().flatMap(Int.init) ?? self.tiles
            case "--style": self.style = iterator.next().flatMap(DockPanelStyle.init(rawValue:)) ?? self.style
            case "--placement":
                self.placement = iterator.next().flatMap(DockPanelPlacement.init(storageValue:)) ?? self.placement
            case "--providers": self.providerCount = iterator.next().flatMap(Int.init) ?? self.providerCount
            case "--seconds": self.seconds = iterator.next().flatMap(Double.init)
            case "--used": self.showsUsed = true
            case "--low": self.low = true
            case "--over-fullscreen": self.overFullScreen = true
            case "--no-stats": self.showsStats = false
            case "--dock-tile-size": self.dockTileSize = iterator.next().flatMap(Double.init).map { CGFloat($0) }
            case "--match-dock-size": self.matchesDockSize = true
            case "--widgets":
                self.widgets = (iterator.next() ?? "").split(separator: ",")
                    .compactMap { DockWidgetKind(rawValue: String($0)) }
            case "--world-clock-zone":
                let zone = iterator.next() ?? ""
                if DockWorldClock.isValid(zone) {
                    self.worldClockZone = zone
                } else {
                    FileHandle.standardError.write(Data("Unknown time zone \(zone); using UTC\n".utf8))
                }
            default: FileHandle.standardError.write(Data("Ignoring unknown argument \(argument)\n".utf8))
            }
        }
    }
}

@MainActor
final class DemoDelegate: NSObject, NSApplicationDelegate {
    private let options: DemoOptions
    private let controller: DockPanelController
    private let statsController: DockPanelController
    private let statsMonitor = SystemStatsMonitor()

    init(options: DemoOptions) {
        self.options = options
        let configuration = DockPanelConfiguration(
            widthInTiles: options.tiles,
            placement: options.placement,
            style: options.style,
            showsOverFullScreenApps: options.overFullScreen,
            // Two panels share the Dock, one per end.
            allowsAlternateEnd: !options.showsStats,
            minimumTileSize: options.matchesDockSize ? 0 : DockPanelConfiguration.readableTileSize)
        self.controller = DockPanelController(content: .usage, configuration: configuration)

        var statsConfiguration = configuration
        statsConfiguration.placement = options.placement == .dockLeading ? .dockTrailing : .dockLeading
        statsConfiguration.allowsAlternateEnd = false
        statsConfiguration.widgetKinds = options.widgets
        statsConfiguration.worldClockTimeZoneIdentifier = options.worldClockZone
        self.statsController = DockPanelController(content: .widgets, configuration: statsConfiguration)

        if let tileSize = options.dockTileSize {
            // Simulate a Dock of that size, centred on the real Dock's edge. Reuses the shared monitor's last
            // reading (the screen and the edge) rather than reading the Dock again on every layout.
            let simulated: @MainActor () -> DockGeometry? = {
                DockGeometryMonitor.shared.geometry?.simulatingDock(tileSize: tileSize)
            }
            self.controller.geometryProvider = simulated
            self.statsController.geometryProvider = simulated
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        self.controller.snapshot = self.sampleSnapshot()
        self.controller.onClick = { [weak self] in
            guard let self else { return }
            self.controller.popUp(menu: self.detailMenu())
        }
        self.controller.menuProvider = { [weak self] in
            self?.contextMenu()
        }
        self.controller.onPlacementChanged = { placement in
            print("placement=\(placement.storageValue)")
        }
        self.controller.show()

        if self.options.showsStats {
            self.statsMonitor.onUpdate = { [weak self] snapshot in
                guard let self else { return }
                self.statsController.systemStatsHistory = self.statsMonitor.history
                self.statsController.systemStats = snapshot
            }
            self.statsMonitor.start()
            self.statsController.onClick = { [weak self] in
                guard let self else { return }
                self.statsController.popUp(menu: SystemStatsMenu.make(
                    snapshot: self.statsController.systemStats,
                    calendar: self.statsController.calendar))
            }
            self.statsController.menuProvider = { [weak self] in
                self?.contextMenu()
            }
            self.statsController.show()
            // The demo has no calendar permission, so it shows sample events.
            let now = Date()
            self.statsController.calendar = DockCalendarSnapshot(access: .granted, events: [
                DockCalendarEvent(
                    title: "Design review with the platform team",
                    start: now.addingTimeInterval(25 * 60),
                    end: now.addingTimeInterval(70 * 60)),
                DockCalendarEvent(
                    title: "1:1",
                    start: now.addingTimeInterval(3 * 3600),
                    end: now.addingTimeInterval(3.5 * 3600)),
            ])
        }
        self.logLayoutOnceSettled()

        if let seconds = self.options.seconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                NSApp.terminate(nil)
            }
        }
    }

    /// The panels lay out once the Dock's geometry has been read, which happens off the main thread after
    /// `show()`. Wait for that first layout, and for the frames to stop moving, before reporting them.
    private func logLayoutOnceSettled(previous: [CGRect] = [], deadline: Date = Date().addingTimeInterval(5)) {
        let controllers = self.options.showsStats ? [self.controller, self.statsController] : [self.controller]
        let frames = controllers.map(\.frame)
        let laidOut = controllers.allSatisfy { $0.geometry != nil }
        guard (laidOut && frames == previous) || Date() >= deadline else {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                self?.logLayoutOnceSettled(previous: frames, deadline: deadline)
            }
            return
        }
        if !laidOut {
            print("layout=pending (no Dock geometry after 5 s)")
        }
        let geometry = self.controller.geometry
        print("panelFrame=\(self.controller.frame)")
        if self.options.showsStats {
            print("statsFrame=\(self.statsController.frame)")
            print("visibleWidgets=\(self.statsController.visibleWidgetKinds.map(\.rawValue).joined(separator: ","))")
        }
        print("dockBarFrame=\(geometry?.dockBarFrame.map { "\($0)" } ?? "unknown")")
        print("accessibilityTrusted=\(DockAccessibility.isTrusted)")
        print("tileSize=\(geometry?.preferences.tileSize ?? 0) edge=\(geometry?.preferences.edge.rawValue ?? "?")")
    }

    private func sampleSnapshot() -> DockPanelSnapshot {
        let now = Date()
        let low = self.options.low
        let samples: [(id: String, name: String, color: NSColor, session: Double, weekly: Double)] = [
            ("codex", "Codex", NSColor(srgbRed: 73 / 255, green: 163 / 255, blue: 176 / 255, alpha: 1), 82, 41),
            ("claude", "Claude", NSColor(srgbRed: 204 / 255, green: 124 / 255, blue: 94 / 255, alpha: 1), 97, 61),
            ("gemini", "Gemini", NSColor(srgbRed: 171 / 255, green: 135 / 255, blue: 234 / 255, alpha: 1), 64, 88),
            ("cursor", "Cursor", NSColor(srgbRed: 0, green: 191 / 255, blue: 165 / 255, alpha: 1), 100, 73),
        ]
        let providers = samples.prefix(max(0, self.options.providerCount)).enumerated().map { index, sample in
            DockProviderUsage(
                id: sample.id,
                name: sample.name,
                tint: sample.color,
                icon: Self.icon(named: sample.id),
                session: DockUsageWindow(
                    percentLeft: low && index == 0 ? 8 : sample.session,
                    resetsAt: now.addingTimeInterval(2 * 3600 + 14 * 60)),
                weekly: DockUsageWindow(
                    percentLeft: low && index == 1 ? 19 : sample.weekly,
                    resetsAt: now.addingTimeInterval(3 * 86400 + 4 * 3600)))
        }
        return DockPanelSnapshot(providers: Array(providers), showsUsed: self.options.showsUsed)
    }

    /// Borrows the app's provider glyphs when run from the repository root.
    private static func icon(named id: String) -> NSImage? {
        let url = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            .appendingPathComponent("Sources/CodexBar/Resources/ProviderIcon-\(id).svg")
        guard let image = NSImage(contentsOf: url) else { return nil }
        image.isTemplate = true
        return image
    }

    private func detailMenu() -> NSMenu {
        let menu = NSMenu()
        for line in DockUsageFormatting.summary(for: self.controller.snapshot).split(separator: "\n") {
            menu.addItem(NSMenuItem(title: String(line), action: nil, keyEquivalent: ""))
        }
        return menu
    }

    private func contextMenu() -> NSMenu {
        let menu = NSMenu()
        for tiles in DockPanelConfiguration.widthRange {
            let item = self.item("\(tiles) icons wide") { $0.widthInTiles = tiles }
            item.state = self.controller.configuration.widthInTiles == tiles ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        menu.addItem(self.item("Left of Dock") { $0.placement = .dockLeading })
        menu.addItem(self.item("Right of Dock") { $0.placement = .dockTrailing })
        menu.addItem(.separator())
        for style in DockPanelStyle.allCases {
            let item = self.item("\(style.rawValue.capitalized) style") { $0.style = style }
            item.state = self.controller.configuration.style == style ? .on : .off
            menu.addItem(item)
        }
        menu.addItem(.separator())
        let quit = NSMenuItem(title: "Quit Demo", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "")
        menu.addItem(quit)
        return menu
    }

    private func item(_ title: String, change: @escaping (inout DockPanelConfiguration) -> Void) -> NSMenuItem {
        ClosureMenuItem(title: title) { [weak self] in
            guard let self else { return }
            var configuration = self.controller.configuration
            change(&configuration)
            self.controller.configuration = configuration
            self.statsController.configuration.style = configuration.style
        }
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(self.fire), keyEquivalent: "")
        self.target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func fire() {
        self.handler()
    }
}

let application = NSApplication.shared
let delegate = DemoDelegate(options: DemoOptions(arguments: CommandLine.arguments))
application.delegate = delegate
// Accessory: no Dock icon and no menu bar, just the panel.
application.setActivationPolicy(.accessory)
application.run()
