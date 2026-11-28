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
    /// Dims the row when the last refresh failed or the data is old.
    public var isStale: Bool

    public init(
        id: String,
        name: String,
        tint: NSColor,
        icon: NSImage? = nil,
        session: DockUsageWindow? = nil,
        weekly: DockUsageWindow? = nil,
        isStale: Bool = false)
    {
        self.id = id
        self.name = name
        self.tint = tint
        self.icon = icon
        self.session = session
        self.weekly = weekly
        self.isStale = isStale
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

    public init(
        providers: [DockProviderUsage],
        showsUsed: Bool = false,
        sessionTitle: String = "Session",
        weeklyTitle: String = "Weekly",
        emptyText: String = "No usage yet")
    {
        self.providers = providers
        self.showsUsed = showsUsed
        self.sessionTitle = sessionTitle
        self.weeklyTitle = weeklyTitle
        self.emptyText = emptyText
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

    /// One line per provider for the tooltip and the accessibility label.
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
                    text += " (resets in \(Self.countdown(to: resetsAt, now: now)))"
                }
                return text
            }
            let detail = parts.isEmpty ? "no data" : parts.joined(separator: ", ")
            return "\(provider.name): \(detail)"
        }.joined(separator: "\n")
    }
}
