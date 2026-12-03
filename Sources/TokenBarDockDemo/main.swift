import AppKit
import TokenBarDock

// Development harness for the Dock panel. Shows the panel with sample data so its look and
// placement can be checked without building the full app.
//
//   swift run --disable-sandbox TokenBarDockDemo [--tiles N] [--style glass|dark]
//       [--placement leading|trailing|free:0.5] [--providers N] [--seconds N] [--used] [--low]
//       [--weekly-only-claude]
//       [--over-fullscreen] [--no-stats] [--dock-tile-size N] [--match-dock-size]
//       [--widgets cpu,memory,network,...] [--world-clock-zone Asia/Tokyo]
//       [--agents idle|busy|many|ended|paused|reminder|timed|not-running|unreachable|format-changed|pause-failed|all]
//       [--no-attention] [--a11y reduce-motion,increase-contrast,reduce-transparency]
//       [--attention-tour <folder>] [--switch-agents-after SECONDS SAMPLE]
//       [--temperature-sample] [--temperature-tour <folder>]
//
// With only Command Line Tools installed, add `--build-system native` after `swift run`. `--dock-tile-size`
// previews another Dock size on the Dock's real edge, bottom or side. Usage numbers are sample data; the widget
// strip at the Dock's other end is live. The layout is printed once the panels have settled. `--agents` adds the
// Orca AGENTS section with a sample summary (fictitious workspaces); `all` steps through every sample, three seconds
// each, printing `agents=<name>` as each appears. Clicks on the section print the part that was hit and open a menu
// with the section's preview text.
//
// The usage panel turns amber (rose for failed or stopped agents) while agents need the user; `--no-attention` turns
// that off, and `--a11y` pretends the named system display settings are on. `--attention-tour <folder>` lays a plain
// light and dark backdrop behind the usage panel, saves screenshots of each severity, width and display setting to
// the folder, then quits.
//
// `--temperature-sample` shows a made-up week of temperature history; without it the demo records the live readings in
// memory only, never to a file. `--temperature-tour <folder>` uses the sample, saves screenshots of the widget strip,
// the widget menu and its Temperature History submenu to the folder, then quits.

struct DemoOptions {
    var tiles = 2
    var style = DockPanelStyle.glass
    var placement = DockPanelPlacement.dockTrailing
    var providerCount = 2
    var seconds: Double?
    var showsUsed = false
    var low = false
    var weeklyOnlyClaude = false
    var overFullScreen = false
    var showsStats = true
    /// Pretend the Dock uses this icon size, to preview other Dock sizes without changing the Dock.
    var dockTileSize: CGFloat?
    var matchesDockSize = false
    /// Widgets for the strip, in priority order.
    var widgets = DockWidgetKind.defaultOrder
    /// Zone for the world clock widget, as a `TimeZone` identifier.
    var worldClockZone = DockWorldClock.defaultTimeZoneIdentifier
    /// A sample for the AGENTS section, by name.
    var agents: DemoAgents?
    /// Step through every AGENTS sample.
    var cyclesAgents = false
    /// The highlight's look; nil turns the highlight off.
    var highlightsAttention = true
    var displayOptions: DockAttentionDisplayOptions?
    /// Where the attention tour saves its screenshots.
    var attentionTourFolder: String?
    /// Switches to another AGENTS sample once, after a delay: for measuring the panel before and after a change.
    var agentsSwitch: (after: Double, sample: DemoAgents)?
    /// Shows made-up temperature history instead of what this run records.
    var usesTemperatureSample = false
    /// Where the temperature tour saves its screenshots.
    var temperatureTourFolder: String?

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
            case "--weekly-only-claude": self.weeklyOnlyClaude = true
            case "--over-fullscreen": self.overFullScreen = true
            case "--no-stats": self.showsStats = false
            case "--dock-tile-size": self.dockTileSize = iterator.next().flatMap(Double.init).map { CGFloat($0) }
            case "--match-dock-size": self.matchesDockSize = true
            case "--agents":
                let name = iterator.next() ?? ""
                self.cyclesAgents = name == "all"
                self.agents = self.cyclesAgents ? DemoAgents.allCases.first : DemoAgents(rawValue: name)
                if self.agents == nil {
                    let names = DemoAgents.allCases.map(\.rawValue).joined(separator: ", ")
                    FileHandle.standardError.write(Data("Unknown agents sample \(name); use one of \(names)\n".utf8))
                }
            case "--no-attention": self.highlightsAttention = false
            case "--a11y":
                var options = DockAttentionDisplayOptions()
                for name in (iterator.next() ?? "").split(separator: ",") {
                    switch name {
                    case "reduce-motion": options.reduceMotion = true
                    case "increase-contrast": options.increaseContrast = true
                    case "reduce-transparency": options.reduceTransparency = true
                    default: FileHandle.standardError.write(Data("Unknown display option \(name)\n".utf8))
                    }
                }
                self.displayOptions = options
            case "--switch-agents-after":
                if let seconds = iterator.next().flatMap(Double.init),
                   let sample = iterator.next().flatMap(DemoAgents.init(rawValue:))
                {
                    self.agentsSwitch = (seconds, sample)
                }
            case "--attention-tour":
                self.attentionTourFolder = iterator.next()
                self.overFullScreen = true
                self.showsStats = false
            case "--temperature-sample": self.usesTemperatureSample = true
            case "--temperature-tour":
                self.temperatureTourFolder = iterator.next()
                self.usesTemperatureSample = true
                self.overFullScreen = true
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
    let options: DemoOptions
    let controller: DockPanelController
    private let statsController: DockPanelController
    private let statsMonitor = SystemStatsMonitor()
    private var attentionTour: AttentionTour?
    private var temperatureTour: TemperatureTour?
    /// In memory only: the demo never reads or writes the history file.
    private let temperatureRecorder = TemperatureRecorder(fileURL: nil)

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
        self.controller.highlightsAttention = options.highlightsAttention
        self.controller.attentionDisplayOptionsOverride = options.displayOptions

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
        self.controller.onAgentsClick = { [weak self] target in
            guard let self else { return }
            print("agentsClick=\(target)")
            self.controller.popUp(menu: self.agentsMenu(for: target))
        }
        self.controller.menuProvider = { [weak self] in
            self?.contextMenu()
        }
        self.controller.onPlacementChanged = { placement in
            print("placement=\(placement.storageValue)")
        }
        self.controller.show()

