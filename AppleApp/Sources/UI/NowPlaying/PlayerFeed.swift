import SwiftUI
import BitChordShared

/// The cards under the player: the artist, who made the song, what plays next,
/// the artist's videos and places to go from here.
struct PlayerFeed: View {
    let entry: QueueEntry
    let model: PlayerFeedModel
    /// Two columns, with the videos across the top.
    let wide: Bool
    /// The card that has come up in the player, which comes first here.
    let lead: PlayerCard?
    let openQueue: () -> Void
    @Environment(PlaybackController.self) private var controller
    @Environment(\.accessibilityReduceMotion) private var still

    /// Loaded, or loading, for this song and not the one before it.
    private var fresh: Bool { model.songId == entry.id }
    private var known: Bool { SongInfoLoader.supports(entry) }
    private var artist: DetailPageModel? { fresh ? model.artist : nil }
    private var awaitsArtist: Bool { known && (!fresh || model.loadingArtist) }
    private var showsMakers: Bool { known && (!fresh || model.hasMakers) }

    var body: some View {
        Group {
            if wide { columns } else { stack }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .animation(still ? .easeInOut(duration: 0.2) : .smooth(duration: 0.55), value: lead)
        .animation(.easeInOut(duration: 0.25), value: Arrival(
            artist: artist?.browseId, makers: fresh ? model.makers.count : 0, waiting: awaitsArtist,
            extras: fresh ? model.samples.count + model.episodes.count + (model.hands?.songs.count ?? 0) : 0
        ))
    }

    private struct Arrival: Equatable {
        let artist: String?
        let makers: Int
        let waiting: Bool
        let extras: Int
    }

    private static let order: [PlayerCard] = [
        .artist, .makers, .together, .next, .videos, .samples, .hands, .podcasts, .explore,
    ]

    private var stack: some View {
        VStack(alignment: .leading, spacing: 16) {
            ForEach(lead.map { lead in [lead] + Self.order.filter { $0 != lead } } ?? Self.order, id: \.self) { card in
                switch card {
                // Without a pane of their own, these need a little more air.
                case .videos, .explore: self.card(card).padding(.vertical, 8)
                default: self.card(card)
                }
            }
        }
        .padding(.horizontal, 16)
    }

    private var columns: some View {
        // What does not belong to a column leads across both.
        let across = lead == .next || lead == .explore ? lead : nil
        return VStack(alignment: .leading, spacing: 28) {
            if let across { card(across).transition(.opacity.combined(with: .offset(y: -24))) }
            videos(card: 252)
            HStack(alignment: .top, spacing: 18) {
                if artist != nil || awaitsArtist {
                    column([.artist, .together, .podcasts])
                }
                column([.makers, .next, .samples, .hands].filter { $0 != across })
            }
            if across != .explore { explore }
        }
        .frame(maxWidth: 1000)
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity)
    }

    private func column(_ cards: [PlayerCard]) -> some View {
        let first = lead.map { cards.contains($0) } ?? false
        return VStack(spacing: 18) {
            if first, let lead { card(lead) }
            ForEach(cards.filter { !first || $0 != lead }, id: \.self) { card($0) }
        }
        .frame(maxWidth: .infinity)
    }

    @ViewBuilder
    private func card(_ card: PlayerCard) -> some View {
        switch card {
        case .artist: about
        case .together: if fresh, let artist, let together = model.together { TogetherCard(page: artist, together: together) }
        case .makers: makers
        case .samples: if fresh, !model.samples.isEmpty { SampleCard(samples: model.samples) }
        case .hands: if fresh, let hands = model.hands { HandsCard(hands: hands) }
        case .next: upNext
        case .videos: videos(card: 214)
        case .podcasts: podcasts
        case .explore: explore
        }
    }

    // MARK: The cards

    @ViewBuilder
    private var about: some View {
        if let artist {
            ArtistCard(page: artist, model: model, photoHeight: wide ? 320 : 250)
        } else if awaitsArtist {
            VStack(alignment: .leading, spacing: 14) {
                CardTitle(text: String(localized: "About the artist"))
                SkeletonBlock(height: wide ? 240 : 170).clipShape(.rect(cornerRadius: 14, style: .continuous))
                SkeletonBlock(height: 18).frame(width: 170)
                SkeletonBlock(height: 12)
                SkeletonBlock(height: 12).frame(width: 220)
            }
            .playerCard()
        }
    }

