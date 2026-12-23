import SwiftUI

/// One Recap in the Library's "Your Recaps" shelf, as YouTube Music lays them
/// out: a square of YouTube's artwork, every one the same size, the title and
/// song count under it. The card opens the playlist, as any other card does;
/// the play button on the artwork plays the Recap itself, the story.
struct RecapCardView: View {
    let entry: RecapEntry
    let width: CGFloat
    var onPlayStory: () -> Void

    var body: some View {
        // The card and its play button are siblings in a ZStack: a play tap
        // must not also open the playlist.
        ZStack(alignment: .topTrailing) {
            PushLink(destination: DetailView(browseId: entry.browseId, initialTitle: entry.title)) {
                VStack(alignment: .leading, spacing: 8) {
                    ArtworkView(url: entry.coverUrl, data: nil, side: width, fill: true)
                        .frame(width: width, height: width)
                        .clipShape(.rect(cornerRadius: 14, style: .continuous))
                        .shadow(color: .black.opacity(0.15), radius: 6, y: 3)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(entry.title)
                            .font(Theme.Fonts.itemTitle)
                            .foregroundStyle(.primary)
                            // Two lines kept for every card, so they line up.
                            .lineLimit(2, reservesSpace: true)
                            .multilineTextAlignment(.leading)
                        if let count = entry.songCount {
                            Text(Counted.songs(count))
                                .font(Theme.Fonts.itemSubtitle)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
                .frame(width: width, alignment: .topLeading)
                .contentShape(.rect)
            }
            .buttonStyle(RecapCardPressStyle())
            .contextMenu { RecapCardActions(entry: entry) }
            .accessibilityLabel("\(entry.title), \(entry.songCount.map { Counted.songs($0) } ?? "")")

            Button(action: onPlayStory) {
                Image(systemName: "play.fill")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                    .frame(width: 36, height: 36)
                    .background(.ultraThinMaterial, in: Circle())
                    .environment(\.colorScheme, .dark)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .padding(8)
            .frame(width: width, height: width, alignment: .bottomTrailing)
            .accessibilityLabel(String(localized: "Play \(entry.title)"))
            .accessibilityHint(String(localized: "Opens your Recap"))
        }
        .accessibilityElement(children: .contain)
    }
}

/// The press effect for a Recap card: a ButtonStyle, so it never fights taps,
/// scrolling or the context menu the way a long-press gesture does.
private struct RecapCardPressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// The context menu for a Recap card: Play, Shuffle, Add to Queue, Open
/// Playlist, Share — built from the existing playlist actions.
struct RecapCardActions: View {
    let entry: RecapEntry
    @Environment(PlaybackController.self) private var controller
    @Environment(AppModel.self) private var appModel
    @Environment(RecapStore.self) private var store

    var body: some View {
        Button("Play", systemImage: "play.fill") {
            Task { await play(shuffle: false) }
        }
        Button("Shuffle", systemImage: "shuffle") {
            Task { await play(shuffle: true) }
        }
        Button("Add to Queue", systemImage: "text.badge.plus") {
            Task { await addToQueue() }
        }
        Button("Open Playlist", systemImage: "arrow.up.right.square") {
            appModel.pendingDetail = .detail(browseId: entry.browseId, title: entry.title)
        }
        ShareLink(item: URL(string: "https://music.youtube.com/playlist?list=\(entry.browseId.hasPrefix("VL") ? String(entry.browseId.dropFirst(2)) : entry.browseId)")!) {
            Label("Share", systemImage: "square.and.arrow.up")
        }
    }

    private func play(shuffle: Bool) async {
        guard let songs = try? await store.songs(for: entry) else { return }
        let entries = songs.map { $0.asEntry(fallbackArt: entry.coverUrl) }
        guard !entries.isEmpty else { return }
        controller.play(entries, context: entry.title, contextID: entry.browseId,
            shuffleRequested: shuffle, shuffleStart: true)
    }

    private func addToQueue() async {
        guard let songs = try? await store.songs(for: entry) else { return }
        for song in songs {
            controller.addToQueue(song.asEntry(fallbackArt: entry.coverUrl))
        }
    }
}