        if self.options.showsStats {
            self.temperatureRecorder.start()
            self.statsController.temperatureOverview = self.temperatureOverview
            self.statsMonitor.onUpdate = { [weak self] snapshot in
                guard let self else { return }
                self.statsController.systemStatsHistory = self.statsMonitor.history
                self.temperatureRecorder.record(snapshot.temperature, uptime: snapshot.uptime)
                self.statsController.temperatureOverview = self.temperatureOverview
                self.statsController.systemStats = snapshot
            }
            self.statsMonitor.start()
            self.statsController.onClick = { [weak self] in
                guard let self else { return }
                self.statsController.popUp(menu: self.statsMenu())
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
        if self.options.cyclesAgents {
            self.showAgentsSample(at: 0)
        }
        if let change = self.options.agentsSwitch {
            DispatchQueue.main.asyncAfter(deadline: .now() + change.after) { [weak self] in
                guard let self else { return }
                var snapshot = self.controller.snapshot
                snapshot.agents = change.sample.summary(now: Date())
                self.controller.snapshot = snapshot
                print("agents=\(change.sample.rawValue) attention=\(self.controller.attentionLevel)")
                fflush(stdout)
            }
        }
        if let folder = self.options.temperatureTourFolder {
            self.temperatureTour = TemperatureTour(
                panel: self.statsController,
                menu: { [weak self] in self?.statsMenu() ?? NSMenu() },
                folder: folder)
            self.temperatureTour?.start()
        }
        if let folder = self.options.attentionTourFolder {
            self.attentionTour = AttentionTour(delegate: self, folder: folder)
            self.attentionTour?.start()
        }

        if let seconds = self.options.seconds {
            DispatchQueue.main.asyncAfter(deadline: .now() + seconds) {
                NSApp.terminate(nil)
            }
        }
    }

    private var temperatureOverview: TemperatureOverview {
        self.options.usesTemperatureSample ? Self.sampleTemperatures(now: Date()) : self.temperatureRecorder.overview
    }

    private func statsMenu() -> NSMenu {
        SystemStatsMenu.make(
            snapshot: self.statsController.systemStats,
            calendar: self.statsController.calendar,
            temperature: self.temperatureOverview)
    }

    /// A made-up week: a hot afternoon today, a quiet day, a day without readings, and one that ran hot.
    private static func sampleTemperatures(now: Date) -> TemperatureOverview {
        let calendar = Calendar.current
        let samples: [(daysAgo: Int, peak: Double, hour: Int, minute: Int, warm: Double, hot: Double)] = [
            (0, 98.2, 14, 5, 26 * 60, 12 * 60),
            (1, 91.4, 16, 40, 4 * 60, 0),
            (2, 72.8, 11, 15, 0, 0),
            (4, 101.6, 15, 22, 71 * 60, 38 * 60),
            (5, 84.0, 9, 3, 0, 0),
            (6, 96.1, 20, 48, 9 * 60, 40),
        ]
        let days = samples.compactMap { sample -> TemperatureDay? in
            guard let date = calendar.date(byAdding: .day, value: -sample.daysAgo, to: now),
                  var at = calendar.date(bySettingHour: sample.hour, minute: sample.minute, second: 0, of: date)
            else { return nil }
            // Run in the morning, today's made-up afternoon has not happened yet.
            if at > now { at = max(calendar.startOfDay(for: now), now.addingTimeInterval(-3600)) }
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            return TemperatureDay(
                day: String(format: "%04d-%02d-%02d", parts.year ?? 0, parts.month ?? 0, parts.day ?? 0),
                peak: sample.peak,
                at: at,
                secondsAt90: sample.warm,
                secondsAt95: sample.hot)
        }
        return TemperatureOverview(history: TemperatureHistory(days: days))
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
        fflush(stdout)
    }

    private func sampleSnapshot() -> DockPanelSnapshot {
        let now = Date()
        let low = self.options.low
        let weeklyOnlyClaude = self.options.weeklyOnlyClaude
        let samples: [(id: String, name: String, color: NSColor, session: Double, weekly: Double)] = [
            ("codex", "Codex", NSColor(srgbRed: 73 / 255, green: 163 / 255, blue: 176 / 255, alpha: 1), 82, 41),
            ("claude", "Claude", NSColor(srgbRed: 204 / 255, green: 124 / 255, blue: 94 / 255, alpha: 1), 97, 61),
            ("gemini", "Gemini", NSColor(srgbRed: 171 / 255, green: 135 / 255, blue: 234 / 255, alpha: 1), 64, 88),
            ("cursor", "Cursor", NSColor(srgbRed: 0, green: 191 / 255, blue: 165 / 255, alpha: 1), 100, 73),
        ]
        let providers = samples.prefix(max(0, self.options.providerCount)).enumerated().map { index, sample in
            let reproducesCodex = weeklyOnlyClaude && sample.id == "codex"
            let session = DockUsageWindow(
                percentLeft: reproducesCodex ? 21 : (low && index == 0 ? 8 : sample.session),
                resetsAt: now.addingTimeInterval(weeklyOnlyClaude ? 6960 : 8040))
            let weekly = DockUsageWindow(
                percentLeft: reproducesCodex ? 72 : (low && index == 1 ? 19 : sample.weekly),
                resetsAt: now.addingTimeInterval(weeklyOnlyClaude ? 572_400 : 273_600))
            return DockProviderUsage(
                id: sample.id,
                name: sample.name,
                tint: sample.color,
                icon: Self.icon(named: sample.id),
                session: weeklyOnlyClaude && sample.id == "claude" ? nil : session,
                weekly: weekly,
                updatedAt: weeklyOnlyClaude ? now : nil)
        }
        return DockPanelSnapshot(
            providers: Array(providers),
            showsUsed: self.options.showsUsed,
            agents: self.options.agents?.summary(now: now))
    }

    private func showAgentsSample(at index: Int) {
        let sample = DemoAgents.allCases[index % DemoAgents.allCases.count]
        var snapshot = self.controller.snapshot
        snapshot.agents = sample.summary(now: Date())
        self.controller.snapshot = snapshot
        print("agents=\(sample.rawValue)")
        fflush(stdout)
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            self?.showAgentsSample(at: index + 1)
        }
    }