    @ViewBuilder
    private var makers: some View {
        if showsMakers {
            VStack(alignment: .leading, spacing: 6) {
                CardTitle(
                    text: String(localized: "Behind the song"),
                    link: String(localized: "All credits"),
                    action: { SongInfoPresenter.shared.show(entry, creditsFirst: true) }
                )
                if fresh, !model.loadingMakers {
                    ForEach(model.leadMakers) { MakerRow(maker: $0, model: model) }
                    let note = [model.source, model.year].compactMap(\.self).joined(separator: " · ")
                    if !note.isEmpty {
                        Divider().overlay(.white.opacity(0.12)).padding(.top, 4)
                        Text(note)
                            .scaledFont(size: 12.5)
                            .foregroundStyle(.white.opacity(0.56))
                            .padding(.top, 4)
                    }
                } else {
                    ForEach(0..<3, id: \.self) { _ in
                        HStack(spacing: 12) {
                            SkeletonBlock(height: 44).frame(width: 44).clipShape(Circle())
                            VStack(alignment: .leading, spacing: 6) {
                                SkeletonBlock(height: 13).frame(width: 130)
                                SkeletonBlock(height: 11).frame(width: 80)
                            }
                        }
                        .padding(.vertical, 6)
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .playerCard()
        }
    }

    @ViewBuilder
    private var upNext: some View {
        if let next = controller.upNextEntry {
            VStack(alignment: .leading, spacing: 8) {
                CardTitle(text: String(localized: "Up Next"), link: String(localized: "Open queue"), action: openQueue)
                HStack(spacing: 12) {
                    Button(action: openQueue) {
                        HStack(spacing: 12) {
                            ArtworkView(entry: next, side: 50)
                                .clipShape(.rect(cornerRadius: 8, style: .continuous))
                            VStack(alignment: .leading, spacing: 2) {
                                Text(next.title).scaledFont(size: 16, weight: .semibold)
                                Text(next.artist)
                                    .scaledFont(size: 13)
                                    .foregroundStyle(.white.opacity(0.62))
                            }
                            .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Button {
                        Haptics.play(.skipNext)
                        controller.next()
                    } label: {
                        Image(.bchNext)
                            .resizable()
                            .scaledToFit()
                            .frame(width: 30, height: 30)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(!controller.canPlayNext)
                    .accessibilityLabel("Next track")
                    .help("Next")
                }
            }
            .playerCard()
            .songContextMenu(next)
        }
    }

    @ViewBuilder
    private func videos(card width: CGFloat) -> some View {
        let shelf = fresh ? model.videos : nil
        if shelf != nil || (wide && awaitsArtist) {
            VStack(alignment: .leading, spacing: 12) {
                CardTitle(
                    text: String(localized: "Music Videos"),
                    link: shelf?.offersShowAll == true ? String(localized: "Show all") : nil,
                    action: { [appModel] in
                        if let shelf { appModel.openShelf(shelf, title: String(localized: "Music Videos")) }
                    }
                )
                if let shelf {
                    ShelfScroller(inset: wide ? 32 : 16) {
                        LazyHStack(alignment: .top, spacing: 14) {
                            ForEach(shelf.items) { item in
                                ShelfVideoCard(card: item, preferTrack: true, width: width, videoShelf: shelf.title)
                            }
                        }
                    }
                    // On a phone the row runs to the screen's edge. In columns
                    // it stops short of it, and fades rather than being cut.
                    .mask {
                        HStack(spacing: 0) {
                            LinearGradient(colors: [wide ? .clear : .black, .black], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 32)
                            Color.black
                            LinearGradient(colors: [.black, wide ? .clear : .black], startPoint: .leading, endPoint: .trailing)
                                .frame(width: 32)
                        }
                        .padding(.horizontal, wide ? -32 : -16)
                        .padding(.vertical, -12)
                    }
                } else {
                    HStack(spacing: 14) {
                        ForEach(0..<5, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 8) {
                                SkeletonBlock(height: width * 9 / 16).frame(width: width)
                                    .clipShape(.rect(cornerRadius: 10, style: .continuous))
                                SkeletonBlock(height: 12).frame(width: width * 0.6)
                            }
                        }
                    }
                    .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    .clipped()
                }
            }
        }
    }

    @ViewBuilder
    private var podcasts: some View {
        if fresh, !model.episodes.isEmpty { PodcastCard(episodes: model.episodes).id(entry.id) }
    }

    @ViewBuilder
    private var explore: some View {
        if let artist {
            VStack(alignment: .leading, spacing: 12) {
                CardTitle(text: String(localized: "Explore more"))
                if wide {
                    tiles(artist)
                } else {
                    ViewThatFits(in: .horizontal) {
                        tiles(artist)
                        ShelfScroller(inset: 16) { tiles(artist) }
                    }
                }
            }
        }
    }

    private func tiles(_ artist: DetailPageModel) -> some View {
        HStack(spacing: 12) {
            tile(
                String(localized: "Songs by \(artist.title)"),
                picture: artist.songs.compactMap(\.thumbnailUrl).first ?? artist.thumbnailUrl
            ) {
                appModel.openPage(browseId: artist.browseId, title: artist.title)
            }
            if let shelf = model.similarArtists {
                let title = String(localized: "Artists like \(artist.title)")
                tile(title, picture: shelf.items.first?.thumbnailUrl) { appModel.openShelf(shelf, title: title) }
            }
            if let shelf = model.playlists {
                let title = String(localized: "Playlists with \(artist.title)")
                tile(title, picture: shelf.items.first?.thumbnailUrl) { appModel.openShelf(shelf, title: title) }
            }
        }
    }

    @Environment(AppModel.self) private var appModel

    private func tile(_ title: String, picture: String?, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            // Laid over a clear box, so a picture's own size never sets the tile's.
            Color.clear
                .frame(width: wide ? nil : 138, height: 176)
                .frame(maxWidth: wide ? 340 : nil)
                .overlay {
                    ArtworkView(url: picture, data: nil, side: wide ? 340 : 176, fill: true)
                        .aspectRatio(1, contentMode: .fill)
                }
                .overlay {
                    LinearGradient(colors: [.clear, .black.opacity(0.78)], startPoint: .center, endPoint: .bottom)
                }
                .overlay(alignment: .bottomLeading) {
                    Text(title)
                        .scaledFont(size: 15, weight: .semibold)
                        .lineLimit(3)
                        .multilineTextAlignment(.leading)
                        .padding(12)
                }
                .clipShape(.rect(cornerRadius: 16, style: .continuous))
                .contentShape(.rect(cornerRadius: 16, style: .continuous))
        }
        .buttonStyle(.plain)
        .modifier(MacCardHoverLift())
        .accessibilityLabel(title)
    }
}

// MARK: - The artist

private struct ArtistCard: View {
    let page: DetailPageModel
    let model: PlayerFeedModel
    let photoHeight: CGFloat
    @Environment(AppModel.self) private var appModel
    @State private var expanded = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button(action: open) {
                Color.clear
                    .frame(height: photoHeight)
                    .frame(maxWidth: .infinity)
                    .overlay(alignment: .top) {
                        ArtworkView(url: model.portrait ?? page.thumbnailUrl, data: nil, side: 460, fill: true)
                            .aspectRatio(1, contentMode: .fill)
                    }
                    .clipped()
                    // Into the card itself, so there is no edge between them.
                    .mask {
                        LinearGradient(stops: [
                            .init(color: .white, location: 0),
                            .init(color: .white, location: 0.5),
                            .init(color: .clear, location: 1),
                        ], startPoint: .top, endPoint: .bottom)
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(page.title)
            .overlay(alignment: .topLeading) {
                Text("About the artist")
                    .scaledFont(size: 16, weight: .bold)
                    .shadow(color: .black.opacity(0.6), radius: 5, y: 1)
                    .padding(16)
                    .accessibilityAddTraits(.isHeader)
                    .allowsHitTesting(false)
            }
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .center, spacing: 12) {
                    Button(action: open) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(page.title).scaledFont(size: 22, weight: .bold).lineLimit(2)
                            if let count = page.subscriberLine {
                                Text(count).scaledFont(size: 13).foregroundStyle(.white.opacity(0.62))
                            }
                        }
                        .multilineTextAlignment(.leading)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    Spacer(minLength: 0)
                    if let subscription = page.subscription {
                        SubscribeButton(
                            channelId: subscription.channelId, name: page.title,
                            asLoaded: subscription.subscribed, model: model
                        )
                    }
                }
                if let text = page.description, !text.isEmpty {
                    Text(text)
                        .scaledFont(size: 14)
                        .lineSpacing(2)
                        .foregroundStyle(.white.opacity(0.74))
                        .lineLimit(expanded ? nil : 3)
                    if text.count > 140 {
                        Button(expanded ? "Less" : "More") {
                            withAnimation(.easeInOut(duration: 0.2)) { expanded.toggle() }
                        }
                        .buttonStyle(.plain)
                        .scaledFont(size: 14, weight: .semibold)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.bottom, 16)
            .padding(.top, -18)
        }
        .playerCard(inset: 0)
        .onChange(of: page.browseId) { expanded = false }
    }

    private func open() {
        Haptics.play(.tap)
        appModel.openPage(browseId: page.browseId, title: page.title)
    }
}

// MARK: - The people behind it

private struct MakerRow: View {
    let maker: SongMaker
    let model: PlayerFeedModel
    @Environment(AppModel.self) private var appModel

    var body: some View {
        HStack(spacing: 12) {
            // Only performers have pages worth opening by name.
            if maker.browseId != nil {
                Button {
                    Haptics.play(.tap)
                    appModel.openArtist(named: maker.name, knownId: maker.browseId)
                } label: { person }
                .buttonStyle(.plain)
            } else {
                person
            }
            if let channelId = maker.channelId {
                SubscribeButton(channelId: channelId, name: maker.name, asLoaded: maker.subscribed, model: model)
            }
        }
        .padding(.vertical, 6)
    }

    private var person: some View {
        HStack(spacing: 12) {
            MakerPhoto(maker: maker)
            VStack(alignment: .leading, spacing: 2) {
                Text(maker.name).scaledFont(size: 16, weight: .semibold)
                Text(maker.roleText).scaledFont(size: 13).foregroundStyle(.white.opacity(0.62))
            }
            .lineLimit(1)
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// Somebody's picture, or their initials as Contacts draws them.
struct MakerPhoto: View {
    let maker: SongMaker
    var side: CGFloat = 44

    var body: some View {
        ZStack {
            Text(maker.initials)
                .font(.system(size: side * 0.36, weight: .semibold, design: .rounded))
                .foregroundStyle(.white)
                .frame(width: side, height: side)
                .background(LinearGradient(
                    colors: [Color(white: 0.62), Color(white: 0.42)], startPoint: .top, endPoint: .bottom
                ))
            if let photo = maker.photo {
                ArtworkView(url: photo, data: nil, side: side, fill: true)
                    .frame(width: side, height: side)
            }
        }
        .clipShape(Circle())
        .accessibilityHidden(true)
    }
}

// MARK: - Our own

extension ListeningStore.Together {
    var length: String {
        let units: Set<Duration.UnitsFormatStyle.Unit> = seconds < 3600 ? [.minutes] : [.hours, .minutes]
        return Duration.seconds(seconds).formatted(.units(allowed: units, width: .abbreviated))
    }
}

/// The listener's own history with an artist: a few numbers over their picture.
private struct TogetherCard: View {
    let page: DetailPageModel
    let together: ListeningStore.Together

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("You and \(page.title)")
                .scaledFont(size: 20, weight: .bold)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 26)
            Text(together.length)
                .font(.system(size: 40, weight: .bold, design: .rounded))
                .minimumScaleFactor(0.6)
            Text("Listening time")
                .scaledFont(size: 13)
                .foregroundStyle(.white.opacity(0.7))
            HStack(spacing: 20) {
                fact(together.plays.formatted(), "Plays")
                if together.songPlays > 1 { fact(together.songPlays.formatted(), "This song") }
                if let since = together.since {
                    fact(since.formatted(.dateTime.month(.abbreviated).year()), "First played")
                }
            }
            .padding(.top, 16)
        }
        .lineLimit(1)
        .frame(maxWidth: .infinity, minHeight: 176, alignment: .leading)
        .shadow(color: .black.opacity(0.35), radius: 8)
        .overlay(alignment: .topTrailing) { fan }
        .background {
            // The room those covers would light.
            Color.clear
                .overlay {
                    ArtworkView(url: covers.first, data: nil, side: 120, fill: true)
                        .aspectRatio(1, contentMode: .fill)
                        .blur(radius: 44, opaque: true)
                        .opacity(0.55)
                }
                .clipped()
                .padding(-16)
        }
        .playerCard()
        .accessibilityElement(children: .combine)
    }

    private var covers: [String] {
        together.covers.isEmpty ? [page.thumbnailUrl].compactMap(\.self) : together.covers
    }

    /// Their songs most played here, held like a hand of cards.
    private var fan: some View {
        ZStack {
            ForEach(Array(covers.enumerated().reversed()), id: \.offset) { place, cover in
                ArtworkView(url: cover, data: nil, side: 100)
                    .clipShape(.rect(cornerRadius: 12, style: .continuous))
                    .shadow(color: .black.opacity(0.35), radius: 8, y: 4)
                    .rotationEffect(.degrees(6 - Double(place) * 11), anchor: .bottom)
                    .offset(x: CGFloat(place) * -26)
            }
        }
        .padding(.trailing, 8)
        .padding(.top, 2)
        .accessibilityHidden(true)
    }

    private func fact(_ value: String, _ name: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(value).scaledFont(size: 17, weight: .semibold).monospacedDigit()
            Text(name).scaledFont(size: 12).foregroundStyle(.white.opacity(0.7))
        }
    }
}

/// The songs this one is built on, the first on its own cover.
private struct SampleCard: View {
    let samples: [PlayerFeedModel.Sample]
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            CardTitle(text: String(localized: "Where it comes from"))
            ForEach(Array(samples.enumerated()), id: \.element.id) { place, sample in
                if let entry = sample.entry {
                    Button {
                        Haptics.play(.tap)
                        controller.playNow(entry)
                    } label: { row(sample, side: place == 0 ? 96 : 50) }
                    .buttonStyle(.plain)
                    .songContextMenu(entry)
                } else {
                    row(sample, side: 50)
                }
            }
        }
        .playerCard()
    }

