import SwiftUI

/// A two-pane shell for the Settings screen on regular-width layouts (iPad and
/// macOS). The sidebar carries the category list with a search field pinned to
/// its top; the detail column shows the selected section's form. The owning
/// view supplies its section model and filtered detail content, so navigation
/// stays in sync with Settings search and deep links.
///
/// The sidebar is a `ScrollView` of custom buttons rather than a `List`:
/// `List(selection:)` on macOS forces AppKit's solid accent selection bar,
/// which hid the accent icon and clipped long labels behind heavy List insets.
/// Here each row draws its own subtle translucent pill when selected, keeps
/// the leading icon tinted, and lets the title take the full row width.
/// The sidebar's proportions: the pointer's on the Mac, a finger's on iPad.
enum SettingsSidebarMetrics {
    #if os(macOS)
    static let symbol: CGFloat = 14
    static let rowPadding: CGFloat = 6
    static let width: (min: CGFloat, ideal: CGFloat, max: CGFloat) = (200, 215, 260)
    #else
    static let symbol: CGFloat = 18
    static let rowPadding: CGFloat = 11
    static let width: (min: CGFloat, ideal: CGFloat, max: CGFloat) = (255, 290, 320)
    #endif
}

struct SettingsSplitView<Section: Hashable & Identifiable, SidebarLabel: View, Detail: View>: View {
    /// The sections, in groups set apart by a little space.
    let groups: [[Section]]
    @Binding var selection: Section?
    @Binding var searchText: String
    var onBack: (() -> Void)?
    /// The row content for a section. Receives whether the section is the
    /// current selection so the label can tint its icon and text accordingly.
    @ViewBuilder let sidebarLabel: (Section, _ isSelected: Bool) -> SidebarLabel
    @ViewBuilder let detail: (Section) -> Detail

    var body: some View {
        NavigationSplitView(columnVisibility: .constant(.all)) {
            VStack(spacing: 0) {
                settingsSearchField
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(groups.flatMap { $0 }) { section in
                            // Results belong to no one page, so none is marked.
                            let isSelected = selection?.id == section.id && searchText.isEmpty
                            Button {
                                selection = section
                            } label: {
                                sidebarLabel(section, isSelected)
                                    .lineLimit(1)
                                    .fixedSize(horizontal: false, vertical: true)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .padding(.vertical, SettingsSidebarMetrics.rowPadding)
                                    .padding(.horizontal, 10)
                                    .background {
                                        if isSelected {
                                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                                .fill(Color.primary.opacity(0.11))
                                        }
                                    }
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(isSelected ? .isSelected : [])
                            .padding(.top, startsGroup(section) ? 12 : 0)
                        }
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 8)
                }
            }
            .navigationSplitViewColumnWidth(
                min: SettingsSidebarMetrics.width.min,
                ideal: SettingsSidebarMetrics.width.ideal,
                max: SettingsSidebarMetrics.width.max
            )
            .toolbar(removing: .sidebarToggle)
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if let onBack {
                    ToolbarItem(placement: .topBarLeading) {
                        Button(action: onBack) { Label("Back", systemImage: "chevron.backward") }
                    }
                }
            }
            #endif
            .navigationTitle("Settings")
        } detail: {
            if let selection { detail(selection) }
        }
    }

    private func startsGroup(_ section: Section) -> Bool {
        groups.dropFirst().contains { $0.first?.id == section.id }
    }

    /// The search field pinned above the sidebar rows. A plain text field with
    /// a magnifier, rather than `.searchable`, so it sits inside the sidebar
    /// column instead of the system placing it in the toolbar.
    private var settingsSearchField: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .foregroundStyle(.secondary)
                .font(.callout)
            TextField("Search", text: $searchText)
                .textFieldStyle(.plain)
                .font(.callout)
            if !searchText.isEmpty {
                Button {
                    searchText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                        .font(.callout)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clear Search")
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        }
        .padding(.horizontal, 12)
        .padding(.top, 8)
        .padding(.bottom, 4)
    }
}
