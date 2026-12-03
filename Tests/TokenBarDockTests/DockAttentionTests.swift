import AppKit
import QuartzCore
import Testing
@testable import TokenBarDock

@MainActor
struct DockAttentionTests {
    // MARK: - Fixtures

    private static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    private static func agent(_ state: OrcaAgentState, id: String = UUID().uuidString) -> OrcaAgent {
        OrcaAgent(
            id: id,
            kind: .claude,
            state: state,
            since: self.now.addingTimeInterval(-60),
            unread: true,
            surface: .chat,
            isOrchestrationWorker: false,
            workspace: OrcaWorkspaceRef(
                displayName: "Sample",
                projectName: "Sample Project",
                activationSelector: nil,
                isFolderWorkspace: false))
    }

    private static func summary(
        _ states: [OrcaAgentState],
        status: OrcaFeedStatus = .ready,
        pause: AgentPauseState = .running) -> DockAgentsSummary
    {
        DockAgentsSummary(
            status: status,
            activeCount: 3,
            peakToday: 5,
            peakAt: nil,
            attention: states.map { self.agent($0) },
            pause: pause,
            takenAt: self.now)
    }

    private static func makeController() -> DockPanelController {
        let monitor = DockGeometryMonitor(
            read: { DockGeometryMonitor.Reading(topLeftBar: nil, preferences: DockPreferences()) },
            resolve: { reading in
                DockGeometry(
                    screenFrame: CGRect(x: 0, y: 0, width: 1000, height: 800),
                    visibleFrame: CGRect(x: 0, y: 80, width: 1000, height: 695),
                    preferences: reading.preferences,
                    dockBarFrame: reading.topLeftBar)
            })
        let controller = DockPanelController(content: .usage, geometryMonitor: monitor)
        controller.attentionDisplayOptionsOverride = DockAttentionDisplayOptions()
        return controller
    }

    private static func show(_ summary: DockAgentsSummary?, on controller: DockPanelController) {
        var snapshot = controller.snapshot
        snapshot.agents = summary
        controller.snapshot = snapshot
    }

    // MARK: - Which summaries trigger which treatment

    @Test
    func `agents waiting on the user call for the needs-you highlight`() {
        #expect(DockAttentionLevel(summary: Self.summary([.needsApproval])) == .needsYou)
        #expect(DockAttentionLevel(summary: Self.summary([.needsAnswer])) == .needsYou)
    }

    @Test
    func `unread failed or stopped agents call for the ended highlight`() {
        #expect(DockAttentionLevel(summary: Self.summary([.failed])) == .endedBadly)
        #expect(DockAttentionLevel(summary: Self.summary([.stopped])) == .endedBadly)
    }

    @Test
    func `needs-you outranks failed or stopped`() {
        #expect(DockAttentionLevel(summary: Self.summary([.failed, .stopped, .needsAnswer])) == .needsYou)
        #expect(DockAttentionLevel.needsYou > .endedBadly)
        #expect(DockAttentionLevel.endedBadly > .none)
    }

    @Test
    func `nothing to attend to means no highlight`() {
        #expect(DockAttentionLevel(summary: nil) == .none)
        #expect(DockAttentionLevel(summary: Self.summary([])) == .none)
        #expect(DockAttentionLevel(summary: Self.summary([.working, .finished, .unknown])) == .none)
    }

    @Test
    func `the highlight follows the section when Orca cannot be read`() {
        // Held-over attention while Orca is slow to answer is still shown, as the section shows it.
        #expect(DockAttentionLevel(summary: Self.summary([.needsAnswer], status: .unreachable)) == .needsYou)
        #expect(DockAttentionLevel(summary: Self.summary([.needsAnswer], status: .notRunning)) == .none)
        #expect(DockAttentionLevel(summary: Self.summary([.needsAnswer], status: .formatChanged)) == .none)
    }

