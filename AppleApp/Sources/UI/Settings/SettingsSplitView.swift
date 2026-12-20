import SwiftUI

/// A two-pane shell for the Settings screen on regular-width layouts (iPad and
/// macOS). The sidebar carries the category list with a search field pinned to
/// its top; the detail column shows the selected section's form. The owning
/// view supplies its section model and filtered detail content, so navigation
/// stays in sync with Settings search and deep links.
struct SettingsSplitView<Section: Hashable & Identifiable, SidebarLabel: View, Detail: View>: View {
    let sections: [Section]
    @Binding var selection: Section?
    @Binding var searchText: String
    @ViewBuilder let sidebarLabel: (Section) -> SidebarLabel
    @ViewBuilder let detail: (Section) -> Detail

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            List(selection: $selection) {
                ForEach(sections) { section in
                    sidebarLabel(section)
                }
            }
            .listStyle(.sidebar)
            .navigationSplitViewColumnWidth(min: 260, ideal: 290, max: 340)
            .toolbar(removing: .sidebarToggle)
            #if os(iOS)
            .searchable(
                text: $searchText,
                placement: .navigationBarDrawer(displayMode: .always),
                prompt: "Search settings"
            )
            .navigationBarTitleDisplayMode(.inline)
            #else
            .searchable(
                text: $searchText,
                placement: .sidebar,
                prompt: "Search settings"
            )
            #endif
            .navigationTitle("Settings")
        } detail: {
            if let selection, sections.contains(where: { $0.id == selection.id }) {
                detail(selection)
            } else {
                ContentUnavailableView("No Settings", systemImage: "gearshape")
            }
        }
    }
}
