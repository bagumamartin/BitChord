import SwiftUI
#if os(iOS)
import UIKit
#else
import AppKit
#endif

/// A horizontal picker for the app's alternate icons. Shows each icon's
/// preview tile with its name below; the active icon gets an accent ring.
/// On iOS the system switches the home-screen icon via `setAlternateIconName`.
/// On macOS the dock icon is swapped directly and the choice is persisted in
/// `UserDefaults` so `applySavedMacIcon()` can restore it on launch.
struct AppIconPicker: View {
    struct IconOption: Identifiable {
        let id: String
        let name: String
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
        IconOption(id: "monochrome", name: "Monochrome", iconName: "AppIconMonochrome", previewAsset: "AppIconMonochromePreview", dockAsset: "AppIconMonochromeDock"),
        IconOption(id: "glassDark", name: "Liquid Glass Dark", iconName: "AppIconGlassDark", previewAsset: "AppIconGlassDarkPreview", dockAsset: "AppIconGlassDarkDock"),
        IconOption(id: "glassClear", name: "Liquid Glass Clear", iconName: "AppIconGlassClear", previewAsset: "AppIconGlassClearPreview", dockAsset: "AppIconGlassClearDock"),
    ]

    #if os(macOS)
    private static let macIconDefaultsKey = "mac_app_icon_choice"
    #endif

    @State private var selectedId: String = AppIconPicker.currentSelectionId()

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Label("App icon", systemImage: "square.grid.2x2")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 16) {
                    ForEach(Self.options) { option in
                        Button {
                            select(option)
                        } label: {
                            VStack(spacing: 6) {
                                Image(option.previewAsset)
                                    .resizable()
                                    .aspectRatio(1, contentMode: .fit)
                                    .frame(width: 64, height: 64)
                                    .clipShape(RoundedRectangle(cornerRadius: 15, style: .continuous))
                                    .overlay {
                                        RoundedRectangle(cornerRadius: 15, style: .continuous)
                                            .strokeBorder(
                                                selectedId == option.id ? Color.accentColor : Color.primary.opacity(0.12),
                                                lineWidth: selectedId == option.id ? 2 : 1
                                            )
                                    }
                                Text(option.name)
                                    .font(.caption)
                                    .foregroundStyle(selectedId == option.id ? Color.accentColor : Color.primary)
                                    .lineLimit(1)
                            }
                            .frame(width: 80)
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(.vertical, 4)
            }
        }
        .onAppear {
            selectedId = Self.currentSelectionId()
        }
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
