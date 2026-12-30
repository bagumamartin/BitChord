import Foundation

/// One playable entry in the queue. Wraps either a local file path or a
/// resolved stream URL; metadata mirrors upstream's `Song` row.
struct QueueEntry: Identifiable, Hashable, Sendable, Codable {
    let id: String
    var title: String
    var artist: String
    var source: String
    var thumbnailUrl: String?
    var durationText: String?
    var albumName: String?
    var artworkData: Data?
    /// The audio is already on a disk this device can reach, so it is not something
    /// to download and not a catalogue row to rate.
    ///
    /// True for a file in the device's own library *and* for a file on a remote
    /// library the listener configured — a share on their own server is already saved
    /// as far as they are concerned, and offering to download it would be offering to
    /// copy a file they already have. It is not, and must not be read as, "a path on
    /// this device": a remote row's [source] is an `https` address, so the places that
    /// treat `source` as a filesystem path ask again before they open it.
    var isLocal: Bool
    var fromAutoplay: Bool = false
    var artistId: String? = nil
    var albumId: String? = nil
    var setVideoId: String? = nil
    /// Original position in the list that started this queue. Manual additions have none.
    var contextOrder: Int? = nil

    /// Clean or uncensored edition, or nil when the originating catalogue did not
    /// say.
    ///
    /// Tri-state on purpose, for the same reason it is one in the shared `Song`:
    /// "not stated" and "stated as clean" are different claims, and the cross-source
    /// matcher rejects a candidate whose stated edition contradicts the target's
    /// while refusing to reject one that has simply made no claim.
    var isExplicit: Bool? = nil

    /// Whether this row is a music video rather than catalogue audio.
    ///
    /// Load-bearing beyond the badge: a video's runtime includes a visual intro or
    /// outro, so the matcher must not treat it as evidence about the audio's length,
    /// and a source match is another recording and can be a wrong song altogether.
    var isVideo: Bool = false

    /// Opaque feedback token minted per row by YouTube, used to remove this
    /// entry from the account's listening history. Nil on non-history rows.
    var feedbackToken: String? = nil

    var videoId: String? {
        if source.hasPrefix("yt:") { return String(source.dropFirst(3)) }
        if isLocal { return nil }
        return id
    }

    /// The YouTube id to look this song up by. A source add-on's track has an
    /// id of its own that YouTube has never heard of.
    var youTubeLookupId: String? {
        guard let videoId, videoId.range(of: "^[A-Za-z0-9_-]{11}$", options: .regularExpression) != nil else { return nil }
        return videoId
    }

    /// A podcast episode, played from its publisher's address. Nothing that is
    /// about songs applies to it: lyrics, artwork clips, scrobbles or a blend.
    var isPodcast: Bool { id.hasPrefix(Self.podcastPrefix) }
    private static let podcastPrefix = "podcast:"

    static func podcast(
        id: String, title: String, show: String, audio: URL, thumbnailUrl: String?, durationText: String?
    ) -> QueueEntry {
        QueueEntry(
            id: podcastPrefix + id, title: title, artist: show, source: audio.absoluteString,
            thumbnailUrl: thumbnailUrl, durationText: durationText, albumName: nil,
            artworkData: nil, isLocal: true
        )
    }

    /// Whether Open Album has somewhere to go, or a way to find out.
    var canOpenAlbum: Bool { albumId != nil || (youTubeLookupId != nil && !isVideo) }

    /// Whether Open Artist has a page, or a name worth looking up.
    var canOpenArtist: Bool {
        if artistId != nil { return true }
        let name = artist.trimmingCharacters(in: .whitespacesAndNewlines)
        return !isPodcast && !name.isEmpty && !name.contains("•") && name.caseInsensitiveCompare("Unknown artist") != .orderedSame
    }

    /// "title artist album" for the Automix speech/live guard (upstream
    /// `TransitionPlanner.itemText`).
    var itemText: String {
        [title, artist, albumName ?? "", isPodcast ? "podcast" : ""]
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Upstream `TransitionPlanner.sameAlbum` — the two rows are the same
    /// recording by album id, or by album name + artist.
    func sameAlbum(as other: QueueEntry) -> Bool {
        if let a = albumId, let b = other.albumId, !a.isEmpty, a == b { return true }
        if let a = albumName, let b = other.albumName, !a.isEmpty, a == b, artist == other.artist {
            return true
        }
        return false
    }

    static func youtube(
        videoId: String,
        title: String,
        artist: String,
        thumbnailUrl: String? = nil,
        durationText: String? = nil,
        albumName: String? = nil,
        artistId: String? = nil,
        albumId: String? = nil,
        setVideoId: String? = nil,
        fromAutoplay: Bool = false,
        isExplicit: Bool? = nil,
        feedbackToken: String? = nil
    ) -> QueueEntry {
        QueueEntry(
            id: videoId, title: title, artist: artist, source: "yt:\(videoId)",
            thumbnailUrl: thumbnailUrl, durationText: durationText, albumName: albumName,
            artworkData: nil, isLocal: false, fromAutoplay: fromAutoplay,
            artistId: artistId, albumId: albumId, setVideoId: setVideoId,
            isExplicit: isExplicit, feedbackToken: feedbackToken
        )
    }

    var durationSeconds: Double { Self.seconds(fromDurationText: durationText) ?? 0 }

    /// "3:12" or "1:02:03" in seconds; nil for anything else.
    static func seconds(fromDurationText text: String?) -> Double? {
        let parts = (text ?? "").split(separator: ":").compactMap { Double($0) }
        switch parts.count {
        case 2: return parts[0] * 60 + parts[1]
        case 3: return parts[0] * 3600 + parts[1] * 60 + parts[2]
        default: return nil
        }
    }

    static func formatDuration(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let mins = total / 60
        let secs = total % 60
        let hours = mins / 60
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, mins % 60, secs)
            : String(format: "%d:%02d", mins, secs)
    }

}
