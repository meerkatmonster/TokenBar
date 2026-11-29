import AppKit

/// One quota window (session or weekly) for a provider, as shown in the Dock panel.
public struct DockUsageWindow: Equatable, Sendable {
    /// Remaining quota, clamped to `0...100`.
    public var percentLeft: Double
    public var resetsAt: Date?

    public init(percentLeft: Double, resetsAt: Date? = nil) {
        self.percentLeft = min(100, max(0, percentLeft.isFinite ? percentLeft : 0))
        self.resetsAt = resetsAt
    }

    public var percentUsed: Double {
        100 - self.percentLeft
    }

    public var level: DockUsageLevel {
        DockUsageLevel(percentLeft: self.percentLeft)
    }
}

/// How urgently a quota window needs attention. Drives the warning colours in the panel.
public enum DockUsageLevel: Equatable, Sendable {
    case normal
    case low
    case critical

    public static let lowThreshold: Double = 25
    public static let criticalThreshold: Double = 10

    public init(percentLeft: Double) {
        if percentLeft <= Self.criticalThreshold {
            self = .critical
        } else if percentLeft <= Self.lowThreshold {
            self = .low
        } else {
            self = .normal
        }
    }
}

/// A provider row in the Dock panel. Main-actor data: it carries AppKit colours and images.
public struct DockProviderUsage: Identifiable {
    public var id: String
    public var name: String
    public var tint: NSColor
    /// Template image tinted with the label colour. A tinted dot is drawn when this is nil.
    public var icon: NSImage?
    public var session: DockUsageWindow?
    public var weekly: DockUsageWindow?
    /// True when the last refresh failed, so the figures are whatever the previous one fetched.
    public var isStale: Bool
    /// When the figures were fetched. Nil when unknown; the row then ages only through ``isStale``.
    public var updatedAt: Date?

    public init(
        id: String,
        name: String,
        tint: NSColor,
        icon: NSImage? = nil,
        session: DockUsageWindow? = nil,
        weekly: DockUsageWindow? = nil,
        isStale: Bool = false,
        updatedAt: Date? = nil)
    {
        self.id = id
        self.name = name
        self.tint = tint
        self.icon = icon
        self.session = session
        self.weekly = weekly
        self.isStale = isStale
        self.updatedAt = updatedAt
    }

    /// Whether the row should look out of date: the last refresh failed, or the figures are older than
    /// ``DockUsageFormatting/outdatedAge``. The panel dims such rows and says why in its description.
    public func isOutdated(now: Date = Date()) -> Bool {
        if self.isStale { return true }
        guard let updatedAt else { return false }
        return now.timeIntervalSince(updatedAt) >= DockUsageFormatting.outdatedAge
    }
}

/// Everything the Dock panel draws. The host app rebuilds this whenever usage refreshes.
public struct DockPanelSnapshot {
    public var providers: [DockProviderUsage]
    /// Mirrors CodexBar's "usage bars show used" setting: bars and numbers show used instead of left.
    public var showsUsed: Bool
    public var sessionTitle: String
    public var weeklyTitle: String
    public var emptyText: String
    /// The Orca AGENTS section. Nil hides it (the setting is off, or Orca is not installed).
    public var agents: DockAgentsSummary?

    public init(
        providers: [DockProviderUsage],
        showsUsed: Bool = false,
        sessionTitle: String = "Session",
        weeklyTitle: String = "Weekly",
        emptyText: String = "No usage yet",
        agents: DockAgentsSummary? = nil)
    {
        self.providers = providers
        self.showsUsed = showsUsed
        self.sessionTitle = sessionTitle
        self.weeklyTitle = weeklyTitle
        self.emptyText = emptyText
        self.agents = agents
    }

    public static var empty: DockPanelSnapshot {
        DockPanelSnapshot(providers: [])
    }
}

public enum DockUsageWindowKind: Equatable, Sendable {
    case session
    case weekly
}

extension DockProviderUsage {
    public func window(_ kind: DockUsageWindowKind) -> DockUsageWindow? {
        switch kind {
        case .session: self.session
        case .weekly: self.weekly
        }
    }
}