    @Test
    func `each level gets its own hue, and none draws nothing`() {
        let needsYou = DockAttentionTreatment.make(level: .needsYou)
        let ended = DockAttentionTreatment.make(level: .endedBadly)
        #expect(needsYou.glowColor.withAlpha(1) == .amber)
        #expect(ended.glowColor.withAlpha(1) == .rose)
        #expect(needsYou.isVisible && ended.isVisible)
        #expect(needsYou.neutralAccents && ended.neutralAccents)
        #expect(DockAttentionTreatment.make(level: .none) == .none)
        #expect(!DockAttentionTreatment.none.isVisible)
        #expect(!DockAttentionTreatment.none.neutralAccents)
    }

    @Test
    func `amber and rose differ in lightness, not only hue`() {
        func luminance(_ color: DockAttentionColor) -> CGFloat {
            0.2126 * Self.linear(color.red) + 0.7152 * Self.linear(color.green) + 0.0722 * Self.linear(color.blue)
        }
        #expect(luminance(.amber) - luminance(.rose) > 0.15)
    }

    @Test
    func `white figures keep 4_5 to 1 on the tinted glass over a light wallpaper`() {
        // The untinted glass measured over a light wallpaper is about this grey (relative luminance 0.29), where
        // white text reaches only about 3:1. The shade under the wash must bring it to at least 4.5:1.
        let glass: CGFloat = 0.58
        for level in [DockAttentionLevel.needsYou, .endedBadly] {
            for options in [
                DockAttentionDisplayOptions(),
                DockAttentionDisplayOptions(increaseContrast: true),
                DockAttentionDisplayOptions(reduceTransparency: true),
            ] {
                let treatment = DockAttentionTreatment.make(level: level, options: options)
                for wash in [treatment.washTop, treatment.washBottom] {
                    let base = glass * (1 - treatment.shade)
                    func channel(_ value: CGFloat) -> CGFloat {
                        Self.linear(base * (1 - wash.alpha) + value * wash.alpha)
                    }
                    let luminance = 0.2126 * channel(wash.red) + 0.7152 * channel(wash.green)
                        + 0.0722 * channel(wash.blue)
                    #expect(1.05 / (luminance + 0.05) >= 4.5, "\(level) \(options)")
                }
            }
        }
    }

    @Test
    func `the resting glass keeps white at 4_5 to 1 and secondary text at 3 to 1 over a light wallpaper`() {
        // The same measured grey as above, under the glass panels' resting shade and no highlight.
        let glass: CGFloat = 0.58
        let shade = DockPanelController.glassRestingShade
        let background = Self.linear(glass * (1 - shade))
        #expect(background <= 0.15)
        #expect(1.05 / (background + 0.05) >= 4.5)
        // Secondary label text on the dark glass: white at about 55%.
        let secondary = Self.linear(glass * (1 - shade) * 0.45 + 0.55)
        #expect((secondary + 0.05) / (background + 0.05) >= 3)
    }

    @Test
    func `the resting shade is a floor the highlight's deeper shade replaces`() {
        let overlay = DockAttentionOverlayView(frame: CGRect(x: 0, y: 0, width: 200, height: 60))
        overlay.restingShade = 0.3
        #expect(overlay.shade == 0.3)
        #expect(overlay.layer?.sublayers?.first?.backgroundColor?.alpha == 0.3)
        let treatment = DockAttentionTreatment.make(level: .needsYou)
        overlay.apply(treatment, options: DockAttentionDisplayOptions(reduceMotion: true))
        #expect(overlay.shade == treatment.shade)
        overlay.apply(.none, options: DockAttentionDisplayOptions(reduceMotion: true))
        #expect(overlay.shade == 0.3)
        overlay.restingShade = 0
        #expect(overlay.layer?.sublayers?.first?.backgroundColor?.alpha == 0)
    }

