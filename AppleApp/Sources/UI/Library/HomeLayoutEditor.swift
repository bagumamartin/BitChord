import SwiftUI

/// The listener's Home order and visibility, in one sheet: tick a section to
/// keep it on Home and drag it by its handle to move it, both at any time.
/// Reset puts the feed's own order back with every section on.
///
/// Does what upstream `HomeLayoutDialog` (HomeLayoutDialog.kt) does, in the
/// form Apple Music gives its Library editor: selection circles and reorder
/// handles together, both the system's own.
struct HomeLayoutEditorSheet: View {
    /// The feed as it currently stands, in the feed's own order, so the sheet
    /// can show rows the listener has never arranged and keep saved rows that
    /// have disappeared for now available to switch back on.
    let naturalSections: [HomeSectionPref]
    /// A cover from each section, by key, so a row is recognised at a glance.
    let artwork: [String: String]
    @Binding var isPresented: Bool

    @State private var confirmsReset = false

    private var prefs: HomePrefs { .shared }

    /// The editable merge of the saved layout and the feed's current rows.
    private var sections: [HomeSectionPref] {
        prefs.layout.editableSections(natural: naturalSections)
    }

    private var speedDialEnabled: Binding<Bool> {
        Binding(
            get: { prefs.speedDialEnabled },
            set: { prefs.setSpeedDialEnabled($0) }
        )
    }

    var body: some View {
        NavigationStack {
            list
                .navigationTitle("Customize Home")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Reset") { confirmsReset = true }
                            .disabled(prefs.layout.isDefault)
                            .confirmationDialog("Reset to Default", isPresented: $confirmsReset) {
                                Button("Reset to Default", role: .destructive) {
                                    withAnimation { prefs.resetLayout() }
                                }
                            } message: {
                                Text("Every section comes back, in its original order.")
                            }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Done") { isPresented = false }
                    }
                }
        }
        .sensoryFeedback(.selection, trigger: prefs.layout)
        #if os(iOS)
        // Full height: the list is long, and dragging a row needs the room.
        .presentationDetents([.large])
        #else
        // A sheet sizes to its content on the Mac; give the list a window.
        .frame(width: 440, height: 560)
        #endif
    }

    #if os(iOS)
    private var list: some View {
        List(selection: visibleKeys) {
            Section {
                ForEach(sections) { section in
                    HomeLayoutEditorRow(section: section, artworkUrl: artwork[section.key])
                        // Its own background, or a ticked row is also tinted.
                        .listRowBackground(Color(.secondarySystemGroupedBackground))
                }
                .onMove(perform: move)
            } header: {
                Text("Choose what appears on Home, and drag to change the order.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .textCase(nil)
                    .padding(.bottom, 6)
            }
            speedDial.selectionDisabled()
        }
        .environment(\.editMode, .constant(.active))
    }

    /// The ticked rows are the ones Home shows.
    private var visibleKeys: Binding<Set<String>> {
        Binding(
            get: { Set(sections.filter(\.visible).map(\.key)) },
            set: { keys in show { keys.contains($0.key) } }
        )
    }
    #else
    private var list: some View {
        List {
            Section {
                ForEach(sections) { section in
                    HStack {
                        Toggle(isOn: Binding(
                            get: { section.visible },
                            set: { on in show { $0.key == section.key ? on : $0.visible } }
                        )) {
                            HomeLayoutEditorRow(section: section, artworkUrl: artwork[section.key])
                        }
                        .toggleStyle(.checkbox)
                        Spacer(minLength: 12)
                        Image(systemName: "line.3.horizontal")
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                }
                .onMove(perform: move)
            } header: {
                Text("Choose what appears on Home, and drag to change the order.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .padding(.bottom, 4)
            }
            speedDial
        }
    }
    #endif

    private var speedDial: some View {
        Section {
            Toggle("Speed Dial", isOn: speedDialEnabled)
        } footer: {
            Text("Show YouTube's Listen again shelf as a grid on Home.")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func show(_ visible: (HomeSectionPref) -> Bool) {
        let rows = sections
        let updated = rows.map { HomeSectionPref(key: $0.key, title: $0.title, visible: visible($0)) }
        // The list writes its selection back when it appears; that is not a
        // choice, and saving it would pin today's order.
        guard updated != rows else { return }
        prefs.setLayout(HomeLayout(sections: updated))
    }

    private func move(source: IndexSet, destination: Int) {
        var rows = sections
        rows.move(fromOffsets: source, toOffset: destination)
        guard rows != sections else { return }
        prefs.setLayout(HomeLayout(sections: rows))
    }
}

/// One section: a cover from it, or its symbol, and its title.
private struct HomeLayoutEditorRow: View {
    let section: HomeSectionPref
    let artworkUrl: String?

    #if os(iOS)
    private static let side: CGFloat = 40
    #else
    private static let side: CGFloat = 32
    #endif

    var body: some View {
        HStack(spacing: 12) {
            thumbnail
                .frame(width: Self.side, height: Self.side)
                .clipShape(.rect(cornerRadius: 7, style: .continuous))
                .accessibilityHidden(true)
            Text(section.title.localizedLabel)
                .lineLimit(2)
        }
        .opacity(section.visible ? 1 : 0.45)
        .animation(.easeOut(duration: 0.15), value: section.visible)
    }

    @ViewBuilder
    private var thumbnail: some View {
        if let artworkUrl {
            ArtworkView(url: artworkUrl, data: nil, side: Self.side)
        } else {
            Image(systemName: symbol)
                .font(.system(size: Self.side * 0.42, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(.quaternary)
        }
    }

    private var symbol: String {
        switch section.key {
        case HomeLayout.topPicks: "sparkles"
        case HomeLayout.findYourMood: "face.smiling"
        case HomeLayout.recents: "clock"
        default: "square.stack"
        }
    }
}

/// A button that opens the Home layout editor, for the Home page's toolbar.
struct CustomizeHomeButton: View {
    @Binding var isPresented: Bool

    private var prefs: HomePrefs { .shared }

    var body: some View {
        Button { isPresented = true } label: {
            Image(systemName: "slider.horizontal.3")
        }
        .help("Customize Home")
        .accessibilityLabel("Customize Home sections")
    }
}
