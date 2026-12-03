import AppKit
import Testing
@testable import TokenBarDock

/// A row can name its own windows in the hover text and VoiceOver, where its half's title does not.
struct DockUsageSpokenNameTests {
    private static let now = Date(timeIntervalSinceReferenceDate: 800_000_000)

    @MainActor
    private static func provider(_ name: String) -> DockProviderUsage {
        DockProviderUsage(
            id: name,
            name: name,
            tint: .systemBlue,
            session: DockUsageWindow(percentLeft: 80),
            weekly: DockUsageWindow(percentLeft: 40))
    }

    @Test @MainActor
    func `the hover text uses a row's own window names where it has them`() {
        var cursor = Self.provider("Cursor")
        cursor.sessionSpokenName = "spend"
        cursor.weeklySpokenName = "balance"
        var claude = Self.provider("Claude")
        claude.session = nil
        claude.weeklySpokenName = "weekly (Fable)"
        let text = DockUsageFormatting.summary(
            for: DockPanelSnapshot(providers: [cursor, claude], sessionTitle: "Short", weeklyTitle: "Long"),
            now: Self.now)
        #expect(text.hasPrefix("Cursor: spend 80% left, balance 40% left"))
        // Used as written, so a model's name keeps its capital.
        #expect(text.contains("Claude: weekly (Fable) 40% left"))
    }
}