    /// Stands in for the app's Agents and pause menus: the section's preview text, one line per item.
    private func agentsMenu(for target: DockAgentsHitTarget) -> NSMenu {
        let menu = NSMenu()
        let title = switch target {
        case .agents: "Orca Agents"
        case .pauseButton: "Pause All Agents (demo)"
        case .resumeButton: "Resume All Agents (demo)"
        }
        menu.addItem(NSMenuItem(title: title, action: nil, keyEquivalent: ""))
        menu.addItem(.separator())
        if let agents = self.controller.snapshot.agents {
            for line in DockAgentsFormatting.summary(for: agents).split(separator: "\n") {
                menu.addItem(NSMenuItem(title: String(line), action: nil, keyEquivalent: ""))
            }
        }
        return menu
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

// The demo doubles as its own Dock reader helper, as the app does.
if DockBarHelper.runIfRequested() { exit(0) }
DockBarHelper.executableURL = Bundle.main.executableURL

let application = NSApplication.shared
let delegate = DemoDelegate(options: DemoOptions(arguments: CommandLine.arguments))
application.delegate = delegate
// Accessory: no Dock icon and no menu bar, just the panel.
application.setActivationPolicy(.accessory)
application.run()

// MARK: - Sample agents

/// Sample AGENTS summaries, one per state the section can show. Workspace names are fictitious.
enum DemoAgents: String, CaseIterable {
    case idle
    case busy
    case many
    /// Only failed and stopped agents the user has not looked at.
    case ended
    case paused
    case reminder
    case timed
    case notRunning = "not-running"
    case unreachable
    case formatChanged = "format-changed"
    case pauseFailed = "pause-failed"

    func summary(now: Date) -> DockAgentsSummary {
        func agent(_ kind: OrcaAgentKind, _ state: OrcaAgentState, _ workspace: String, minutes: Double)
            -> OrcaAgent
        {
            OrcaAgent(
                id: "demo-\(workspace)",
                kind: kind,
                state: state,
                since: now.addingTimeInterval(-minutes * 60),
                unread: true,
                surface: .chat,
                isOrchestrationWorker: false,
                workspace: OrcaWorkspaceRef(
                    displayName: workspace,
                    projectName: "Sample Project",
                    activationSelector: nil,
                    isFolderWorkspace: false))
        }
        let busy = [
            agent(.claude, .needsAnswer, "Harbor Lights", minutes: 3),
            agent(.codex, .needsApproval, "Paper Garden", minutes: 1),
        ]
        func summary(
            _ status: OrcaFeedStatus = .ready,
            active: Int = 7,
            peak: Int = 12,
            attention: [OrcaAgent] = [],
            pause: AgentPauseState = .running,
            age: TimeInterval = 0) -> DockAgentsSummary
        {
            DockAgentsSummary(
                status: status,
                activeCount: active,
                peakToday: peak,
                peakAt: now.addingTimeInterval(-2 * 3600),
                attention: attention,
                pause: pause,
                takenAt: now.addingTimeInterval(-age))
        }
        switch self {
        case .idle:
            return summary()
        case .busy:
            return summary(attention: busy)
        case .many:
            return summary(active: 14, peak: 21, attention: busy + [
                agent(.claude, .failed, "Quiet Orbit", minutes: 9),
                agent(.codex, .stopped, "Copper Kettle", minutes: 20),
            ])
        case .ended:
            return summary(active: 5, attention: [
                agent(.claude, .failed, "Quiet Orbit", minutes: 9),
                agent(.codex, .stopped, "Copper Kettle", minutes: 20),
            ])
        case .paused:
            return summary(pause: .paused(since: now.addingTimeInterval(-12 * 60), resumesAt: nil, agentCount: 9))
        case .reminder:
            return summary(pause: .paused(
                since: now.addingTimeInterval(-AgentPauseDuration.reminderAfter - 7 * 60),
                resumesAt: nil,
                agentCount: 9))
        case .timed:
            return summary(pause: .paused(
                since: now.addingTimeInterval(-14 * 60),
                resumesAt: now.addingTimeInterval(31 * 60),
                agentCount: 9))
        case .notRunning:
            return summary(.notRunning, active: 0)
        case .unreachable:
            return summary(.unreachable, attention: [busy[0]], age: 120)
        case .formatChanged:
            return summary(.formatChanged, active: 0, peak: 0)
        case .pauseFailed:
            return summary(pause: .failed(message: "Could not resume 2 agents. Try again from the pause menu."))
        }
    }
}
