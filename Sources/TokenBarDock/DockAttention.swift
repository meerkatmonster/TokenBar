import AppKit
import QuartzCore

// MARK: - Attention state

/// How much the usage panel's agents need the user, which decides whether and how the whole panel is highlighted.
///
/// Driven by `DockAgentsSummary.attention`: anything waiting on the user outranks failed or stopped agents the user
/// has not looked at yet. The Include-failed setting is applied upstream, so an ended agent reaches here only when
/// the user wants to see it.
public enum DockAttentionLevel: Int, Sendable, Equatable, Comparable, CaseIterable {
    case none
    /// A failed or stopped agent the user has not looked at in Orca yet.
    case endedBadly
    /// An agent waiting for an approval or an answer.
    case needsYou

    public static func < (lhs: Self, rhs: Self) -> Bool {
        lhs.rawValue < rhs.rawValue
    }

    /// The level a summary calls for. Follows what the AGENTS section shows: no highlight while Orca cannot be read
    /// in a way that hides the attention rows (not running, changed format).
    public init(summary: DockAgentsSummary?) {
        guard let summary, DockAgentsSectionLayout.showsAttention(summary) else {
            self = .none
            return
        }
        if summary.attention.contains(where: \.state.needsUser) {
            self = .needsYou
        } else if summary.attention.contains(where: \.state.endedBadly) {
            self = .endedBadly
        } else {
            self = .none
        }
    }
}

/// The system display settings the highlight adapts to.
public struct DockAttentionDisplayOptions: Sendable, Equatable {
    public var reduceMotion: Bool
    public var increaseContrast: Bool
    public var reduceTransparency: Bool
    public var differentiateWithoutColor: Bool

    public init(
        reduceMotion: Bool = false,
        increaseContrast: Bool = false,
        reduceTransparency: Bool = false,
        differentiateWithoutColor: Bool = false)
    {
        self.reduceMotion = reduceMotion
        self.increaseContrast = increaseContrast
        self.reduceTransparency = reduceTransparency
        self.differentiateWithoutColor = differentiateWithoutColor
    }

    @MainActor
    public static var current: Self {
        let workspace = NSWorkspace.shared
        return Self(
            reduceMotion: workspace.accessibilityDisplayShouldReduceMotion,
            increaseContrast: workspace.accessibilityDisplayShouldIncreaseContrast,
            reduceTransparency: workspace.accessibilityDisplayShouldReduceTransparency,
            differentiateWithoutColor: workspace.accessibilityDisplayShouldDifferentiateWithoutColor)
    }
}

// MARK: - Treatment

/// A colour as plain components, so treatments compare and test without AppKit colour spaces.
public struct DockAttentionColor: Sendable, Equatable {
    public var red: CGFloat
    public var green: CGFloat
    public var blue: CGFloat
    public var alpha: CGFloat

    public init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat = 1) {
        self.red = red
        self.green = green
        self.blue = blue
        self.alpha = alpha
    }

    public func withAlpha(_ alpha: CGFloat) -> Self {
        Self(red: self.red, green: self.green, blue: self.blue, alpha: max(0, min(1, alpha)))
    }

    var cgColor: CGColor {
        CGColor(srgbRed: self.red, green: self.green, blue: self.blue, alpha: self.alpha)
    }

    /// Warm amber, a touch more golden than systemOrange, which already means "needs you" in the panel.
    /// sRGB 255, 168, 56.
    public static let amber = Self(red: 1.0, green: 0.66, blue: 0.22)
    /// A muted rose for failed or stopped: clearly cooler and darker than amber, so the two differ in lightness as
    /// well as hue (protanopes and deuteranopes see little hue difference between orange and red).
    public static let rose = Self(red: 0.93, green: 0.42, blue: 0.50)
}

/// Exactly what the overlay draws for one level and set of display options. Pure, so it is tested directly.
///
/// The look: the glass warms to amber (rose for failed or stopped) with a soft glow along the inside of its edge, so
/// it reads as light rather than paint. A neutral shade under the wash keeps the white figures at 4.5:1 or better
/// even over a light wallpaper, and the attention words and dots turn white so they do not vanish into the tint.
public struct DockAttentionTreatment: Sendable, Equatable {
    /// The wash over the whole panel, top to bottom. Clear means no wash.
    public var washTop: DockAttentionColor
    public var washBottom: DockAttentionColor
    /// The rim along the panel's edge, top and bottom. Zero width means none.
    public var rimTop: DockAttentionColor
    public var rimBottom: DockAttentionColor
    public var rimWidth: CGFloat
    /// A soft glow inside the edge. Zero radius means none.
    public var glowColor: DockAttentionColor
    public var glowRadius: CGFloat
    /// Black, at this opacity, under the wash: it deepens the glass so light text on it keeps its contrast.
    public var shade: CGFloat
    /// Draw the attention words and dots in the label colour, bold, rather than orange or red, which lose contrast
    /// on the tint. The words still say what each agent needs.
    public var neutralAccents: Bool

