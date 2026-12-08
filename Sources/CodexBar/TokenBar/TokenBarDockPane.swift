import SwiftUI
import TokenBarDock

/// Settings for the panels beside the Dock: which widgets show, their priority, and how the panels look.
@MainActor
struct TokenBarDockPane: View {
    @Bindable var model: TokenBarDockSettings
    /// Which screen edge the Dock is on, which decides what the usage panel's two sides are called.
    @State var dockEdge = DockPreferences.current().edge

    var body: some View {
        Form {
            if self.model.needsAccessibility {
                TokenBarAccessibilitySection()
            }

            Section {
                Toggle(isOn: self.$model.preferences.showsUsagePanel) {
                    SettingsRowLabel(
                        L("dock_show_usage_title"),
                        subtitle: L("dock_show_usage_subtitle"))
                }
                .tokenBarAccessibilityName(L("dock_show_usage_title"), help: L("dock_show_usage_subtitle"))
                Picker(L("dock_usage_width"), selection: self.$model.preferences.usageWidthInTiles) {
                    ForEach(Array(DockPanelConfiguration.widthRange), id: \.self) { tiles in
                        Text(L("dock_usage_width_tiles", tiles)).tag(tiles)
                    }
                }
                .accessibilityLabel(Text(L("dock_usage_width")))
                .disabled(!self.model.preferences.showsUsagePanel)
                Picker(L("dock_usage_side"), selection: self.usageSide) {
                    Text(TokenBarDockSideTitle.title(for: .dockTrailing, dockEdge: self.dockEdge)).tag(true)
                    Text(TokenBarDockSideTitle.title(for: .dockLeading, dockEdge: self.dockEdge)).tag(false)
                }
                .accessibilityLabel(Text(L("dock_usage_side")))
                .disabled(!self.model.preferences.showsUsagePanel)
            } header: {
                TokenBarSectionHeader(L("dock_section_usage_panel"))
            } footer: {
                Text(L("dock_usage_panel_footer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            TokenBarOrcaAgentsSection(model: self.model)

            Section {
                Toggle(isOn: self.$model.preferences.showsSystemStatsPanel) {
                    SettingsRowLabel(
                        L("dock_show_widgets_title"),
                        subtitle: L("dock_show_widgets_subtitle"))
                }
                .tokenBarAccessibilityName(L("dock_show_widgets_title"), help: L("dock_show_widgets_subtitle"))
                ForEach(self.model.preferences.widgetOrder, id: \.self) { kind in
                    TokenBarDockWidgetRow(model: self.model, kind: kind)
                        .disabled(!self.model.preferences.showsSystemStatsPanel)
                        .moveDisabled(!self.model.preferences.showsSystemStatsPanel)
                }
                .onMove { source, destination in
                    self.model.moveWidgets(fromOffsets: source, toOffset: destination)
                }
            } header: {
                TokenBarSectionHeader(L("dock_section_widgets"))
            } footer: {
                Text(L("dock_widgets_footer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker(L("dock_size"), selection: self.$model.preferences.matchesDockSize) {
                    Text(L("dock_size_readable")).tag(false)
                    Text(L("dock_size_match_dock")).tag(true)
                }
                .accessibilityLabel(Text(L("dock_size")))
                Picker(L("dock_style"), selection: self.$model.preferences.style) {
                    Text(L("dock_style_glass")).tag(DockPanelStyle.glass)
                    Text(L("dock_style_solid_dark")).tag(DockPanelStyle.dark)
                }
                .accessibilityLabel(Text(L("dock_style")))
                Picker(L("dock_crowded"), selection: self.$model.preferences.shrinksWhenCrowded) {
                    Text(L("dock_crowded_shrink")).tag(true)
                    Text(L("dock_crowded_float")).tag(false)
                }
                .accessibilityLabel(Text(L("dock_crowded")))
                Toggle(isOn: self.$model.preferences.showsOverFullScreenApps) {
                    SettingsRowLabel(
                        L("dock_full_screen_title"),
                        subtitle: L("dock_full_screen_subtitle"))
                }
                .tokenBarAccessibilityName(L("dock_full_screen_title"), help: L("dock_full_screen_subtitle"))
            } header: {
                TokenBarSectionHeader(L("dock_section_appearance"))
            } footer: {
                Text(L("dock_appearance_footer"))
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            TokenBarCapacitySection(model: self.model)

            TokenBarTemperatureSection(model: self.model)
        }
        .formStyle(.grouped)
        .onAppear {
            self.dockEdge = DockPreferences.current().edge
            self.model.recheckAccessibilityHandler?()
        }
    }

    /// True when the usage panel sits after (right of, or below) the Dock.
    private var usageSide: Binding<Bool> {
        Binding(
            get: { self.model.preferences.usagePlacement != .dockLeading },
            set: { self.model.preferences.usagePlacement = $0 ? .dockTrailing : .dockLeading })
    }
}

/// What the usage panel's two sides are called, in Settings and the right-click menu: the Dock's right or left end,
/// or below or above a Dock on a side of the screen.
enum TokenBarDockSideTitle {
    static func title(for placement: DockPanelPlacement, dockEdge: DockEdge) -> String {
        let isLeading = placement == .dockLeading
        if dockEdge.isHorizontal {
            return isLeading ? L("dock_usage_side_before") : L("dock_usage_side_after")
        }
        return isLeading ? L("dock_side_above") : L("dock_side_below")
    }
}

/// Shown while Token Bar is not trusted for Accessibility: what that costs, and the way to allow it.
private struct TokenBarAccessibilitySection: View {
    var body: some View {
        Section {
            Label {
                VStack(alignment: .leading, spacing: 3) {
                    Text(L("dock_accessibility_needed"))
                    Text(L("dock_accessibility_how"))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            } icon: {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
            }
            .accessibilityElement(children: .combine)
            Button(L("dock_accessibility_allow")) {
                DockAccessibilityNotice.openSettings()
            }
            // Named explicitly, so the row's other text cannot be merged into or replace the button's name.
            .accessibilityLabel(Text(L("dock_accessibility_allow")))
        }
    }
}

private struct TokenBarDockWidgetRow: View {
    @Bindable var model: TokenBarDockSettings
    let kind: DockWidgetKind

    var body: some View {
        let order = self.model.preferences.widgetOrder
        let isEnabled = self.model.isEnabled(self.kind)
        // Enabled but not on screen: the Dock has left no room for it.
        let isWaitingForRoom = isEnabled
            && self.model.preferences.showsSystemStatsPanel
            && !self.model.visibleWidgets.contains(self.kind)

        VStack(alignment: .leading, spacing: 6) {
            self.header(isEnabled: isEnabled, isWaitingForRoom: isWaitingForRoom, order: order)
            if self.kind == .worldClock {
                // Stays usable while the widget is off, so a zone can be chosen before turning it on.
                TokenBarWorldClockZonePicker(identifier: self.$model.worldClockTimeZoneIdentifier)
                    // Indented to line up with the widget's title.
                    .padding(.leading, 58)
            }
        }
    }

    private func header(isEnabled: Bool, isWaitingForRoom: Bool, order: [DockWidgetKind]) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            Toggle(isOn: Binding(
                get: { isEnabled },
                set: { self.model.setEnabled($0, for: self.kind) }))
            {
                Label {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(self.kind.localizedTitle)
                        Text(isWaitingForRoom ? L("dock_widget_hidden_no_room") : self.kind.localizedSummary)
                            .font(.footnote)
                            .foregroundStyle(isWaitingForRoom ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    }
                } icon: {
                    Image(systemName: self.kind.symbolName)
                        .frame(width: 20)
                }
            }
            .toggleStyle(.checkbox)
            .tokenBarAccessibilityName(
                self.kind.localizedTitle,
                help: isWaitingForRoom
                    ? L("dock_widget_hidden_hint", self.kind.localizedSummary)
                    : self.kind.localizedSummary)

            Spacer(minLength: 8)

            Button {
                self.model.move(self.kind, by: -1)
            } label: {
                Self.arrow("chevron.up")
            }
            .disabled(order.first == self.kind)
            .help(L("dock_widget_higher_priority"))
            .accessibilityLabel(Text(L("dock_widget_move_up", self.kind.localizedTitle)))
            // Comes after `help`, so the accessibility help names the widget while the tooltip stays short.
            .accessibilityHint(Text(L("dock_widget_raise_priority_hint", self.kind.localizedTitle)))

            Button {
                self.model.move(self.kind, by: 1)
            } label: {
                Self.arrow("chevron.down")
            }
            .disabled(order.last == self.kind)
            .help(L("dock_widget_lower_priority"))
            .accessibilityLabel(Text(L("dock_widget_move_down", self.kind.localizedTitle)))
            .accessibilityHint(Text(L("dock_widget_lower_priority_hint", self.kind.localizedTitle)))
        }
        .buttonStyle(.borderless)
    }

    /// A borderless button is only as large as its label, and a bare chevron is about 11 x 6 pt. Pad it to a
    /// 24 pt square that all takes clicks, so the arrows are easy to hit with a trackpad.
    private static func arrow(_ systemName: String) -> some View {
        Image(systemName: systemName)
            .frame(width: 24, height: 24)
            .contentShape(Rectangle())
    }
}

/// The world clock's zone: the current choice, and a searchable list of every zone the system knows.
private struct TokenBarWorldClockZonePicker: View {
    @Binding var identifier: String
    @State private var isPresented = false
    @State private var query = ""

    var body: some View {
        HStack(spacing: 6) {
            Text(L("dock_world_clock_time_zone"))
                .foregroundStyle(.secondary)
            Button {
                self.query = ""
                self.isPresented = true
            } label: {
                HStack(spacing: 4) {
                    Text(L("dock_world_clock_zone", DockWorldClock.placeLabel(for: self.identifier), self.identifier))
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel(L("dock_world_clock_zone_accessibility", self.identifier))
            .popover(isPresented: self.$isPresented, arrowEdge: .bottom) {
                self.list
            }
        }
        .font(.footnote)
    }

    private var matches: [String] {
        let all = DockWorldClock.knownTimeZoneIdentifiers
        let query = self.query.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return all }
        // "new york" should find America/New_York.
        let needle = query.replacingOccurrences(of: " ", with: "_")
        return all.filter { $0.localizedCaseInsensitiveContains(needle) || $0.localizedCaseInsensitiveContains(query) }
    }

    private var list: some View {
        VStack(spacing: 8) {
            TextField(L("dock_world_clock_search"), text: self.$query)
                .textFieldStyle(.roundedBorder)
            List(self.matches, id: \.self) { zone in
                Button {
                    self.identifier = zone
                    self.isPresented = false
                } label: {
                    HStack {
                        Text(zone)
                        Spacer()
                        if zone == self.identifier {
                            Image(systemName: "checkmark")
                                .accessibilityLabel(L("dock_world_clock_selected"))
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .overlay {
                if self.matches.isEmpty {
                    Text(L("dock_world_clock_no_matches"))
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .frame(width: 300, height: 360)
    }
}

/// "Is this Mac enough?": the advice, the switch that turns recording on and off, and the action that deletes the
/// recorded history. Shown before any advice exists, so recording can be turned off before it collects anything.
private struct TokenBarCapacitySection: View {
    @Bindable var model: TokenBarDockSettings
    @State private var isConfirmingClear = false
    /// Set when the last clear left history behind; the button stays available to try again.
    @State private var clearFailed = false

    var body: some View {
        Section {
            Toggle(isOn: self.$model.preferences.recordsCapacityHistory) {
                SettingsRowLabel(
                    L("dock_capacity_record_title"),
                    subtitle: L("dock_capacity_record_subtitle"))
            }
            .tokenBarAccessibilityName(L("dock_capacity_record_title"), help: L("dock_capacity_record_subtitle"))

            if let advice = self.model.capacityAdvice {
                Text(self.summary(advice))
                if advice.memory.verdict != .off {
                    TokenBarCapacityFindingRow(
                        title: L("dock_capacity_memory"),
                        symbolName: "memorychip",
                        finding: advice.memory)
                }
                if advice.disk.verdict != .off {
                    TokenBarCapacityFindingRow(
                        title: L("dock_capacity_disk"),
                        symbolName: "internaldrive",
                        finding: advice.disk)
                }
            }

            HStack {
                if let advice = self.model.capacityAdvice {
                    Text(advice.daysStored > 0
                        ? L("dock_capacity_days_stored", advice.daysStored)
                        : L("dock_capacity_no_history_stored"))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("dock_capacity_clear_button")) {
                    self.isConfirmingClear = true
                }
                .disabled(!self.model.canClearCapacityHistory)
                // Named explicitly, so the row's other text cannot be merged into or replace the button's name.
                .accessibilityLabel(Text(L("dock_capacity_clear_button")))
            }
            if self.clearFailed {
                Label(L("dock_capacity_clear_failed"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        } header: {
            TokenBarSectionHeader(L("dock_section_capacity"))
        } footer: {
            Text(L("dock_capacity_footer"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .alert(
            L("dock_capacity_clear_confirm_title"),
            isPresented: self.$isConfirmingClear,
            actions: {
                Button(L("dock_capacity_clear_confirm_button"), role: .destructive) {
                    self.clearFailed = !self.model.clearCapacityHistory()
                }
                Button(L("cancel"), role: .cancel) {}
            },
            message: {
                Text(L("dock_capacity_clear_confirm_message"))
            })
    }

    /// The advisor's summary, except when recording is off: then the pane says so in the user's language.
    private func summary(_ advice: CapacityAdvice) -> String {
        if advice.isRecording { return advice.summary }
        return advice.hasNoAdviceWhileOff ? L("dock_capacity_off_no_advice") : L("dock_capacity_off_stale")
    }
}

/// The temperature history: the switch that turns recording on and off, and the action that deletes it. Safe in
/// the same way as the capacity section's: clearing asks first, and says so when it could not delete everything.
private struct TokenBarTemperatureSection: View {
    @Bindable var model: TokenBarDockSettings
    @State private var isConfirmingClear = false
    /// Set when the last clear left history behind; the button stays available to try again.
    @State private var clearFailed = false

    var body: some View {
        Section {
            // The same switch as the temperature widget's checkbox above, with what turning it on means.
            Toggle(isOn: self.$model.preferences.showsTemperature) {
                SettingsRowLabel(
                    L("dock_temp_show_title"),
                    subtitle: L("dock_temp_show_subtitle"))
            }
            .tokenBarAccessibilityName(L("dock_temp_show_title"), help: L("dock_temp_show_subtitle"))

            Toggle(isOn: self.$model.preferences.recordsTemperatureHistory) {
                SettingsRowLabel(
                    L("dock_temp_record_title"),
                    subtitle: L("dock_temp_record_subtitle"))
            }
            .tokenBarAccessibilityName(L("dock_temp_record_title"), help: L("dock_temp_record_subtitle"))
            .disabled(!self.model.preferences.showsTemperature)

            HStack {
                if let days = self.model.temperatureDaysStored {
                    Text(days > 0 ? L("dock_capacity_days_stored", days) : L("dock_capacity_no_history_stored"))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(L("dock_capacity_clear_button")) {
                    self.isConfirmingClear = true
                }
                .disabled(!self.model.canClearTemperatureHistory)
                // Named explicitly; the hint tells it apart from the capacity section's button of the same name.
                .accessibilityLabel(Text(L("dock_capacity_clear_button")))
                .accessibilityHint(Text(L("dock_temp_history_title")))
            }
            if self.clearFailed {
                Label(L("dock_capacity_clear_failed"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.red)
            }
        } header: {
            TokenBarSectionHeader(L("dock_widget_temperature_title"))
        } footer: {
            VStack(alignment: .leading, spacing: 2) {
                Text(L("dock_temp_throttle_note"))
                Text(L("dock_temp_visible_note"))
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
        }
        .alert(
            L("dock_temp_clear_confirm_title"),
            isPresented: self.$isConfirmingClear,
            actions: {
                Button(L("dock_capacity_clear_confirm_button"), role: .destructive) {
                    self.clearFailed = !self.model.clearTemperatureHistory()
                }
                Button(L("cancel"), role: .cancel) {}
            },
            message: {
                Text(L("dock_temp_clear_confirm_message"))
            })
    }
}

/// One resource's verdict with the evidence behind it.
private struct TokenBarCapacityFindingRow: View {
    let title: String
    let symbolName: String
    let finding: CapacityFinding

    var body: some View {
        Label {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(self.title).bold()
                    Text(self.verdictLabel)
                        .font(.caption)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(self.verdictColor.opacity(0.2), in: Capsule())
                        .foregroundStyle(self.verdictColor)
                }
                Text(self.finding.headline)
                ForEach(self.finding.details, id: \.self) { detail in
                    Text(detail)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: self.symbolName)
                .frame(width: 20)
        }
    }

    /// The verdict in words, so the badge never relies on colour alone.
    private var verdictLabel: String {
        switch self.finding.verdict {
        case .collecting: L("dock_capacity_verdict_learning")
        case .comfortable: L("dock_capacity_verdict_comfortable")
        case .tight: L("dock_capacity_verdict_tight")
        case .upgrade: L("dock_capacity_verdict_upgrade")
        case .off: L("dock_capacity_verdict_off")
        }
    }

    private var verdictColor: Color {
        switch self.finding.verdict {
        case .collecting: .secondary
        case .comfortable: .green
        case .tight: .orange
        case .upgrade: .red
        case .off: .secondary
        }
    }
}

/// Orca agent activity in the usage panel, and what Pause All Agents does. Usable before Orca is installed, so the
/// choice is ready when it is.
private struct TokenBarOrcaAgentsSection: View {
    @Bindable var model: TokenBarDockSettings
    @State private var isOrcaInstalled = OrcaActions.isInstalled

    var body: some View {
        Section {
            Toggle(isOn: self.$model.showsOrcaAgents) {
                SettingsRowLabel(
                    L("dock_show_orca_agents_title"),
                    subtitle: L("dock_show_orca_agents_subtitle"))
            }
            .tokenBarAccessibilityName(L("dock_show_orca_agents_title"), help: L("dock_show_orca_agents_subtitle"))
            Toggle(isOn: self.$model.includesEndedOrcaAgents) {
                SettingsRowLabel(
                    L("dock_orca_include_ended_title"),
                    subtitle: L("dock_orca_include_ended_subtitle"))
            }
            .tokenBarAccessibilityName(L("dock_orca_include_ended_title"), help: L("dock_orca_include_ended_subtitle"))
            .disabled(!self.model.showsOrcaAgents)
            Toggle(isOn: self.$model.highlightsOrcaAttention) {
                SettingsRowLabel(
                    L("dock_orca_highlight_title"),
                    subtitle: L("dock_orca_highlight_subtitle"))
            }
            .tokenBarAccessibilityName(L("dock_orca_highlight_title"), help: L("dock_orca_highlight_subtitle"))
            .disabled(!self.model.showsOrcaAgents)
            if !self.isOrcaInstalled {
                Label(L("dock_orca_not_installed"), systemImage: "info.circle")
                    .foregroundStyle(.secondary)
            }
        } header: {
            TokenBarSectionHeader(L("dock_section_orca_agents"))
        } footer: {
            Text(L("dock_orca_agents_footer"))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .onAppear {
            self.isOrcaInstalled = OrcaActions.isInstalled
        }
    }
}

/// A section's heading. Marked as a heading and named explicitly, so its text reaches accessibility as the heading's
/// name rather than depending on how the form lays out its header.
private struct TokenBarSectionHeader: View {
    let title: String

    init(_ title: String) {
        self.title = title
    }

    var body: some View {
        Text(self.title)
            .accessibilityAddTraits(.isHeader)
            .accessibilityLabel(Text(self.title))
    }
}

extension View {
    /// Gives a toggle whose label is built from several views one accessibility element, named by its title with the
    /// supporting line as help. Without it, VoiceOver gets the label's texts as loose siblings and an unnamed
    /// checkbox, or one name that runs the title and the description together.
    fileprivate func tokenBarAccessibilityName(_ title: String, help: String) -> some View {
        self
            .accessibilityElement(children: .combine)
            .accessibilityLabel(Text(title))
            .accessibilityHint(Text(help))
    }
}

/// Widget names and descriptions come from TokenBarDock, which cannot reach the app's string tables, so the pane
/// localizes them here. A missing entry falls back to the module's English text.
extension DockWidgetKind {
    var localizedTitle: String {
        let text = switch self {
        case .cpu: L("dock_widget_cpu_title")
        case .memory: L("dock_widget_memory_title")
        case .gpu: L("dock_widget_gpu_title")
        case .temperature: L("dock_widget_temperature_title")
        case .network: L("dock_widget_network_title")
        case .battery: L("dock_widget_battery_title")
        case .calendar: L("dock_widget_calendar_title")
        case .clock: L("dock_widget_clock_title")
        case .disk: L("dock_widget_disk_title")
        case .volume: L("dock_widget_volume_title")
        case .worldClock: L("dock_widget_world_clock_title")
        }
        return Self.isMissingEntry(text) ? self.title : text
    }

    fileprivate var localizedSummary: String {
        let text = switch self {
        case .cpu: L("dock_widget_cpu_summary")
        case .memory: L("dock_widget_memory_summary")
        case .gpu: L("dock_widget_gpu_summary")
        case .temperature: L("dock_widget_temperature_summary")
        case .network: L("dock_widget_network_summary")
        case .battery: L("dock_widget_battery_summary")
        case .calendar: L("dock_widget_calendar_summary")
        case .clock: L("dock_widget_clock_summary")
        case .disk: L("dock_widget_disk_summary")
        case .volume: L("dock_widget_volume_summary")
        case .worldClock: L("dock_widget_world_clock_summary")
        }
        return Self.isMissingEntry(text) ? self.summary : text
    }

    /// `L` returns the key itself when no table has an entry for it.
    private static func isMissingEntry(_ text: String) -> Bool {
        text.hasPrefix("dock_widget_")
    }
}
