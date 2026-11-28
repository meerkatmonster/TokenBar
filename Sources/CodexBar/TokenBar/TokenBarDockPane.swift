import SwiftUI
import TokenBarDock

/// Settings for the panels beside the Dock: which widgets show, their priority, and how the panels look.
@MainActor
struct TokenBarDockPane: View {
    @Bindable var model: TokenBarDockSettings

    var body: some View {
        Form {
            Section {
                Toggle(isOn: self.$model.preferences.showsSystemStatsPanel) {
                    SettingsRowLabel(
                        "Show widgets beside the Dock",
                        subtitle: "A strip of system readouts at the end of the Dock opposite the usage panel.")
                }
            }

            Section {
                ForEach(self.model.preferences.widgetOrder, id: \.self) { kind in
                    TokenBarDockWidgetRow(model: self.model, kind: kind)
                }
                .onMove { source, destination in
                    self.model.moveWidgets(fromOffsets: source, toOffset: destination)
                }
            } header: {
                Text("Widgets")
            } footer: {
                Text(
                    "Widgets appear in this order. When more apps open and the Dock gets crowded, "
                        + "widgets at the bottom of the list are hidden first and return when there is room. "
                        + "Drag a row, or use the arrows, to change its priority.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            .disabled(!self.model.preferences.showsSystemStatsPanel)

            if let advice = self.model.capacityAdvice {
                Section {
                    Text(advice.summary)
                    TokenBarCapacityFindingRow(title: "Memory", symbolName: "memorychip", finding: advice.memory)
                    TokenBarCapacityFindingRow(title: "Disk", symbolName: "internaldrive", finding: advice.disk)
                } header: {
                    Text("Is this Mac enough?")
                } footer: {
                    Text(
                        "Token Bar records memory use, memory pressure, swap, and disk space while it runs, "
                            + "and judges the last 30 days. It recommends more memory only when the Mac is "
                            + "short on it consistently, not after one heavy day.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle(isOn: self.$model.preferences.showsUsagePanel) {
                    SettingsRowLabel(
                        "Show usage beside the Dock",
                        subtitle: "Session and weekly quota for your providers. Click it for the full usage menu.")
                }
                Picker("Width", selection: self.$model.preferences.usageWidthInTiles) {
                    ForEach(Array(DockPanelConfiguration.widthRange), id: \.self) { tiles in
                        Text("\(tiles) Dock icons").tag(tiles)
                    }
                }
                .disabled(!self.model.preferences.showsUsagePanel)
                Picker("Side", selection: self.usageSide) {
                    Text("After the Dock").tag(true)
                    Text("Before the Dock").tag(false)
                }
            } header: {
                Text("Usage panel")
            } footer: {
                Text("The widget strip takes the other end of the Dock.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Section {
                Picker("Size", selection: self.$model.preferences.matchesDockSize) {
                    Text("Readable").tag(false)
                    Text("Match Dock size").tag(true)
                }
                Picker("Style", selection: self.$model.preferences.style) {
                    Text("Glass").tag(DockPanelStyle.glass)
                    Text("Solid dark").tag(DockPanelStyle.dark)
                }
                Picker("When the Dock is crowded", selection: self.$model.preferences.shrinksWhenCrowded) {
                    Text("Shrink the usage panel").tag(true)
                    Text("Keep its size and float above the Dock").tag(false)
                }
                Toggle(isOn: self.$model.preferences.showsOverFullScreenApps) {
                    SettingsRowLabel(
                        "Show over full-screen apps",
                        subtitle: "The Dock hides in full-screen Spaces, and so do the panels unless this is on.")
                }
            } header: {
                Text("Appearance")
            } footer: {
                Text("Readable keeps the panels at standard Dock size even when the Dock itself is set smaller.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
    }

    /// True when the usage panel sits after (right of, or below) the Dock.
    private var usageSide: Binding<Bool> {
        Binding(
            get: { self.model.preferences.usagePlacement != .dockLeading },
            set: { self.model.preferences.usagePlacement = $0 ? .dockTrailing : .dockLeading })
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
                        Text(self.kind.title)
                        Text(isWaitingForRoom ? "Hidden for now — the Dock has no room" : self.kind.summary)
                            .font(.footnote)
                            .foregroundStyle(isWaitingForRoom ? AnyShapeStyle(.orange) : AnyShapeStyle(.secondary))
                    }
                } icon: {
                    Image(systemName: self.kind.symbolName)
                        .frame(width: 20)
                }
            }
            .toggleStyle(.checkbox)

            Spacer(minLength: 8)

            Button {
                self.model.move(self.kind, by: -1)
            } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(order.first == self.kind)
            .help("Higher priority")
            .accessibilityLabel("Move \(self.kind.title) up")

            Button {
                self.model.move(self.kind, by: 1)
            } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(order.last == self.kind)
            .help("Lower priority")
            .accessibilityLabel("Move \(self.kind.title) down")
        }
        .buttonStyle(.borderless)
    }
}

/// The world clock's zone: the current choice, and a searchable list of every zone the system knows.
private struct TokenBarWorldClockZonePicker: View {
    @Binding var identifier: String
    @State private var isPresented = false
    @State private var query = ""

    var body: some View {
        HStack(spacing: 6) {
            Text("Time zone")
                .foregroundStyle(.secondary)
            Button {
                self.query = ""
                self.isPresented = true
            } label: {
                HStack(spacing: 4) {
                    Text("\(DockWorldClock.placeLabel(for: self.identifier)) (\(self.identifier))")
                    Image(systemName: "chevron.up.chevron.down")
                        .imageScale(.small)
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .accessibilityLabel("World clock time zone, \(self.identifier)")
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
            TextField("Search time zones", text: self.$query)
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
                                .accessibilityLabel("Selected")
                        }
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }
            .listStyle(.plain)
            .overlay {
                if self.matches.isEmpty {
                    Text("No matching time zones")
                        .foregroundStyle(.secondary)
                }
            }
        }
        .padding(10)
        .frame(width: 300, height: 360)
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
        case .collecting: "Learning"
        case .comfortable: "Comfortable"
        case .tight: "Tight"
        case .upgrade: "Upgrade suggested"
        }
    }

    private var verdictColor: Color {
        switch self.finding.verdict {
        case .collecting: .secondary
        case .comfortable: .green
        case .tight: .orange
        case .upgrade: .red
        }
    }
}
