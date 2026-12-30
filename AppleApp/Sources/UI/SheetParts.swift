import SwiftUI
import BitChordShared

/// The round close button of a sheet that draws its own head.
struct SheetCloseButton: View {
    var label = String(localized: "Close")
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 12, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 30, height: 30)
                .background(.quaternary.opacity(0.7), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.cancelAction)
        .accessibilityLabel(label)
        .help(label)
    }
}

extension View {
    /// A group of rows on a sheet.
    func sheetCard() -> some View {
        frame(maxWidth: .infinity, alignment: .leading)
            .background(.quaternary.opacity(0.45), in: .rect(cornerRadius: Theme.Metrics.cardRadius, style: .continuous))
            .clipShape(.rect(cornerRadius: Theme.Metrics.cardRadius, style: .continuous))
    }

    /// The artwork's own light over the head of a sheet, gone by the first card.
    func sheetGlow(_ entry: QueueEntry?) -> some View {
        background(alignment: .top) {
            ArtworkView(entry: entry, side: 260)
                .frame(maxWidth: .infinity)
                .scaleEffect(x: 2.4, y: 1.2)
                .blur(radius: 70)
                .opacity(0.42)
                .mask(LinearGradient(colors: [.black, .clear], startPoint: .top, endPoint: .bottom))
                .frame(height: 260)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }
}

/// The heading over a [sheetCard].
struct SheetHeading: View {
    let text: LocalizedStringKey
    init(_ text: LocalizedStringKey) { self.text = text }

    var body: some View {
        Text(text)
            .font(.headline)
            .padding(.horizontal, 4)
            .accessibilityAddTraits(.isHeader)
    }
}

/// Up to three covers fanned behind one another, for what is about to be added.
struct CoverStack: View {
    let covers: [String]
    let side: CGFloat

    var body: some View {
        let shown = Array(covers.prefix(3))
        ZStack {
            if shown.isEmpty {
                Image(systemName: "music.note")
                    .font(.system(size: side * 0.4, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: side, height: side)
                    .background(.quaternary, in: .rect(cornerRadius: side * 0.16, style: .continuous))
            }
            ForEach(Array(shown.enumerated().reversed()), id: \.offset) { place, cover in
                ArtworkView(url: cover, data: nil, side: side)
                    .clipShape(.rect(cornerRadius: side * 0.16, style: .continuous))
                    .shadow(color: .black.opacity(0.28), radius: 4, y: 2)
                    .scaleEffect(1 - CGFloat(place) * 0.12)
                    .offset(x: CGFloat(place) * side * 0.17)
            }
        }
        .padding(.trailing, CGFloat(max(shown.count - 1, 0)) * side * 0.12)
        .accessibilityHidden(true)
    }
}
