import SwiftUI

#if os(macOS)
/// Rows on one rounded pane with hairlines between them: the Mac's answer to an
/// inset grouped list, sized by what it holds rather than by a scroller.
struct SheetCard<Item: Identifiable, Row: View>: View {
    let items: [Item]
    /// Where the hairline starts: under the text, clear of the icon.
    let inset: CGFloat
    let row: (Item) -> Row

    init(_ items: [Item], inset: CGFloat, @ViewBuilder row: @escaping (Item) -> Row) {
        self.items = items
        self.inset = inset
        self.row = row
    }

    var body: some View {
        VStack(spacing: 0) {
            ForEach(items) { item in
                row(item)
                if item.id != items.last?.id {
                    Divider().padding(.leading, inset)
                }
            }
        }
        .background(.primary.opacity(0.05))
        .clipShape(.rect(cornerRadius: 12, style: .continuous))
    }
}
#endif

/// A row that lights up under the pointer on the Mac and leaves the press to
/// the list elsewhere.
struct SheetRowButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        SheetRowLabel(configuration: configuration)
    }

    private struct SheetRowLabel: View {
        let configuration: Configuration
        @State private var hovering = false

        var body: some View {
            configuration.label
                #if os(macOS)
                .background(.primary.opacity(configuration.isPressed ? 0.12 : hovering ? 0.06 : 0))
                .onHover { hovering = $0 }
                #else
                .opacity(configuration.isPressed ? 0.5 : 1)
                #endif
        }
    }
}

extension View {
    /// The whole row takes the click. The list pads its own rows on iPhone and
    /// iPad; on the Mac the row brings its padding.
    func sheetRow() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            #if os(macOS)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            #endif
            .contentShape(Rectangle())
    }
}
