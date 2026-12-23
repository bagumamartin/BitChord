import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// The app's icons side by side, each with its name; the one in use is ringed.
/// On iOS the system switches the home-screen icon via `setAlternateIconName`.
/// On macOS the dock icon is swapped directly and the choice is persisted in
/// `UserDefaults` so `applySavedMacIcon()` can restore it on launch.
struct AppIconPicker: View {
    struct IconOption: Identifiable {
        let id: String
        let name: LocalizedStringKey
        let iconName: String?
        let previewAsset: String
        /// The Dock image on macOS: `applicationIconImage` displays an image
        /// as-is — the system squircle that shapes the bundle icon never
        /// touches it — so the Dock assets carry the system mask and margins
        /// baked in, cut from the system's own rendering of the bundle icon.
        /// Read only on macOS; iOS picks its icon through `iconName`.
        let dockAsset: String?
    }

    private static let options: [IconOption] = [
        IconOption(id: "default", name: "Default", iconName: nil, previewAsset: "AppIconPreviewDefaultPreview", dockAsset: nil),
        IconOption(id: "monochrome", name: "Mono", iconName: "AppIconMonochrome", previewAsset: "AppIconMonochromePreview", dockAsset: "AppIconMonochromeDock"),
        IconOption(id: "glassDark", name: "Midnight", iconName: "AppIconGlassDark", previewAsset: "AppIconGlassDarkPreview", dockAsset: "AppIconGlassDarkDock"),
        IconOption(id: "glassClear", name: "Graphite", iconName: "AppIconGlassClear", previewAsset: "AppIconGlassClearPreview", dockAsset: "AppIconGlassClearDock"),
    ]

    #if os(macOS)
    private static let macIconDefaultsKey = "mac_app_icon_choice"
    #endif

    @State private var selectedId: String = AppIconPicker.currentSelectionId()

    var body: some View {
        HStack(alignment: .top, spacing: 0) {
            ForEach(Self.options) { option in
                Button { select(option) } label: { tile(option) }
                    .buttonStyle(.plain)
                    .frame(maxWidth: .infinity)
                    .accessibilityAddTraits(selectedId == option.id ? .isSelected : [])
            }
        }
        .padding(.vertical, 8)
        .onAppear {
            selectedId = Self.currentSelectionId()
        }
    }

    private func tile(_ option: IconOption) -> some View {
        let selected = selectedId == option.id
        return VStack(spacing: 8) {
            Image(option.previewAsset)
                .resizable()
                .aspectRatio(1, contentMode: .fit)
                .frame(width: 60, height: 60)
                .clipShape(RoundedRectangle(cornerRadius: 13.5, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: 13.5, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                }
                // The ring stands clear of the icon, so it reads as a mark
                // around it and never as part of the artwork.
                .padding(4)
                .overlay {
                    if selected {
                        RoundedRectangle(cornerRadius: 17.5, style: .continuous)
                            .strokeBorder(Color.accentColor, lineWidth: 2)
                    }
                }
            Text(option.name)
                .font(.footnote)
                .fontWeight(selected ? .semibold : .regular)
                .foregroundStyle(selected ? Color.primary : Color.secondary)
                .lineLimit(1)
        }
        .contentShape(Rectangle())
    }

    private func select(_ option: IconOption) {
        selectedId = option.id
        #if os(iOS)
        UIApplication.shared.setAlternateIconName(option.iconName) { _ in }
        #else
        if let dockAsset = option.dockAsset {
            NSApplication.shared.applicationIconImage = NSImage(named: dockAsset)
        } else {
            NSApplication.shared.applicationIconImage = nil
        }
        UserDefaults.standard.set(option.id, forKey: Self.macIconDefaultsKey)
        #endif
    }

    private static func currentSelectionId() -> String {
        #if os(iOS)
        let current = UIApplication.shared.alternateIconName
        return options.first { $0.iconName == current }?.id ?? "default"
        #else
        return UserDefaults.standard.string(forKey: macIconDefaultsKey) ?? "default"
        #endif
    }

    #if os(macOS)
    /// Restores the saved dock icon on launch. Call once from the app delegate.
    static func applySavedMacIcon() {
        let savedId = UserDefaults.standard.string(forKey: macIconDefaultsKey) ?? "default"
        guard let option = options.first(where: { $0.id == savedId }), let dockAsset = option.dockAsset else {
            NSApplication.shared.applicationIconImage = nil
            return
        }
        NSApplication.shared.applicationIconImage = NSImage(named: dockAsset)
    }
    #endif
}
