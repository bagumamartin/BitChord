import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The listener's Home order and visibility, in one sheet: tick a row to keep
/// it on Home, drag it by its handle to move it, and Reset puts the feed's own
/// order back with every row on.
///
/// Port of upstream `HomeLayoutDialog` (HomeLayoutDialog.kt). The upstream
/// uses a custom drag gesture against a fixed row pitch; this port uses
/// SwiftUI's built-in `EditMode` drag-to-reorder on a `List`, which is the
/// native interaction and is accessible without extra work. Tap a row to
/// show or hide it; tap Edit to drag rows into a new order.
struct HomeLayoutEditorSheet: View {
    /// The feed as it currently stands, in the feed's own order, so the sheet
    /// can show rows the listener has never arranged and keep saved rows that
    /// have disappeared for now available to switch back on.
    let naturalSections: [HomeSectionPref]
    @Binding var isPresented: Bool

        #if os(iOS)
    @Environment(\.editMode) private var editMode
        #endif

    private var prefs: HomePrefs { .shared }

    /// The Speed Dial switch, persisted through `HomePrefs` like the layout.
    private var speedDialEnabled: Binding<Bool> {
        Binding(
            get: { prefs.speedDialEnabled },
            set: { prefs.setSpeedDialEnabled($0) }
        )
    }

    /// The editable merge of the saved layout and the feed's current rows.
    private var editable: [HomeSectionPref] {
        prefs.layout.editableSections(natural: naturalSections)
    }

        #if os(iOS)
    private var isEditing: Bool { editMode?.wrappedValue == .active }
        #else
    private var isEditing: Bool { false }
        #endif

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(editable) { section in
                        HomeLayoutEditorRow(
                            section: section,
                            isEditing: isEditing,
                            onToggle: { toggle(section) }
                        )
                    }
                    .onMove { source, destination in
                        move(source: source, destination: destination)
                    }
                } header: {
                    Text("Sections")
                } footer: {
        #if os(iOS)
                    Text("Tap a row to show or hide it. Tap Edit to drag rows into a new order.")
        #else
                    Text("Click a row to show or hide it. Drag rows to reorder them.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
        #endif
                }
                Section {
                    Toggle("Speed Dial", isOn: speedDialEnabled)
                } footer: {
                    Text("Show YouTube's Listen again shelf as a grid on Home.")
        #if os(macOS)
                        .font(.caption)
                        .foregroundStyle(.secondary)
        #endif
                }
            }
            .navigationTitle("Customize Home")
        #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
        #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") { isPresented = false }
                }
        #if os(iOS)
                ToolbarItem(placement: .primaryAction) {
                    EditButton()
                }
        #endif
            }
            .safeAreaInset(edge: .bottom) {
                Button("Reset to Default") {
                    prefs.resetLayout()
                }
                .disabled(prefs.layout.isDefault)
                .buttonStyle(.bordered)
                .padding()
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #else
        // A sheet sizes to its content on the Mac; give the list a window.
        .frame(minWidth: 420, minHeight: 360)
        #endif
    }

    private func toggle(_ section: HomeSectionPref) {
        let current = prefs.layout.editableSections(natural: naturalSections)
        let updated = current.map { row in
            row.key == section.key
                ? HomeSectionPref(key: row.key, title: row.title, visible: !row.visible)
                : row
        }
        prefs.setLayout(HomeLayout(sections: updated))
    }

    private func move(source: IndexSet, destination: Int) {
        var current = prefs.layout.editableSections(natural: naturalSections)
        current.move(fromOffsets: source, toOffset: destination)
        prefs.setLayout(HomeLayout(sections: current))
    }
}

/// One row of the Home layout editor: a visibility toggle and the section's
/// title. In edit mode the row becomes a drag handle for reordering.
private struct HomeLayoutEditorRow: View {
    let section: HomeSectionPref
    let isEditing: Bool
    let onToggle: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: section.visible ? "checkmark.circle.fill" : "circle")
                .foregroundStyle(section.visible ? Color.accentColor : .secondary)
                .font(.title3)
            Text(section.title.localizedLabel)
                .foregroundStyle(section.visible ? .primary : .secondary)
                .lineLimit(1)
            Spacer()
            if !section.visible {
                Text("Hidden")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .contentShape(.rect)
        .onTapGesture {
            guard !isEditing else { return }
            onToggle()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(section.title.localizedLabel)
        .accessibilityValue(section.visible ? "Shown" : "Hidden")
        .accessibilityHint(
            isEditing
                ? "Drag to reorder"
                : (section.visible ? "Tap to hide on Home" : "Tap to show on Home")
        )
        .accessibilityAddTraits(isEditing ? [] : .isButton)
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