    private func row(_ sample: PlayerFeedModel.Sample, side: CGFloat) -> some View {
        HStack(spacing: 14) {
            Group {
                if let entry = sample.entry {
                    ArtworkView(entry: entry, side: side)
                } else {
                    Image(systemName: "waveform")
                        .scaledFont(size: 17, weight: .medium)
                        .foregroundStyle(.white.opacity(0.8))
                        .frame(width: side, height: side)
                        .background(.white.opacity(0.14))
                }
            }
            .clipShape(.rect(cornerRadius: side > 60 ? 12 : 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text("Samples “\(sample.song.title)”")
                    .scaledFont(size: side > 60 ? 17 : 15, weight: .semibold)
                    .lineLimit(2)
                Text(sample.song.artist)
                    .scaledFont(size: 13)
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            if sample.entry != nil { PlayDisc() }
        }
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }
}

/// One of the people behind the song, by the other songs they made.
private struct HandsCard: View {
    let hands: PlayerFeedModel.Hands
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 14) {
                ArtworkView(url: hands.person.photo, data: nil, side: 64, fill: true)
                    .frame(width: 64, height: 64)
                    .clipShape(Circle())
                Text("More from \(hands.person.name)")
                    .scaledFont(size: 20, weight: .bold)
                    .lineLimit(2)
                    .accessibilityAddTraits(.isHeader)
                Spacer(minLength: 0)
            }
            .padding(.bottom, 4)
            ForEach(hands.songs) { song in
                Button {
                    Haptics.play(.tap)
                    controller.playNow(song)
                } label: {
                    HStack(spacing: 12) {
                        ArtworkView(entry: song, side: 46)
                            .clipShape(.rect(cornerRadius: 8, style: .continuous))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(song.title).scaledFont(size: 15, weight: .semibold)
                            Text(song.artist).scaledFont(size: 13).foregroundStyle(.white.opacity(0.62))
                        }
                        .lineLimit(1)
                        Spacer(minLength: 0)
                        PlayDisc()
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .accessibilityElement(children: .combine)
                }
                .buttonStyle(.plain)
                .songContextMenu(song)
            }
        }
        .playerCard()
    }
}

