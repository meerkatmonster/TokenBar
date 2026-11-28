import Foundation

/// Text for the world clock widget: which zone it follows, what to call it, and whether that zone
/// is already on another calendar day.
public enum DockWorldClock {
    /// Used until the user picks a zone.
    public static let defaultTimeZoneIdentifier = "UTC"

    /// Every zone the system knows, for the Settings picker.
    public static var knownTimeZoneIdentifiers: [String] {
        TimeZone.knownTimeZoneIdentifiers.sorted()
    }

    /// Whether `identifier` names a zone this system can resolve.
    public static func isValid(_ identifier: String) -> Bool {
        TimeZone(identifier: identifier) != nil
    }

    /// The zone for `identifier`, or UTC when the identifier is unknown.
    public static func timeZone(for identifier: String) -> TimeZone {
        TimeZone(identifier: identifier) ?? TimeZone(identifier: self.defaultTimeZoneIdentifier) ?? .gmt
    }

    /// A short place name for a zone identifier: the city part, without underscores.
    /// "Asia/Tokyo" reads "Tokyo", "America/Argentina/Buenos_Aires" reads "Buenos Aires".
    public static func placeLabel(for identifier: String) -> String {
        let components = identifier.split(separator: "/").map(String.init)
        guard let last = components.last, !last.isEmpty else { return identifier }
        // "Etc/GMT+5" is UTC−5: the POSIX sign is inverted, so show the zone's own abbreviation instead.
        if components.first == "Etc", components.count > 1,
           let abbreviation = TimeZone(identifier: identifier)?.abbreviation(), !abbreviation.isEmpty
        {
            return abbreviation
        }
        return last.replacingOccurrences(of: "_", with: " ")
    }

    /// Whole calendar days between the local date and the date in `zone` at `date`:
    /// +1 when the zone is already on tomorrow, −1 when it is still on yesterday.
    public static func dayOffset(of zone: TimeZone, relativeTo localZone: TimeZone = .current, at date: Date) -> Int {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        let remote = calendar.dateComponents([.year, .month, .day], from: date)
        calendar.timeZone = localZone
        let local = calendar.dateComponents([.year, .month, .day], from: date)
        // Compare the two dates as plain days, both pinned to one zone so DST cannot shift them.
        calendar.timeZone = .gmt
        guard let remoteDay = calendar.date(from: remote), let localDay = calendar.date(from: local) else { return 0 }
        return calendar.dateComponents([.day], from: localDay, to: remoteDay).day ?? 0
    }

    /// The marker drawn beside the place name, or nil when both zones share a date.
    public static func dayMarker(forOffset offset: Int) -> String? {
        switch offset {
        case 0: nil
        case let days where days > 0: "+\(days)"
        default: "\u{2212}\(-offset)"
        }
    }

    /// Spoken form of the marker, for accessibility text.
    public static func dayDescription(forOffset offset: Int) -> String? {
        switch offset {
        case 0: nil
        case 1: "tomorrow"
        case -1: "yesterday"
        case let days where days > 1: "\(days) days ahead"
        default: "\(-offset) days behind"
        }
    }
}
