import AppKit
import CodexBarCore
import Foundation
import Testing
import TokenBarDock
@testable import CodexBar

/// What the coordinator feeds the usage panel: its rows, the stand-in for a missing week, and the halves' titles.
@MainActor
struct TokenBarDockUsageRowTests {
    private static let now = Date()

    private static func window(used: Double, placeholder: Bool = false) -> RateWindow {
        RateWindow(
            usedPercent: used,
            windowMinutes: nil,
            resetsAt: nil,
            resetDescription: nil,
            isSyntheticPlaceholder: placeholder)
    }

    private static func scoped(_ model: String, used: Double, known: Bool = true) -> NamedRateWindow {
        NamedRateWindow(
            id: "claude-weekly-scoped-\(model.lowercased())",
            title: "\(model) only",
            window: self.window(used: used),
            usageKnown: known)
    }

    private static func snapshot(
        primary: RateWindow? = nil,
        secondary: RateWindow? = nil,
        extra: [NamedRateWindow] = []) -> UsageSnapshot
    {
        UsageSnapshot(primary: primary, secondary: secondary, extraRateWindows: extra, updatedAt: self.now)
    }

    private static func row(
        _ name: String,
        _ snapshot: UsageSnapshot?,
        session: String = "Session",
        weekly: String = "Weekly") -> TokenBarUsageRow
    {
        TokenBarUsageRow(
            id: name.lowercased(),
            name: name,
            tint: .systemBlue,
            icon: nil,
            snapshot: snapshot,
            isStale: false,
            sessionLabel: session,
            weeklyLabel: weekly)
    }

    private static func panel(_ rows: [TokenBarUsageRow]) -> DockPanelSnapshot {
        TokenBarUsageRow.panelSnapshot(rows, showsUsed: false, agents: nil)
    }

    // MARK: - Model-scoped weekly windows

    @Test
    func `with neither regular window the most constrained scoped week stands in as the week`() throws {
        let snapshot = Self.snapshot(extra: [
            Self.scoped("Fable", used: 8),
            Self.scoped("Sketch", used: 40),
            Self.scoped("Draft", used: 90, known: false),
        ])
        let panel = Self.panel([Self.row("Claude", snapshot)])
        let claude = try #require(panel.providers.first)

        #expect(claude.session == nil)
        #expect(claude.weekly?.percentLeft == 60)
        #expect(claude.weeklySpokenName == "weekly (Sketch)")
        // The names the omitted-limit sentence looks at are unchanged.
        #expect(claude.sessionName == "Session")
        #expect(claude.weeklyName == "Weekly")
        let text = DockUsageFormatting.summary(for: panel, now: Self.now)
        #expect(text.hasPrefix("Claude: weekly (Sketch) 60% left"), "\(text)")
        #expect(text.contains("Verified Ultra plans have no 5-hour limit."), "\(text)")
    }

    @Test
    func `a synthetic session placeholder does not stop the scoped week standing in`() throws {
        let snapshot = Self.snapshot(
            primary: Self.window(used: 0, placeholder: true),
            extra: [Self.scoped("Fable", used: 8)])
        let claude = try #require(Self.panel([Self.row("Claude", snapshot)]).providers.first)
        #expect(claude.session == nil)
        #expect(claude.weekly?.percentLeft == 92)
        #expect(claude.weeklySpokenName == "weekly (Fable)")
    }

    @Test
    func `a regular window keeps the scoped week out of the panel`() {
        let scoped = [Self.scoped("Fable", used: 90)]
        let both = Self.snapshot(
            primary: Self.window(used: 10),
            secondary: Self.window(used: 20),
            extra: scoped)
        let weeklyOnly = Self.snapshot(secondary: Self.window(used: 20), extra: scoped)
        let sessionOnly = Self.snapshot(primary: Self.window(used: 10), extra: scoped)
        let rows = Self.panel([Self.row("A", both), Self.row("B", weeklyOnly), Self.row("C", sessionOnly)]).providers

        #expect(rows.map(\.weekly?.percentLeft) == [80, 80, nil])
        #expect(rows.allSatisfy { $0.weeklySpokenName == nil })
    }

    @Test
    func `an unmeasured scoped window gives the row no week`() throws {
        let snapshot = Self.snapshot(extra: [Self.scoped("Fable", used: 8, known: false)])
        let claude = try #require(Self.panel([Self.row("Claude", snapshot)]).providers.first)
        #expect(claude.weekly == nil)
        #expect(claude.weeklySpokenName == nil)
    }

    // MARK: - Window titles