    public static let none = Self(
        washTop: DockAttentionColor.amber.withAlpha(0),
        washBottom: DockAttentionColor.amber.withAlpha(0),
        rimTop: DockAttentionColor.amber.withAlpha(0),
        rimBottom: DockAttentionColor.amber.withAlpha(0),
        rimWidth: 0,
        glowColor: DockAttentionColor.amber.withAlpha(0),
        glowRadius: 0,
        shade: 0,
        neutralAccents: false)

    public var isVisible: Bool {
        self.washTop.alpha > 0 || self.washBottom.alpha > 0 || (self.rimWidth > 0 && self.rimTop.alpha > 0)
            || (self.glowRadius > 0 && self.glowColor.alpha > 0) || self.shade > 0
    }

    /// - Parameter scale: the panel's size relative to a 48 pt Dock, so the rim and glow scale with it.
    public static func make(
        level: DockAttentionLevel,
        options: DockAttentionDisplayOptions = DockAttentionDisplayOptions(),
        scale: CGFloat = 1) -> Self
    {
        guard level != .none else { return .none }
        let hue: DockAttentionColor = level == .needsYou ? .amber : .rose
        let scale = max(0.6, scale)
        var treatment = Self(
            washTop: hue.withAlpha(0.22),
            washBottom: hue.withAlpha(0.12),
            rimTop: hue.withAlpha(0.65),
            rimBottom: hue.withAlpha(0.3),
            rimWidth: 1 * scale,
            glowColor: hue.withAlpha(0.85),
            glowRadius: 7 * scale,
            shade: 0.42,
            neutralAccents: true)
        if options.increaseContrast {
            // A solid, wider rim carries the change instead of the soft glow; the wash backs off further.
            treatment.rimTop = hue
            treatment.rimBottom = hue
            treatment.rimWidth = 2 * scale
            treatment.washTop = hue.withAlpha(0.16)
            treatment.washBottom = hue.withAlpha(0.16)
            treatment.glowRadius = 0
            treatment.shade = 0.44
        }
        if options.reduceTransparency {
            // No soft, see-through effects: one flat fill and a solid rim. The glass itself turns opaque too.
            treatment.washTop = hue.withAlpha(0.18)
            treatment.washBottom = hue.withAlpha(0.18)
            treatment.rimTop = hue
            treatment.rimBottom = hue
            treatment.rimWidth = max(treatment.rimWidth, 1.5 * scale)
            treatment.glowRadius = 0
        }
        return treatment
    }
}

// MARK: - Transition

/// The one fade the highlight uses to come and go. It never repeats or reverses.
public enum DockAttentionTransition {
    public static let duration: CFTimeInterval = 0.9
    /// Core Animation files every transition under this key, whatever key it is added with.
    public static let animationKey = kCATransition

    /// The fade for a change between two treatments, or nil when the change should be instant (Reduce Motion, or
    /// nothing visible changes).
    public static func animation(
        from old: DockAttentionTreatment,
        to new: DockAttentionTreatment,
        options: DockAttentionDisplayOptions) -> CATransition?
    {
        guard !options.reduceMotion, old != new else { return nil }
        let fade = CATransition()
        fade.type = .fade
        fade.duration = self.duration
        fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        fade.repeatCount = 0
        fade.autoreverses = false
        fade.isRemovedOnCompletion = true
        return fade
    }
}

// MARK: - VoiceOver

/// The one sentence VoiceOver speaks when the panel's highlight rises, such as "Orca: 2 need you".
public enum DockAttentionAnnouncement {
    public static func text(for level: DockAttentionLevel, summary: DockAgentsSummary) -> String? {
        let phrase: String
        switch level {
        case .none:
            return nil
        case .needsYou:
            phrase = DockAgentsText.plural(
                "dock_agents_need_you_count",
                count: summary.attention.count(where: \.state.needsUser))
        case .endedBadly:
            phrase = DockAgentsText.plural("dock_agents_need_attention_count", count: summary.attention.count)
        }
        return DockAgentsText.format("dock_agents_ready_sentence", phrase)
    }

    /// Queues the sentence at medium priority: spoken once, without the urgency of a high-priority alert.
    @MainActor
    public static func post(_ text: String) {
        NSAccessibility.post(
            element: NSApp as Any,
            notification: .announcementRequested,
            userInfo: [
                .announcement: text,
                .priority: NSAccessibilityPriorityLevel.medium.rawValue,
            ])
    }
}

// MARK: - Overlay

/// Draws the highlight behind the readout, inside the panel's glass. Layer-only: nothing runs while it is idle, and
/// the fade runs in the render server.
@MainActor
final class DockAttentionOverlayView: NSView {
    private(set) var treatment: DockAttentionTreatment = .none
    /// Black, at this opacity, under the readout while no highlight shows: the glass panels' legibility floor over
    /// light wallpapers. A highlight's own, deeper shade replaces it rather than adding to it.
    var restingShade: CGFloat = 0 {
        didSet {
            guard self.restingShade != oldValue else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            self.shadeLayer.backgroundColor = CGColor(gray: 0, alpha: self.shade)
            CATransaction.commit()
        }
    }

