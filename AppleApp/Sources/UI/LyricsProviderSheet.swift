import SwiftUI
import BitChordShared

/// Upstream's `LyricsProviderSheet` (LyricsProviderSheet.kt): the per-track
/// provider picker. Every enabled source with its live state — a found source
/// applies instantly from the lines the race already brought back, a missed
/// one stays put because its attempt already failed for this track, and the
/// source in use reads as current.
struct LyricsProviderSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        NavigationStack {
            List {
                ForEach(orderedSources) { source in
                    providerRow(source)
                }
            }
            .navigationTitle("Lyrics Source")
            .task { controller.loadLyricsSources() }
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                // The sheet stays up, so the rows show the search as it runs.
                ToolbarItem(placement: .cancellationAction) {
                    Button("Search Again", systemImage: "arrow.clockwise") { controller.refetchLyrics() }
                        .labelStyle(.iconOnly)
                        .disabled(controller.lyricsLoading || controller.current == nil)
                        .help("Search again for this track")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 420)
        #endif
    }

    /// The enabled sources, tried top to bottom — the same order the settings
    /// keep, so the picker reads in the order the search actually ran.
    private var orderedSources: [LyricsSourceOption] {
        let saved = LyricsSourceNames.normalizeList(
            PlatformSettings.shared.getString(key: "lyrics_source_order", default: LyricsSourceNames.defaultEnabled)
        ).split(separator: ",").map(String.init)
        let enabled = Set(LyricsSourceNames.normalizeList(
            PlatformSettings.shared.getString(key: "lyrics_sources", default: LyricsSourceNames.defaultEnabled)
        ).split(separator: ",").map(String.init))
        let known = LyricsSourceOption.all.filter { enabled.contains($0.name) }
        let fromSaved = saved.compactMap { id in known.first { $0.name == id } }
        return fromSaved + known.filter { source in !saved.contains(source.name) }
    }

    @ViewBuilder
    private func providerRow(_ source: LyricsSourceOption) -> some View {
        let state = controller.lyricsProviderStates[source.name] ?? .notFetched
        let isCurrent = controller.lyricsSourceLabel == source.label
            || controller.lyricsProviderChoice == source.name
        let row = HStack(spacing: 12) {
            Text(source.label)
                .foregroundStyle(state == .notFound || state == .blocked ? .secondary : .primary)
            Spacer(minLength: 8)
            status(state, isCurrent: isCurrent)
        }
        .contentShape(Rectangle())
        Group {
            if state == .found, !isCurrent {
                Button {
                    controller.selectLyricsProvider(named: source.name)
                    dismiss()
                } label: {
                    row
                }
                .buttonStyle(.plain)
                .accessibilityHint("Switches this track to \(source.label) now")
            } else {
                row
                    .accessibilityElement(children: .combine)
            }
        }
    }

    /// One tick, on the source in use. The others say only what sets them
    /// apart: a source with lyrics needs no mark, since its row can be tapped.
    @ViewBuilder
    private func status(_ state: LyricsSourceState, isCurrent: Bool) -> some View {
        if isCurrent, state != .blocked, state != .fetching {
            Image(systemName: "checkmark")
                .fontWeight(.semibold)
                .foregroundStyle(.tint)
                .accessibilityLabel("In use")
        } else {
            switch state {
            case .fetching:
                ProgressView().controlSize(.small).accessibilityLabel("Searching")
            case .notFound:
                Text("No Lyrics").font(.subheadline).foregroundStyle(.tertiary)
            case .blocked:
                Text("Unavailable").font(.subheadline).foregroundStyle(.tertiary)
                    .accessibilityHint("This provider blocks third-party apps")
            case .found, .notFetched:
                EmptyView()
            }
        }
    }
}