private struct PlayDisc: View {
    var body: some View {
        Image(systemName: "play.fill")
            .scaledFont(size: 13, weight: .semibold)
            .frame(width: 34, height: 34)
            .background(.white.opacity(0.15), in: Circle())
            .accessibilityHidden(true)
    }
}

/// Episodes the artist is on, three until asked for the rest.
private struct PodcastCard: View {
    let episodes: [PodcastEpisode]
    @State private var all = false
    @Environment(PlaybackController.self) private var controller

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            CardTitle(
                text: String(localized: "Podcast episodes"),
                link: episodes.count > 3 && !all ? String(localized: "Show all") : nil,
                action: { withAnimation(.easeInOut(duration: 0.25)) { all = true } }
            )
            ForEach(all ? episodes : Array(episodes.prefix(3))) { episode in
                Button {
                    Haptics.play(.tap)
                    controller.playNow(episode.entry)
                } label: { row(episode) }
                .buttonStyle(.plain)
            }
        }
        .playerCard()
    }

    private func row(_ episode: PodcastEpisode) -> some View {
        HStack(spacing: 12) {
            ArtworkView(url: episode.artwork, data: nil, side: 56)
                .clipShape(.rect(cornerRadius: 9, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(episode.title)
                    .scaledFont(size: 15, weight: .semibold)
                    .lineLimit(2)
                Text(episode.show)
                    .scaledFont(size: 13)
                    .foregroundStyle(.white.opacity(0.62))
                    .lineLimit(1)
                Text(facts(episode))
                    .scaledFont(size: 12)
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
            }
            .multilineTextAlignment(.leading)
            Spacer(minLength: 0)
            PlayDisc()
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
    }

    private func facts(_ episode: PodcastEpisode) -> String {
        let length = Duration.seconds(episode.seconds)
            .formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
        return [episode.released?.formatted(.dateTime.month(.abbreviated).year()), length]
            .compactMap(\.self).joined(separator: " · ")
    }
}

private struct SubscribeButton: View {
    let channelId: String
    let name: String
    let asLoaded: Bool
    let model: PlayerFeedModel
    @Environment(AuthController.self) private var auth
    @Environment(ToastCenter.self) private var toast

    var body: some View {
        if auth.signedIn {
            let on = model.subscribed(channelId, asLoaded)
            Button {
                Haptics.play(.tap)
                Task { await model.toggle(channelId, name: name, asLoaded: asLoaded, toast: toast) }
            } label: {
                Text(on ? "Subscribed" : "Subscribe")
                    .scaledFont(size: 13, weight: .semibold)
                    .foregroundStyle(on ? .white : .black)
                    .padding(.horizontal, 13)
                    .frame(height: 32)
                    .background(on ? .white.opacity(0.15) : .white.opacity(0.92), in: Capsule())
                    .contentShape(Capsule())
            }
            .buttonStyle(.plain)
            .fixedSize()
            .disabled(model.isBusy(channelId))
            .accessibilityLabel(on ? "Unsubscribe" : "Subscribe")
            .accessibilityValue(name)
        }
    }
}

// MARK: - Shared pieces

private struct CardTitle: View {
    let text: String
    var link: String? = nil
    var action: () -> Void = {}

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(text)
                .scaledFont(size: 20, weight: .bold)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            if let link {
                Button {
                    Haptics.play(.tap)
                    action()
                } label: {
                    HStack(spacing: 3) {
                        Text(link)
                        Image(systemName: "chevron.forward").scaledFont(size: 11, weight: .bold)
                    }
                    .scaledFont(size: 14, weight: .semibold)
                    .foregroundStyle(Theme.accent)
                    .padding(.vertical, 12)
                    .padding(.leading, 12)
                    .contentShape(Rectangle())
                    .padding(.vertical, -12)
                }
                .buttonStyle(.plain)
            }
        }
    }
}

private extension View {
    /// A pane of the artwork's own colours. The backdrop is blurred already, so
    /// a light fill reads as glass without blurring it again for every card.
    func playerCard(inset: CGFloat = 16) -> some View {
        let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
        return padding(inset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.white.opacity(0.09), in: shape)
            .clipShape(shape)
            .overlay { shape.strokeBorder(.white.opacity(0.14), lineWidth: 0.7) }
    }
}

extension DetailPageModel {
    /// YouTube sends the bare count or the count with its label.
    var subscriberLine: String? {
        guard let text = subscriberCountText, !text.isEmpty else { return nil }
        return text.filter(\.isLetter).count <= 5 ? String(localized: "\(text) subscribers") : text
    }
}