    @Test
    func `a half takes the name most rows share`() {
        let measured = Self.snapshot(primary: Self.window(used: 10), secondary: Self.window(used: 20))
        let panel = Self.panel([
            Self.row("Codex", measured),
            Self.row("Claude", measured),
            Self.row("Cursor", measured, session: "Spend", weekly: "Balance"),
        ])

        #expect(panel.sessionTitle == "Session")
        #expect(panel.weeklyTitle == "Weekly")
        #expect(panel.providers.map(\.sessionSpokenName) == [nil, nil, "spend"])
        #expect(panel.providers.map(\.weeklySpokenName) == [nil, nil, "balance"])
        let text = DockUsageFormatting.summary(for: panel, now: Self.now)
        #expect(text.contains("Codex: session 90% left, weekly 80% left"), "\(text)")
        #expect(text.contains("Cursor: spend 90% left, balance 80% left"), "\(text)")
    }

    @Test
    func `without a shared name the halves are Short and Long and each row names its own windows`() {
        let measured = Self.snapshot(primary: Self.window(used: 10), secondary: Self.window(used: 20))
        let panel = Self.panel([
            Self.row("Codex", measured),
            Self.row("Cursor", measured, session: "Spend", weekly: "Balance"),
        ])

        #expect(panel.sessionTitle == "Short")
        #expect(panel.weeklyTitle == "Long")
        let text = DockUsageFormatting.summary(for: panel, now: Self.now)
        #expect(text.contains("Codex: session 90% left, weekly 80% left"), "\(text)")
        #expect(text.contains("Cursor: spend 90% left, balance 80% left"), "\(text)")
        #expect(!text.lowercased().contains("primary"), "\(text)")
    }

    @Test
    func `a row's own window names are said in the app language`() {
        let measured = Self.snapshot(primary: Self.window(used: 10), secondary: Self.window(used: 20))
        let scoped = Self.snapshot(extra: [Self.scoped("Fable", used: 8)])
        CodexBarLocalizationOverride.$appLanguage.withValue("de") {
            let panel = Self.panel([
                Self.row("Codex", measured),
                Self.row("Cursor", measured, session: "Spend", weekly: "Balance"),
            ])
            #expect(panel.sessionTitle == "Kurz")
            #expect(panel.weeklyTitle == "Lang")
            #expect(panel.providers.map(\.sessionSpokenName) == ["Sitzung", "Ausgaben"])
            #expect(panel.providers.map(\.weeklySpokenName) == ["Wöchentlich", "Guthaben"])
            // The names the omitted-limit sentence looks at stay the provider's.
            #expect(panel.providers.map(\.sessionName) == ["Session", "Spend"])
            #expect(Self.panel([Self.row("Claude", scoped)]).providers.first?.weeklySpokenName
                == "Wöchentlich (Fable)")
        }
    }

    @Test
    func `a window name upstream has no word for is said as it is`() {
        let measured = Self.snapshot(primary: Self.window(used: 10), secondary: Self.window(used: 20))
        CodexBarLocalizationOverride.$appLanguage.withValue("de") {
            let panel = Self.panel([
                Self.row("Codex", measured),
                Self.row("Sample", measured, session: "Sketch pool", weekly: "Draft pool"),
            ])
            #expect(panel.providers.last?.sessionSpokenName == "Sketch pool")
        }
    }

    @Test
    func `each half chooses its title on its own`() {
        #expect(TokenBarUsageRow.sharedWindowTitle(["Session"], fallback: "Short") == "Session")
        #expect(TokenBarUsageRow.sharedWindowTitle(["Weekly", "Weekly"], fallback: "Long") == "Weekly")
        #expect(TokenBarUsageRow.sharedWindowTitle(["Session", "Monthly"], fallback: "Short") == "Short")
        // Half the rows is not most of them.
        #expect(TokenBarUsageRow.sharedWindowTitle(["A", "A", "B", "C"], fallback: "Short") == "Short")
        #expect(TokenBarUsageRow.sharedWindowTitle(["A", "A", "A", "B"], fallback: "Short") == "A")
        #expect(TokenBarUsageRow.sharedWindowTitle([], fallback: "Short") == "Short")
    }

    // MARK: - Words

    @Test
    func `every language has the fallback titles`() {
        for language in TokenBarAgentsTextTests.locales {
            for key in ["dock_window_short", "dock_window_long"] {
                let text = L(key, language: language)
                #expect(!text.isEmpty && text != key, "\(language) \(key)")
                // French for "Long" is "Long".
                if language != "fr" || key != "dock_window_long" {
                    #expect(text != L(key, language: "en"), "\(language) \(key)")
                }
            }
        }
    }
}
