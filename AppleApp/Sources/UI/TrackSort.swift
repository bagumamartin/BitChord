import Foundation

/// The order a playlist is read and played in. Only here: the playlist itself
/// stays as it is on the account.
enum TrackSort: String, CaseIterable, Identifiable {
    case playlist = "Default"
    case reversed = "Reverse Order"
    case titleAsc = "Title (A–Z)"
    case titleDesc = "Title (Z–A)"
    case artist = "Artist"
    case album = "Album"
    case length = "Length"
    var id: String { rawValue }

    func applied(to songs: [DetailPageModel.SongPayload]) -> [DetailPageModel.SongPayload] {
        switch self {
        case .playlist: return songs
        case .reversed: return songs.reversed()
        case .titleAsc: return byText(songs) { $0.title }
        case .titleDesc: return byText(songs, descending: true) { $0.title }
        case .artist: return byText(songs) { $0.artist }
        case .album: return byText(songs) { $0.albumName ?? "" }
        case .length:
            return ordered(songs, by: { QueueEntry.seconds(fromDurationText: $0.durationText) ?? .infinity }, before: <)
        }
    }

    /// As Finder sorts names, with what has none at the end either way.
    private func byText(
        _ songs: [DetailPageModel.SongPayload], descending: Bool = false,
        _ text: (DetailPageModel.SongPayload) -> String
    ) -> [DetailPageModel.SongPayload] {
        ordered(songs, by: text) { a, b in
            if a.isEmpty || b.isEmpty { return !a.isEmpty && b.isEmpty }
            return a.localizedStandardCompare(b) == (descending ? .orderedDescending : .orderedAscending)
        }
    }

    /// Songs that sort alike keep the playlist's order.
    private func ordered<Key>(
        _ songs: [DetailPageModel.SongPayload], by key: (DetailPageModel.SongPayload) -> Key, before: (Key, Key) -> Bool
    ) -> [DetailPageModel.SongPayload] {
        songs.enumerated().map { (at: $0.offset, key: key($0.element), song: $0.element) }
            .sorted { a, b in
                if before(a.key, b.key) { return true }
                return !before(b.key, a.key) && a.at < b.at
            }
            .map(\.song)
    }
}
