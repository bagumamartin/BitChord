import Foundation

/// The gating state for O9's picture, kept pure so its two easy-to-get-wrong
/// rules have a check: a surface leaving must not change the scene's active
/// state, and a surface appearing on a track without a video must clear the
/// previous track's id rather than keep playing it over the new song.
struct VideoSurfaceState: Equatable {
    private(set) var enabled = false
    private(set) var surfaces = 0
    /// Players open in full: the only place the Video button is, so the only
    /// time a picture is worth getting ready ahead of a tap.
    private(set) var players = 0
    private(set) var active = true
    private(set) var pictureInPictureActive = false
    private(set) var trackId: String?
    /// A one-shot video request from a dedicated VIDEO shelf card tap. Lets
    /// the picture play for this one track even when the global switch is
    /// off, without writing that preference. Cleared when a different track
    /// arrives or the switch is turned off.
    private(set) var autoVideoId: String?

    // A broadcast supplies its own picture. Wait for the audio resolver
    // before starting a separate, seekable video request.
    var resolvingId: String?
    var awaitingSource: Bool { resolvingId != nil && resolvingId == trackId }

    /// Whether a video-side request is allowed at all.
    var canRequest: Bool {
        (enabled || autoVideoId == trackId || pictureInPictureActive) && (surfaces > 0 || pictureInPictureActive) &&
            (active || pictureInPictureActive) && !(trackId ?? "").isEmpty
    }

    /// Whether the picture may be warmed ahead of playback. Strictly requires
    /// video intent (`enabled` or one-shot `autoVideoId`): when "Show Music
    /// Videos" is off, zero video lookups, thumbnails, segment indices, or
    /// alignments are performed unless the user explicitly enables preloading.
    var canWarm: Bool {
        (enabled || autoVideoId == trackId) && players > 0 && surfaces > 0 && active && !(trackId ?? "").isEmpty
    }

    /// Surface/scene prerequisite when the user explicitly opts into
    /// "Preload Videos for Instant Toggle" while the video switch is off.
    var canWarmWhenPreloading: Bool {
        players > 0 && surfaces > 0 && active && !(trackId ?? "").isEmpty
    }

    mutating func setEnabled(_ on: Bool) {
        enabled = on
        // The listener explicitly turned the picture off: a one-shot request
        // from a shelf tap does not override that.
        if !on { autoVideoId = nil }
    }

    /// Scene phase only; no surface may write this.
    mutating func setActive(_ on: Bool) {
        active = on
    }

    mutating func setPictureInPictureActive(_ active: Bool) {
        pictureInPictureActive = active
    }

    /// A one-shot video request for a dedicated VIDEO shelf tap. Pass the
    /// tapped entry's videoId; nil clears any pending request.
    mutating func requestAutoVideo(_ id: String?) {
        autoVideoId = id
    }

    mutating func setTrack(_ id: String?) {
        // A pending request survives mounting before the track loads.
        // Once playing, even a transition to a local file ends it.
        if id != autoVideoId, id != nil || trackId == autoVideoId { autoVideoId = nil }
        trackId = id
    }

    mutating func surfaceAppeared(videoId: String?) {
        surfaces += 1
        // Only the first surface on screen adopts the track. A second surface
        // joining mid-track — or mid-transition, passing nil — must not
        // clobber the id and make the gate stop or re-resolve; track changes
        // reach every mounted surface through setTrack instead.
        guard surfaces == 1 else { return }
        if let videoId, videoId != autoVideoId { autoVideoId = nil }
        // Always assign: a local file or an addon track has no videoId, and
        // keeping the previous one would draw its video over this song.
        trackId = videoId
    }

    mutating func playerOpened() { players += 1 }
    mutating func playerClosed() { players = max(0, players - 1) }

    mutating func surfaceDisappeared() {
        surfaces = max(0, surfaces - 1)
        // `active` belongs to the scene phase, not to whichever surface left:
        // closing Now Playing while the pill still shows must not stop it.
    }
}

/// The remembered "no music video for this song" answers, so a track whose
/// search completed empty is not searched again on every reconcile. Only a
/// completed search is remembered — a failed request is not a verdict and is
/// never stored here. Kept pure so the gating check pins the expiry and the
/// bound.
struct VideoNegativeCache {
    private var answers: [String: Date] = [:]
    /// Bounded: the oldest entries evict first.
    private static let capacity = 32

    mutating func remember(_ trackId: String, at now: Date) {
        answers = answers.filter { now.timeIntervalSince($0.value) < Self.lifetime }
        if answers.count >= Self.capacity,
           let oldest = answers.min(by: { $0.value < $1.value })?.key {
            answers[oldest] = nil
        }
        answers[trackId] = now
    }

    /// Whether this track's completed empty search is still fresh.
    func contains(_ trackId: String, at now: Date) -> Bool {
        guard let saved = answers[trackId] else { return false }
        return now.timeIntervalSince(saved) < Self.lifetime
    }

    static let lifetime: TimeInterval = 20 * 60
}