    @Test
    func `only glass panels carry the resting shade`() {
        let controller = Self.makeController()
        if #available(macOS 26.0, *) {
            #expect(controller.attentionOverlayForTesting.restingShade == DockPanelController.glassRestingShade)
        }
        controller.configuration.style = .dark
        #expect(controller.attentionOverlayForTesting.restingShade == 0)
    }

    // MARK: - Accessibility adjustments

    @Test
    func `increase contrast trades the glow for a solid wider rim`() {
        let treatment = DockAttentionTreatment.make(
            level: .needsYou,
            options: DockAttentionDisplayOptions(increaseContrast: true),
            scale: 1.5)
        #expect(treatment.glowRadius == 0)
        #expect(treatment.rimWidth == 3)
        #expect(treatment.rimTop.alpha == 1 && treatment.rimBottom.alpha == 1)
        #expect(treatment.washTop.alpha <= DockAttentionTreatment.make(level: .needsYou).washTop.alpha)
    }

    @Test
    func `reduce transparency draws a flat fill and a solid rim with no glow`() {
        let treatment = DockAttentionTreatment.make(
            level: .endedBadly,
            options: DockAttentionDisplayOptions(reduceTransparency: true))
        #expect(treatment.glowRadius == 0)
        #expect(treatment.washTop == treatment.washBottom)
        #expect(treatment.rimTop.alpha == 1)
        #expect(treatment.isVisible)
    }

    // MARK: - Motion

    @Test
    func `the change is one slow fade that never repeats`() throws {
        let fade = try #require(DockAttentionTransition.animation(
            from: .none,
            to: .make(level: .needsYou),
            options: DockAttentionDisplayOptions()))
        #expect(fade.type == .fade)
        #expect((0.6...1.2).contains(fade.duration))
        #expect(fade.repeatCount == 0)
        #expect(fade.repeatDuration == 0)
        #expect(!fade.autoreverses)
        #expect(fade.isRemovedOnCompletion)
        #expect(fade.timingFunction == CAMediaTimingFunction(name: .easeInEaseOut))
    }

    @Test
    func `reduce motion changes the highlight at once`() {
        let options = DockAttentionDisplayOptions(reduceMotion: true)
        #expect(DockAttentionTransition.animation(from: .none, to: .make(level: .needsYou), options: options) == nil)
        #expect(DockAttentionTransition.animation(from: .make(level: .needsYou), to: .none, options: options) == nil)
        let overlay = DockAttentionOverlayView(frame: CGRect(x: 0, y: 0, width: 200, height: 60))
        overlay.apply(.make(level: .needsYou), options: options)
        #expect(overlay.layer?.animationKeys() ?? [] == [])
        #expect(overlay.treatment == .make(level: .needsYou))
    }

    @Test
    func `nothing animates when nothing changes`() {
        let treatment = DockAttentionTreatment.make(level: .needsYou)
        #expect(DockAttentionTransition.animation(from: treatment, to: treatment, options: .init()) == nil)
    }

    @Test
    func `the overlay fades in and out with a single non-repeating animation`() throws {
        let overlay = DockAttentionOverlayView(frame: CGRect(x: 0, y: 0, width: 200, height: 60))
        overlay.apply(.make(level: .needsYou), options: DockAttentionDisplayOptions())
        let layer = try #require(overlay.layer)
        #expect(layer.animationKeys() == [DockAttentionTransition.animationKey])
        let inFade = try #require(layer.animation(forKey: DockAttentionTransition.animationKey))
        #expect(inFade.repeatCount == 0 && !inFade.autoreverses)
        for sublayer in layer.sublayers ?? [] {
            #expect(sublayer.animationKeys() ?? [] == [], "only the one fade runs")
        }

        overlay.apply(.none, options: DockAttentionDisplayOptions())
        #expect(layer.animationKeys() == [DockAttentionTransition.animationKey])
        let outFade = try #require(layer.animation(forKey: DockAttentionTransition.animationKey))
        #expect(outFade.repeatCount == 0 && !outFade.autoreverses)
    }

    @Test
    func `the overlay never takes clicks or speaks for itself`() {
        let overlay = DockAttentionOverlayView(frame: CGRect(x: 0, y: 0, width: 200, height: 60))
        #expect(overlay.hitTest(CGPoint(x: 100, y: 30)) == nil)
        #expect(!overlay.isAccessibilityElement())
    }

    // MARK: - Panel

    @Test
    func `the panel highlights while agents need the user and clears when they do not`() {
        let controller = Self.makeController()
        Self.show(Self.summary([.needsApproval]), on: controller)
        #expect(controller.attentionLevel == .needsYou)
        #expect(controller.attentionOverlayForTesting.treatment.isVisible)
        Self.show(Self.summary([.failed]), on: controller)
        #expect(controller.attentionLevel == .endedBadly)
        Self.show(Self.summary([]), on: controller)
        #expect(controller.attentionLevel == .none)
        #expect(controller.attentionOverlayForTesting.treatment == .none)
    }

    @Test
    func `with the setting off the panel never changes colour`() {
        let controller = Self.makeController()
        controller.highlightsAttention = false
        Self.show(Self.summary([.needsApproval, .failed]), on: controller)
        #expect(controller.attentionLevel == .none)
        #expect(controller.attentionOverlayForTesting.treatment == .none)

        controller.highlightsAttention = true
        #expect(controller.attentionLevel == .needsYou)
        controller.highlightsAttention = false
        #expect(controller.attentionOverlayForTesting.treatment == .none)
    }

    @Test
    func `the panel follows reduce motion`() {
        let controller = Self.makeController()
        controller.attentionDisplayOptionsOverride = DockAttentionDisplayOptions(reduceMotion: true)
        Self.show(Self.summary([.needsAnswer]), on: controller)
        #expect(controller.attentionOverlayForTesting.layer?.animationKeys() ?? [] == [])
        #expect(controller.attentionOverlayForTesting.treatment.isVisible)
    }

    @Test
    func `voiceover hears the change once each time it rises`() {
        let controller = Self.makeController()
        var spoken: [String] = []
        controller.announce = { spoken.append($0) }
        controller.show()
        defer { controller.hide() }

        Self.show(Self.summary([.failed]), on: controller)
        #expect(spoken == ["Orca: 1 needs attention"])
        // More of the same, or fewer, says nothing new.
        Self.show(Self.summary([.failed, .stopped]), on: controller)
        Self.show(Self.summary([.stopped]), on: controller)
        #expect(spoken.count == 1)
        // A rise to needs-you is news.
        Self.show(Self.summary([.needsApproval, .needsAnswer, .failed]), on: controller)
        #expect(spoken.last == "Orca: 2 need you")
        Self.show(Self.summary([.needsAnswer]), on: controller)
        #expect(spoken.count == 2)
        // After it clears, the next one is announced again.
        Self.show(Self.summary([]), on: controller)
        Self.show(Self.summary([.needsAnswer]), on: controller)
        #expect(spoken.count == 3)
    }

    @Test
    func `voiceover hears nothing while the setting is off`() {
        let controller = Self.makeController()
        var spoken: [String] = []
        controller.announce = { spoken.append($0) }
        controller.highlightsAttention = false
        controller.show()
        defer { controller.hide() }
        Self.show(Self.summary([.needsApproval]), on: controller)
        #expect(spoken.isEmpty)
    }

    @Test
    func `the attention words turn white on the tinted panel`() {
        let controller = Self.makeController()
        Self.show(Self.summary([.needsApproval]), on: controller)
        #expect(controller.usageContentForTesting?.neutralAttentionAccents == true)
        Self.show(Self.summary([]), on: controller)
        #expect(controller.usageContentForTesting?.neutralAttentionAccents == false)
    }

    // MARK: - Helpers

    private static func linear(_ value: CGFloat) -> CGFloat {
        value <= 0.04045 ? value / 12.92 : pow((value + 0.055) / 1.055, 2.4)
    }
}
