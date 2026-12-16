import AppKit

// MARK: - Telling the user Accessibility is missing

/// The words and actions the panels show while this app is not trusted for Accessibility. The strings come from the
/// app's tables through the lookup ``DockAgentsText`` installs, with the English here otherwise.
public enum DockAccessibilityNotice {
    public static let catalog: [String: String] = [
        "dock_accessibility_needed": "Best Dock Energy needs Accessibility permission to follow the Dock",
        "dock_accessibility_allow": "Allow Accessibility…",
        "dock_accessibility_how": "Until then the panels stay in the screen corners. In the list, "
            + "turn Best Dock Energy on. If it is not listed, add it with +. "
            + "If it already looks on, remove it with − and add it again.",
    ]

    static func string(_ key: String) -> String {
        DockAgentsText.localized(key) ?? self.catalog[key] ?? key
    }

    /// The sentence the panels' tooltips and accessibility values lead with.
    static var sentence: String {
        self.string("dock_accessibility_needed")
    }

    /// `text` led by the sentence while Accessibility is missing.
    static func prefixing(_ text: String, needsAccessibility: Bool) -> String {
        guard needsAccessibility else { return text }
        return text.isEmpty ? self.sentence : self.sentence + "\n" + text
    }

    /// What goes at the top of a panel's right-click menu: nothing while trusted.
    @MainActor
    public static func menuItems(needsAccessibility: Bool, open: @escaping @MainActor () -> Void) -> [NSMenuItem] {
        guard needsAccessibility else { return [] }
        return [DockMenuItem(title: self.string("dock_accessibility_allow"), handler: open), .separator()]
    }

    /// System Settings → Privacy & Security → Accessibility: the current address, then the older one.
    public static let settingsURLs: [URL] = [
        "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_Accessibility",
        "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility",
    ].compactMap { URL(string: $0) }

    /// Opens the first of ``settingsURLs`` the system accepts. False when it accepts neither.
    @MainActor
    @discardableResult
    public static func openSettings(using open: (URL) -> Bool = { NSWorkspace.shared.open($0) }) -> Bool {
        self.settingsURLs.contains(where: open)
    }
}