public enum DockUsageFormatting {
    /// Figures older than this are dimmed and described as out of date. Providers refresh every few minutes
    /// at most, so ten minutes without one means refreshes are being skipped or failing.
    public static let outdatedAge: TimeInterval = 10 * 60

    /// Compact countdown such as `2h 14m`, `3d 4h`, or `now`.
    public static func countdown(to date: Date, now: Date = Date()) -> String {
        let seconds = Int(date.timeIntervalSince(now).rounded())
        guard seconds > 59 else { return "now" }
        let minutes = seconds / 60
        let hours = minutes / 60
        let days = hours / 24
        if days > 0 {
            let remainingHours = hours % 24
            return remainingHours > 0 ? "\(days)d \(remainingHours)h" : "\(days)d"
        }
        if hours > 0 {
            let remainingMinutes = minutes % 60
            return remainingMinutes > 0 ? "\(hours)h \(remainingMinutes)m" : "\(hours)h"
        }
        return "\(minutes)m"
    }

    /// The reset as drawn beside a number: the countdown while it is ahead, `reset` once it has passed (the
    /// figure then predates the reset and waits for the next refresh).
    public static func compactReset(at date: Date, now: Date = Date()) -> String {
        self.hasPassed(date, now: now) ? "reset" : self.countdown(to: date, now: now)
    }

    /// The reset in words: `resets in 2h`, `resets now`, or `reset 1h ago` for one already past.
    public static func resetDescription(at date: Date, now: Date = Date()) -> String {
        if self.hasPassed(date, now: now) {
            return "reset \(self.countdown(to: now, now: date)) ago"
        }
        let countdown = self.countdown(to: date, now: now)
        return countdown == "now" ? "resets now" : "resets in \(countdown)"
    }

    /// A reset counts as passed once it is a minute behind; within a minute either side it reads `now`.
    private static func hasPassed(_ date: Date, now: Date) -> Bool {
        date.timeIntervalSince(now).rounded() < -59
    }

    /// How long ago the figures were fetched: `just now`, `4 min ago`, `2 hr ago`, `3 days ago`.
    public static func age(since date: Date, now: Date = Date()) -> String {
        let minutes = Int(max(0, now.timeIntervalSince(date)) / 60)
        if minutes < 1 { return "just now" }
        if minutes < 60 { return "\(minutes) min ago" }
        let hours = minutes / 60
        if hours < 24 { return "\(hours) hr ago" }
        let days = hours / 24
        return days == 1 ? "1 day ago" : "\(days) days ago"
    }

    /// How fresh a provider's figures are, as a sentence for the description. Empty when nothing is known.
    public static func freshness(of provider: DockProviderUsage, now: Date = Date()) -> String {
        let age = provider.updatedAt.map { self.age(since: $0, now: now) }
        if provider.isStale {
            return age.map { "Last refresh failed; updated \($0)." }
                ?? "Last refresh failed; figures may be out of date."
        }
        guard let age else { return "" }
        return provider.isOutdated(now: now) ? "Out of date: updated \(age)." : "Updated \(age)."
    }

    /// One line per provider for the tooltip and the accessibility value.
    public static func summary(for snapshot: DockPanelSnapshot, now: Date = Date()) -> String {
        guard !snapshot.providers.isEmpty else { return snapshot.emptyText }
        let suffix = snapshot.showsUsed ? "used" : "left"
        return snapshot.providers.map { provider in
            let parts = [
                (snapshot.sessionTitle, provider.session),
                (snapshot.weeklyTitle, provider.weekly),
            ].compactMap { title, window -> String? in
                guard let window else { return nil }
                let value = snapshot.showsUsed ? window.percentUsed : window.percentLeft
                var text = "\(title.lowercased()) \(Int(value.rounded()))% \(suffix)"
                if let resetsAt = window.resetsAt {
                    text += " (\(Self.resetDescription(at: resetsAt, now: now)))"
                }
                return text
            }
            let detail = parts.isEmpty ? "no data" : parts.joined(separator: ", ")
            let freshness = Self.freshness(of: provider, now: now)
            return freshness.isEmpty ? "\(provider.name): \(detail)" : "\(provider.name): \(detail). \(freshness)"
        }.joined(separator: "\n")
    }
}