    /// The shade drawn now: the highlight's, or the resting floor when that is deeper.
    var shade: CGFloat {
        max(self.treatment.shade, self.restingShade)
    }

    var cornerRadius: CGFloat = 0 {
        didSet { if self.cornerRadius != oldValue { self.needsLayout = true } }
    }

    private let shadeLayer = CALayer()
    private let wash = CAGradientLayer()
    private let glow = CAShapeLayer()
    private let rim = CAGradientLayer()
    private let rimMask = CAShapeLayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let root = CALayer()
        root.masksToBounds = true
        root.cornerCurve = .continuous
        root.actions = Self.noActions
        // Layer-hosting: the view never draws; its layers are the whole picture.
        self.layer = root
        self.wantsLayer = true
        for layer in [self.shadeLayer, self.wash, self.glow, self.rim] as [CALayer] {
            layer.actions = Self.noActions
            root.addSublayer(layer)
        }
        self.rimMask.actions = Self.noActions
        self.rimMask.fillColor = nil
        self.rimMask.strokeColor = CGColor(gray: 0, alpha: 1)
        self.rim.mask = self.rimMask
        self.glow.fillRule = .evenOdd
        self.glow.shadowOffset = .zero
        self.glow.shadowOpacity = 1
        self.setAccessibilityElement(false)
        self.apply(.none, options: DockAttentionDisplayOptions())
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    private static let noActions: [String: any CAAction] = [
        "bounds": NSNull(), "position": NSNull(), "frame": NSNull(), "contents": NSNull(), "hidden": NSNull(),
        "colors": NSNull(), "path": NSNull(), "shadowPath": NSNull(), "shadowColor": NSNull(),
        "shadowRadius": NSNull(), "lineWidth": NSNull(), "opacity": NSNull(), "cornerRadius": NSNull(),
        "fillColor": NSNull(), "strokeColor": NSNull(),
    ]

    override var isFlipped: Bool { false }

    /// Clicks and hover belong to the readout above.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    /// Shows `treatment`, with the single fade unless `options` asks for Reduce Motion.
    func apply(_ treatment: DockAttentionTreatment, options: DockAttentionDisplayOptions) {
        let old = self.treatment
        self.treatment = treatment
        guard let root = self.layer else { return }
        if let fade = DockAttentionTransition.animation(from: old, to: treatment, options: options) {
            root.add(fade, forKey: DockAttentionTransition.animationKey)
        } else {
            root.removeAnimation(forKey: DockAttentionTransition.animationKey)
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.shadeLayer.backgroundColor = CGColor(gray: 0, alpha: self.shade)
        self.wash.colors = [treatment.washTop.cgColor, treatment.washBottom.cgColor]
        // Layer y grows upward in an unflipped view: start at the top.
        self.wash.startPoint = CGPoint(x: 0.5, y: 1)
        self.wash.endPoint = CGPoint(x: 0.5, y: 0)
        self.rim.colors = [treatment.rimTop.cgColor, treatment.rimBottom.cgColor]
        self.rim.startPoint = CGPoint(x: 0.5, y: 1)
        self.rim.endPoint = CGPoint(x: 0.5, y: 0)
        self.rim.isHidden = treatment.rimWidth <= 0
        self.glow.isHidden = treatment.glowRadius <= 0 || treatment.glowColor.alpha <= 0
        self.glow.fillColor = treatment.glowColor.withAlpha(1).cgColor
        self.glow.shadowColor = treatment.glowColor.withAlpha(1).cgColor
        self.glow.shadowOpacity = Float(treatment.glowColor.alpha)
        self.glow.shadowRadius = treatment.glowRadius
        self.layoutLayers()
        CATransaction.commit()
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        self.layoutLayers()
        CATransaction.commit()
    }

    private func layoutLayers() {
        guard let root = self.layer else { return }
        let bounds = self.bounds
        let radius = min(self.cornerRadius, min(bounds.width, bounds.height) / 2)
        root.cornerRadius = radius
        self.shadeLayer.frame = bounds
        self.wash.frame = bounds
        self.rim.frame = bounds
        self.rimMask.frame = bounds
        let width = self.treatment.rimWidth
        self.rimMask.lineWidth = width
        let rimRect = bounds.insetBy(dx: width / 2, dy: width / 2)
        let rimRadius = max(0, radius - width / 2)
        self.rimMask.path = rimRect.width > 0 && rimRect.height > 0
            ? CGPath(roundedRect: rimRect, cornerWidth: rimRadius, cornerHeight: rimRadius, transform: nil)
            : nil
        // Inner glow: a frame outside the panel's outline casts its shadow inward; the root clips the frame away.
        self.glow.frame = bounds
        let spread = max(self.treatment.glowRadius * 3, 8)
        let outline = CGPath(
            roundedRect: bounds,
            cornerWidth: radius,
            cornerHeight: radius,
            transform: nil)
        let frame = CGMutablePath()
        frame.addRect(bounds.insetBy(dx: -spread, dy: -spread))
        frame.addPath(outline)
        self.glow.path = frame
    }
}
