import SwiftUI
import BitChordShared

/// A Spotify playlist or Liked Songs opened as a playable page.
///
/// The view only renders `SpotifyPlaybackSession` — all tracks, match states,
/// loading and playback logic live in the session, which outlives the page.
/// Closing the page does not stop the queue filling; starting another queue
/// does.
struct SpotifyPlaylistPageView: View {
    let playlistId: String
    let initialName: String
    let initialOwner: String?
    let initialImageUrl: String?

    @Environment(PlaybackController.self) private var controller
    @Environment(ToastCenter.self) private var toast
    @Environment(\.colorScheme) private var colorScheme
    #if os(iOS)
    @Environment(\.horizontalSizeClass) private var sizeClass
    #endif

    @State private var session: SpotifyPlaybackSession?
    @State private var headerArt: Data?
    @State private var showImport = false

    private var isWide: Bool {
        #if os(macOS)
        true
        #else
        sizeClass == .regular
        #endif
    }

    var body: some View {
        Group {
            if let session {
                content(session)
            } else {
                ProgressView()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .navigationTitle(initialName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            #if os(iOS)
            ToolbarItem(placement: .topBarTrailing) {
                importMenu
            }
            #else
            ToolbarItem(placement: .primaryAction) {
                importMenu
            }
            #endif
        }
        .sheet(isPresented: $showImport) {
            SpotifyImportSheet(initialPlaylistId: playlistId == "liked" ? nil : playlistId, initialName: initialName).toastHost()
        }
        .task {
            let s = SpotifyPlaybackStore.shared.session(
                playlistId: playlistId,
                title: initialName,
                owner: initialOwner,
                initialImageUrl: initialImageUrl,
                controller: controller,
                onError: { failure in
                    switch failure {
                    case .nothingFound:
                        toast.show(String(localized: "None of these songs are on YouTube Music."), kind: .failure)
                    case .unreachable:
                        toast.show(String(localized: "Couldn’t reach YouTube Music. Check your connection and try again."), kind: .failure)
                    }
                }
            )
            session = s
            s.pageDidOpen()
        }
        .onDisappear {
            session?.pageDidClose()
            SpotifyPlaybackStore.shared.dropIdleSessions(activeContextID: controller.playbackContextID)
        }
        #if os(macOS)
        .frame(minWidth: 480, minHeight: 400)
        #endif
    }

    private var importMenu: some View {
        Menu {
            Button(String(localized: "Import to YouTube Music"), systemImage: "square.and.arrow.down") {
                showImport = true
            }
        } label: {
            Image(systemName: "ellipsis")
                .font(.subheadline.weight(.semibold))
        }
    }

    @ViewBuilder
    private func content(_ session: SpotifyPlaybackSession) -> some View {
        if session.loading && session.tracks.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let error = session.error, session.tracks.isEmpty {
            EmptyStateView(
                icon: Image(.bchMusicNote),
                title: "Couldn't load",
                subtitle: error,
                buttonTitle: "Retry"
            ) {
                session.load()
            }
        } else {
            loadedPage(session)
        }
    }

    private func loadedPage(_ session: SpotifyPlaybackSession) -> some View {
        let tint = ArtworkPalette.pageTint(from: headerArt, seed: session.title.hashValue, dark: colorScheme == .dark)

        return GeometryReader { geo in
            let width = geo.size.width
            ScrollView {
                VStack(spacing: 0) {
                    header(session, tint: tint, width: width)

                    VStack(alignment: .leading, spacing: 0) {
                        if session.tracks.isEmpty && !session.loading {
                            EmptyStateView(
                                icon: Image(.bchMusicNote),
                                title: "No tracks",
                                subtitle: "This playlist is empty.",
                                buttonTitle: nil,
                                action: nil
                            )
                        } else {
                            trackList(session, width: width)
                                .padding(.horizontal, 16)

                            if !session.tracks.isEmpty {
                                Text(infoLine(session))
                                    .font(.footnote.weight(.medium))
                                    .foregroundStyle(.secondary)
                                    .frame(maxWidth: .infinity, alignment: .center)
                                    .padding(.top, 16)
                                    .padding(.bottom, 8)
                            }
                        }

                        if let error = session.error, !session.tracks.isEmpty {
                            HStack {
                                Text(error).foregroundStyle(.red)
                                Button(String(localized: "Retry")) { session.load() }
                            }
                            .padding(.horizontal, 24)
                            .padding(.top, 8)
                        }

                        if session.unmatchedCount > 0 {
                            Text("Not on YouTube Music: \(session.unmatchedCount)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 4)
                        }

                        if session.retryableCount > 0 {
                            Text("Couldn’t be checked: \(session.retryableCount)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 4)
                        }
                    }
                    .frame(maxWidth: 860)
                    .frame(maxWidth: .infinity)
                }
                .padding(.bottom, 36)
            }
            .background {
                ZStack(alignment: .top) {
                    Rectangle().fill(.background)
                    LinearGradient(
                        colors: [tint.wash, tint.wash.opacity(0.35), Color.clear],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                    .frame(height: 520)
                    .allowsHitTesting(false)
                }
                .ignoresSafeArea()
            }
        }
        .task(id: session.displayImageUrl) {
            headerArt = await loadHeaderArt(session.displayImageUrl)
        }
    }

    /// "48 songs · 2 hr, 51 min", as on every other playlist page.
    private func infoLine(_ session: SpotifyPlaybackSession) -> String {
        guard !session.tracks.isEmpty else { return "" }
        var pieces = [Counted.songs(session.tracks.count)]
        let seconds = session.totalDurationMs / 1000
        if seconds >= 60 {
            pieces.append(Duration.seconds(seconds).formatted(.units(allowed: [.hours, .minutes], width: .abbreviated)))
        }
        return pieces.joined(separator: " · ")
    }

    // MARK: - Header

    private func header(_ session: SpotifyPlaybackSession, tint: ArtworkPalette.PageTint, width: CGFloat) -> some View {
        let sleeve: CGFloat = isWide ? 240 : min(210, max(140, width * 0.5))

        return VStack(spacing: 14) {
            ArtworkView(url: session.displayImageUrl, data: headerArt, side: sleeve)
                .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.24), radius: 18, y: 9)

            VStack(spacing: 5) {
                Text(session.title)
                    .font(.largeTitle.bold())
                    .lineLimit(2)
                    .minimumScaleFactor(0.7)
                    .multilineTextAlignment(.center)

                if let owner = session.owner, !owner.isEmpty {
                    Text(owner)
                        .font(.title3)
                        .foregroundStyle(tint.accent)
                        .lineLimit(1)
                }

                if !infoLine(session).isEmpty {
                    Text(infoLine(session))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 8)

            if !session.tracks.isEmpty {
                actionRow(session, tint: tint)
                    .padding(.top, 6)
            }
        }
        .frame(maxWidth: 860)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, isWide ? 24 : 10)
        .padding(.bottom, 22)
    }

    private func actionRow(_ session: SpotifyPlaybackSession, tint: ArtworkPalette.PageTint) -> some View {
        HStack(spacing: 12) {
            if isWide {
                ShufflePill {
                    session.play(shuffled: true)
                }
                playButton(session, iconOnly: false)
            } else {
                CircleIconButton(icon: Image(.bchShuffle), label: String(localized: "Shuffle")) {
                    session.play(shuffled: true)
                }
                playButton(session, iconOnly: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .center)
    }

    /// The Play button: shows a progress spinner while the first match is
    /// still being searched, toggles play/pause when this context is active,
    /// and starts playback otherwise.
    @ViewBuilder
    private func playButton(_ session: SpotifyPlaybackSession, iconOnly: Bool) -> some View {
        if session.startingPlayback {
            ProgressView()
                .frame(width: 46, height: 46)
        } else {
            PlayPill(
                iconOnly: iconOnly,
                isPlaying: session.isPlayingContext
            ) {
                session.play(shuffled: false)
            }
        }
    }

    // MARK: - Track list

    private func trackList(_ session: SpotifyPlaybackSession, width: CGFloat) -> some View {
        LazyVStack(spacing: 0) {
            // Position-based ids: a playlist can list one track twice, and
            // ForEach(id: \.element.id) would then have duplicate ids.
            ForEach(Array(session.tracks.enumerated()), id: \.offset) { index, track in
                spotifyRow(session, track, index: index)
            }
        }
    }

    private func spotifyRow(_ session: SpotifyPlaybackSession, _ track: SpotifyPageTrack, index: Int) -> some View {
        let state = session.state(for: track.id)

        return Group {
            switch state {
            case .pending:
                unmatchedRow(session, track, index: index, note: nil)
            case .retryable:
                unmatchedRow(session, track, index: index, note: "Not checked")
            case .missing:
                unmatchedRow(session, track, index: index, note: "Not found")
                    .disabled(true)
            case .matched(let match):
                matchedRow(session, track, match: match, index: index)
            }
        }
    }

    /// A song not yet on YouTube Music's side: still being looked for, or not
    /// found. Tapping one that may still turn up starts the playlist there.
    private func unmatchedRow(
        _ session: SpotifyPlaybackSession, _ track: SpotifyPageTrack, index: Int, note: LocalizedStringKey?
    ) -> some View {
        Button { session.playFrom(index: index) } label: {
            HStack(spacing: 10) {
                ArtworkView(url: track.imageUrl, data: nil, side: 44)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                VStack(alignment: .leading, spacing: 2) {
                    Text(track.title).lineLimit(1)
                    Text(track.artist).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                Spacer(minLength: 8)
                if let note {
                    Text(note).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 4)
        .opacity(note == nil ? 1 : 0.5)
    }

    private func matchedRow(_ session: SpotifyPlaybackSession, _ track: SpotifyPageTrack, match: SpotifyPlaybackPolicy.MatchResult, index: Int) -> some View {
        let entry = QueueEntry.youtube(
            videoId: match.videoId,
            title: match.title,
            artist: match.artist,
            thumbnailUrl: match.thumbnailUrl ?? track.imageUrl,
            durationText: match.durationText ?? track.durationText,
            albumName: track.album
        )

        return SongRow(
            entry: entry,
            play: { session.playFrom(index: index) },
            playNext: {
                controller.playNext(entry)
                toast.queueNotice(String(localized: "Playing next: \(match.title)"))
            },
            addToQueue: {
                controller.addToQueue(entry)
                toast.queueNotice(String(localized: "Added to queue: \(match.title)"))
            }
        )
    }

    // MARK: - Helpers

    private func loadHeaderArt(_ url: String?) async -> Data? {
        guard let url else { return nil }
        let sized = SharedArtwork.sized(url, 720) ?? url
        let headers = WebDavBridge.shared.playbackHeaders(fileUrl: sized)
        return await ArtworkRequests.shared.data(url: sized, headers: headers)
    }
}

// MARK: - Reused from DetailView (private there, so re-declared here)

private struct CircleIconButton: View {
    let icon: Image
    let label: String
    var size: CGFloat = 46
    var active: Bool = false
    var activeColor: Color? = nil
    var disabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Circle()
                .fill(active ? (activeColor ?? .accentColor) : Color.primary.opacity(0.12))
                .overlay {
                    icon
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .frame(width: size * 0.44, height: size * 0.44)
                        .foregroundStyle(active ? Color.white : Color.primary)
                }
                .frame(width: size, height: size)
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .opacity(disabled ? 0.45 : 1)
        .accessibilityLabel(label)
        .help(label)
    }
}

private struct PlayPill: View {
    var iconOnly: Bool = true
    var size: CGFloat = 46
    var isPlaying: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Group {
                if iconOnly {
                    Circle()
                        .fill(Color.white)
                        .overlay {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .resizable()
                                .scaledToFit()
                                .frame(width: size * 0.40, height: size * 0.40)
                                .offset(x: isPlaying ? 0 : 1.5)
                                .foregroundStyle(Color.black)
                        }
                        .frame(width: size, height: size)
                } else {
                    HStack(spacing: 8) {
                        Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                            .font(.body.weight(.bold))
                            .foregroundStyle(Color.black)
                        Text(isPlaying
                            ? String(localized: "Pause")
                            : String(localized: "Play"))
                            .font(.body.weight(.semibold))
                            .foregroundStyle(Color.black)
                    }
                    .padding(.horizontal, 24)
                    .frame(height: size)
                    .background(Color.white, in: Capsule())
                }
            }
            .shadow(color: .black.opacity(0.20), radius: 6, y: 3)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(isPlaying ? String(localized: "Pause") : String(localized: "Play"))
        .help(isPlaying ? String(localized: "Pause") : String(localized: "Play"))
    }
}

private struct ShufflePill: View {
    var size: CGFloat = 46
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(.bchShuffle)
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: size * 0.38, height: size * 0.38)
                Text(String(localized: "Shuffle"))
                    .font(.body.weight(.semibold))
            }
            .padding(.horizontal, 20)
            .frame(height: size)
            .background(.thinMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.primary.opacity(0.12), lineWidth: 0.5))
        }
        .buttonStyle(.plain)
        .accessibilityLabel(String(localized: "Shuffle"))
        .help(String(localized: "Shuffle"))
    }
}
