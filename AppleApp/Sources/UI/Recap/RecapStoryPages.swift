import SwiftUI

// MARK: - Shared pieces

/// The story's light: the page's artwork as a slow field of colour with a
/// sunburst turning behind it, both drawn here, none of it YouTube's. The burst
/// is drawn once and turned; nothing is redrawn as it moves.
struct RecapStoryBackdrop: View {
    let url: String?
    /// Colours already known, for a renderer that draws once.
    var preset: [Color] = []
    @State private var loaded: [Color] = []
    @State private var turning = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var colors: [Color] { loaded.isEmpty ? preset : loaded }

    var body: some View {
        GeometryReader { geo in
            let reach = hypot(geo.size.width, geo.size.height)
            ZStack {
                MeshGradient(
                    width: 3, height: 3,
                    points: [
                        .init(0, 0), .init(0.5, 0), .init(1, 0),
                        .init(0, 0.5), .init(0.6, 0.45), .init(1, 0.5),
                        .init(0, 1), .init(0.5, 1), .init(1, 1),
                    ],
                    colors: (0..<9).map { colors.isEmpty ? .black : colors[[0, 1, 2, 3, 1, 4, 2, 0, 3][$0] % colors.count] },
                    background: colors.first ?? .black
                )
                RecapSunburst()
                    .fill(RadialGradient(colors: [.white.opacity(0.20), .white.opacity(0)],
                                         center: .center, startRadius: 0, endRadius: reach / 2))
                    .frame(width: reach, height: reach)
                    .rotationEffect(.degrees(turning ? 360 : 0))
                    .animation(turning ? .linear(duration: 140).repeatForever(autoreverses: false) : nil, value: turning)
                    .blendMode(.plusLighter)
                // White type stays readable over the brightest cover.
                LinearGradient(colors: [.black.opacity(0.30), .black.opacity(0.18), .black.opacity(0.42)],
                               startPoint: .top, endPoint: .bottom)
            }
            .frame(width: geo.size.width, height: geo.size.height)
            .clipped()
        }
        .onAppear { if !reduceMotion { turning = true } }
        .task(id: url) {
            guard let url, let mesh = await ArtworkPalette.mesh(data: nil, url: url, seed: 0), !Task.isCancelled else { return }
            withAnimation(loaded.isEmpty ? .easeIn(duration: 0.3) : .smooth(duration: 1.1)) { loaded = [mesh.base] + mesh.blobs }
        }
        .accessibilityHidden(true)
    }
}

private struct RecapSunburst: Shape {
    func path(in rect: CGRect) -> Path {
        var path = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY), radius = rect.width / 2, rays = 18
        for ray in 0..<rays {
            let start = Double(ray) / Double(rays) * 2 * .pi
            path.move(to: center)
            path.addArc(center: center, radius: radius, startAngle: .radians(start),
                        endAngle: .radians(start + .pi / Double(rays)), clockwise: false)
            path.closeSubpath()
        }
        return path
    }
}

/// A page's two halves: the picture over the words upright, beside them wide.
private struct RecapSplit<Hero: View, Detail: View>: View {
    @Environment(\.recapWide) private var wide
    @ViewBuilder var hero: Hero
    @ViewBuilder var detail: Detail

    var body: some View {
        let layout = wide ? AnyLayout(HStackLayout(spacing: 36)) : AnyLayout(VStackLayout(spacing: 26))
        layout {
            hero.frame(maxWidth: wide ? .infinity : nil)
            detail.frame(maxWidth: .infinity)
        }
        .padding(.horizontal, wide ? 44 : 26)
        .padding(.bottom, wide ? 24 : 30)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Things come in one after another, each on a spring of its own.
private struct RecapArrival: ViewModifier {
    let order: Double
    let from: CGSize
    let scale: CGFloat
    let turn: Double
    @State private var here = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        let there = here || reduceMotion
        content
            .rotation3DEffect(.degrees(there ? 0 : turn), axis: (x: 0.2, y: 1, z: 0), perspective: 0.5)
            .scaleEffect(there ? 1 : scale)
            .offset(there ? .zero : from)
            .opacity(there ? 1 : 0)
            .onAppear {
                withAnimation(.spring(response: 0.62, dampingFraction: 0.74).delay(0.15 + order * 0.11)) { here = true }
            }
    }
}

private extension View {
    func arrives(_ order: Double, from: CGSize = CGSize(width: 0, height: 34), scale: CGFloat = 0.94, turn: Double = 0) -> some View {
        modifier(RecapArrival(order: order, from: from, scale: scale, turn: turn))
    }

    func recapCard(_ radius: CGFloat = 18) -> some View {
        background(.white.opacity(0.13), in: .rect(cornerRadius: radius, style: .continuous))
            .overlay { RoundedRectangle(cornerRadius: radius, style: .continuous).strokeBorder(.white.opacity(0.14), lineWidth: 0.5) }
    }
}

/// The story's big type: wide and heavy, shrinking before it would be cut.
private struct RecapHeading: View {
    let text: String
    var size: CGFloat = 32
    var alignment: TextAlignment = .center

    var body: some View {
        Text(text)
            .font(.system(size: size, weight: .black).width(.expanded))
            .foregroundStyle(.white)
            .multilineTextAlignment(alignment)
            .lineLimit(3)
            .minimumScaleFactor(0.55)
            .shadow(color: .black.opacity(0.3), radius: 8, y: 2)
            .accessibilityAddTraits(.isHeader)
    }
}

private struct RecapCover: View {
    let url: String?
    let side: CGFloat
    var radius: CGFloat = 10

    var body: some View {
        ArtworkView(url: url, data: nil, side: side * 1.5, fill: true)
            .frame(width: side, height: side)
            .clipShape(.rect(cornerRadius: radius, style: .continuous))
    }
}

struct RecapPill: View {
    let title: String
    let symbol: String
    var filled = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: symbol)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
                .frame(height: 50)
                .foregroundStyle(filled ? .black : .white)
                .background(.white.opacity(filled ? 1 : 0.2), in: Capsule())
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
    }
}

// MARK: - Pages

/// The Recap's own artwork swings in and settles over its title.
struct OpeningPage: View {
    let entry: RecapEntry
    /// Nil until the songs are here: YouTube's own count includes songs it no
    /// longer plays, and would disagree with the page after this one.
    let songCount: Int?
    @State private var floating = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        RecapSplit {
            RecapCover(url: entry.coverUrl, side: 270, radius: 30)
                .shadow(color: .black.opacity(0.4), radius: 30, y: 16)
                .rotationEffect(.degrees(floating ? 2 : -2))
                .animation(reduceMotion ? nil : .easeInOut(duration: 3).repeatForever(autoreverses: true), value: floating)
                .arrives(0, from: CGSize(width: 0, height: 120), scale: 0.3, turn: -140)
        } detail: {
            VStack(spacing: 10) {
                RecapHeading(text: entry.title, size: 40).arrives(3)
                if let count = songCount {
                    Text(Counted.songs(count))
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(.white.opacity(0.85))
                        .arrives(5)
                }
            }
        }
        .onAppear { if !reduceMotion { floating = true } }
        .accessibilityElement(children: .combine)
    }
}

/// How many songs, over a drifting wall of their covers.
struct CountPage: View {
    let count: Int
    let covers: [String]
    @State private var shown = 0
    @State private var drifting = false
    @Environment(\.recapWide) private var wide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            wall
            VStack(spacing: 0) {
                Text(shown, format: .number)
                    .font(.system(size: 150, weight: .black).width(.expanded))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.4)
                    .contentTransition(.numericText(value: Double(shown)))
                RecapHeading(text: Counted.songs(count).filter { !$0.isNumber }.trimmingCharacters(in: .whitespacesAndNewlines), size: 30)
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.5), radius: 18, y: 4)
            .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear {
            if !reduceMotion { drifting = true }
            withAnimation(reduceMotion ? nil : .smooth(duration: 1.8).delay(0.35)) { shown = count }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Counted.songs(count))
    }

    private var wall: some View {
        let side: CGFloat = wide ? 104 : 116, rows = wide ? 4 : 6, across = wide ? 9 : 6
        return VStack(spacing: 10) {
            ForEach(0..<rows, id: \.self) { row in
                HStack(spacing: 10) {
                    ForEach(0..<across, id: \.self) { column in
                        RecapCover(url: covers.isEmpty ? nil : covers[(row * across + column) % covers.count], side: side, radius: 14)
                    }
                }
                .offset(x: (drifting ? 60 : -60) * (row.isMultiple(of: 2) ? 1 : -1))
            }
        }
        .animation(.linear(duration: 9), value: drifting)
        .rotationEffect(.degrees(-9))
        .opacity(0.38)
        .fixedSize()
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .allowsHitTesting(false)
    }
}

/// The top song under a foil, scratched away with a finger or the pointer.
/// It lifts by itself after a few seconds, or on a tap. With Reduce Motion or
/// VoiceOver the song is simply shown. While scratching, the page waits.
struct TopSongPage: View {
    let song: DetailPageModel.SongPayload?
    let entry: RecapEntry
    let shown: Bool
    var onScratchingChanged: (Bool) -> Void = { _ in }
    @State private var lifted = false
    @State private var touched = false

    private var revealed: Bool { lifted || shown }

    var body: some View {
        RecapSplit {
            ZStack {
                RecapCover(url: song?.thumbnailUrl ?? entry.coverUrl, side: 280, radius: 28)
                    .scaleEffect(revealed ? 1 : 0.92)
                if !revealed {
                    ScratchFoil(side: 280, art: song?.thumbnailUrl ?? entry.coverUrl, onComplete: reveal) {
                        if $0 { touched = true }
                        onScratchingChanged($0)
                    }
                    .frame(width: 280, height: 280)
                    .clipShape(.rect(cornerRadius: 28, style: .continuous))
                    .transition(.opacity.combined(with: .scale(scale: 1.12)))
                }
            }
            .shadow(color: .black.opacity(0.4), radius: 28, y: 14)
            .arrives(1, scale: 0.7, turn: 60)
        } detail: {
            VStack(spacing: 12) {
                RecapHeading(text: String(localized: "Your top song"), size: revealed ? 20 : 34)
                    .opacity(revealed ? 0.8 : 1)
                if let song, revealed {
                    VStack(spacing: 8) {
                        RecapHeading(text: song.title, size: 36)
                        Text(song.artist)
                            .font(.system(size: 20, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.85))
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                    }
                    .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
            .frame(minHeight: 150)
            .arrives(0)
        }
        .task {
            try? await Task.sleep(for: .seconds(4))
            if !Task.isCancelled, !touched { reveal() }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(song.map {
            String(localized: "Your top song: \($0.title) by \($0.artist)")
        } ?? String(localized: "Your top song"))
    }

    private func reveal() {
        withAnimation(.spring(response: 0.55, dampingFraction: 0.72)) { lifted = true }
    }
}

/// The scratch-off foil: starts fully covered and ERASES along the finger's
/// path. The mask is a compositing group where the stroke is drawn with
/// `.destinationOut`, so scratching removes foil rather than painting it on.
/// Reveal fires when about 55% of a coarse grid is really cleared — measured
/// by testing grid cells against the stroke path, not by counting drag events.
struct ScratchFoil: View {
    let side: CGFloat
    let art: String?
    var onComplete: () -> Void
    var onScratchingChanged: (Bool) -> Void = { _ in }
    /// One entry per touch: lifting the finger must not draw a line to the
    /// next place it lands.
    @State private var strokes: [[CGPoint]] = []
    @State private var touching = false
    @State private var clearedCells: Set<Int> = []
    @State private var completed = false

    /// The coarse grid used to measure how much is really cleared.
    private let gridCols = 8
    private let gridRows = 8
    private let revealThreshold = 0.55
    private let strokeRadius: CGFloat = 30

    var body: some View {
        ZStack {
            // The song's own colours, past recognising, under a sheen.
            ArtworkView(url: art, data: nil, side: 60, fill: true)
                .frame(width: side, height: side)
                .blur(radius: 46, opaque: true)
            LinearGradient(
                stops: [
                    .init(color: .white.opacity(0.5), location: 0), .init(color: .white.opacity(0.1), location: 0.35),
                    .init(color: .white.opacity(0.45), location: 0.55), .init(color: .black.opacity(0.15), location: 1),
                ],
                startPoint: .topLeading, endPoint: .bottomTrailing
            )
            VStack(spacing: 10) {
                Image(systemName: "hand.draw.fill").font(.system(size: 34))
                Text(String(localized: "Scratch to reveal"))
                    .font(.system(size: 17, weight: .bold))
            }
            .foregroundStyle(.white)
            .shadow(color: .black.opacity(0.35), radius: 6)
        }
        .compositingGroup()
        .mask {
            Canvas { context, size in
                // Start fully opaque (covered), then erase along the stroke.
                context.fill(Path(CGRect(origin: .zero, size: size)), with: .color(.white))
                context.blendMode = .destinationOut
                for points in strokes {
                    guard let first = points.first else { continue }
                    var path = Path()
                    path.move(to: first)
                    // A single point still needs a segment to get its caps.
                    path.addLine(to: CGPoint(x: first.x + 0.1, y: first.y))
                    for point in points.dropFirst() { path.addLine(to: point) }
                    context.stroke(
                        path,
                        with: .color(.white),
                        style: StrokeStyle(lineWidth: strokeRadius * 2, lineCap: .round, lineJoin: .round)
                    )
                }
            }
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    if !completed {
                        if !touching {
                            touching = true
                            strokes.append([])
                            onScratchingChanged(true)
                        }
                        strokes[strokes.count - 1].append(value.location)
                        updateClearedCells(at: value.location)
                        checkReveal()
                    }
                }
                .onEnded { value in
                    touching = false
                    onScratchingChanged(false)
                    // A tap lifts the whole foil.
                    if !completed, hypot(value.translation.width, value.translation.height) < 8 {
                        completed = true
                        onComplete()
                    }
                }
        )
        .onDisappear { onScratchingChanged(false) }
    }

    /// Marks the grid cells under the latest stroke point as cleared.
    private func updateClearedCells(at point: CGPoint) {
        let cellW = side / CGFloat(gridCols)
        let cellH = side / CGFloat(gridRows)
        let col = Int(point.x / cellW)
        let row = Int(point.y / cellH)
        // Mark a small neighbourhood around the point, since the stroke has
        // width.
        for dc in -1...1 {
            for dr in -1...1 {
                let c = col + dc, r = row + dr
                if c >= 0 && c < gridCols && r >= 0 && r < gridRows {
                    clearedCells.insert(r * gridCols + c)
                }
            }
        }
    }

    private func checkReveal() {
        let total = gridCols * gridRows
        let fraction = Double(clearedCells.count) / Double(total)
        if fraction >= revealThreshold && !completed {
            completed = true
            onScratchingChanged(false)
            onComplete()
        }
    }
}

/// The top five: number one large, the rest arriving under it one by one. A
/// tap plays a little of any of them.
struct TopFivePage: View {
    let songs: [DetailPageModel.SongPayload]
    let playing: String?
    var onPlay: (Int) -> Void

    var body: some View {
        RecapSplit {
            VStack(alignment: .leading, spacing: 16) {
                RecapHeading(text: String(localized: "Your top five"), size: 32, alignment: .leading).arrives(0)
                if let first = songs.first {
                    Button { onPlay(0) } label: {
                        HStack(spacing: 14) {
                            RecapCover(url: first.thumbnailUrl, side: 108, radius: 16)
                                .overlay { bars(first) }
                            VStack(alignment: .leading, spacing: 3) {
                                Text("1").font(.system(size: 44, weight: .black).width(.expanded))
                                Text(first.title).font(.system(size: 19, weight: .bold)).lineLimit(2).minimumScaleFactor(0.8)
                                Text(first.artist).font(.system(size: 15)).opacity(0.8).lineLimit(1)
                            }
                            .multilineTextAlignment(.leading)
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.white)
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .arrives(1, from: CGSize(width: -60, height: 0))
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        } detail: {
            VStack(spacing: 9) {
                ForEach(Array(songs.enumerated().dropFirst()), id: \.offset) { index, song in
                    Button { onPlay(index) } label: {
                        HStack(spacing: 12) {
                            Text("\(index + 1)")
                                .font(.system(size: 24, weight: .black).width(.expanded))
                                .opacity(0.75)
                                .frame(width: 32)
                            RecapCover(url: song.thumbnailUrl, side: 48).overlay { bars(song) }
                            VStack(alignment: .leading, spacing: 2) {
                                Text(song.title).font(.system(size: 16, weight: .semibold))
                                Text(song.artist).font(.system(size: 13)).opacity(0.75)
                            }
                            .lineLimit(1)
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.white)
                        .padding(9)
                        .recapCard()
                        .contentShape(.rect)
                    }
                    .buttonStyle(.plain)
                    .arrives(Double(index) + 1, from: CGSize(width: 90, height: 0))
                }
            }
        }
    }

    @ViewBuilder
    private func bars(_ song: DetailPageModel.SongPayload) -> some View {
        if song.videoId == playing {
            PlayingBars(color: .white)
                .padding(7)
                .background(.black.opacity(0.5), in: Circle())
        }
    }
}

/// The artists with the most songs in this Recap, their names drifting behind.
/// The title is "Artists in your Recap", never "Your top artists": that ranking
/// is YouTube's and the playlist does not carry it.
struct ArtistsPage: View {
    let counts: [(name: String, count: Int, art: String?)]
    let total: Int
    let names: [String]
    @State private var drifting = false
    @Environment(\.recapWide) private var wide
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            marquee
            RecapSplit {
                VStack(spacing: 14) {
                    if !wide { heading }
                    if let leader = counts.first {
                        ArtworkView(url: leader.art, data: nil, side: 260, fill: true)
                            .frame(width: wide ? 170 : 176, height: wide ? 170 : 176)
                            .clipShape(Circle())
                            .overlay { Circle().strokeBorder(.white.opacity(0.35), lineWidth: 3) }
                            .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
                            .arrives(1, from: .zero, scale: 0.2, turn: 180)
                        VStack(spacing: 4) {
                            RecapHeading(text: leader.name, size: 28)
                            line(leader.count).font(.system(size: 16, weight: .medium))
                        }
                        .arrives(2)
                    }
                }
            } detail: {
                VStack(alignment: .leading, spacing: 9) {
                    if wide { heading.padding(.bottom, 6) }
                    ForEach(Array(counts.dropFirst().prefix(wide ? 3 : 4).enumerated()), id: \.offset) { index, artist in
                        HStack(spacing: 12) {
                            ArtworkView(url: artist.art, data: nil, side: 70, fill: true)
                                .frame(width: 46, height: 46)
                                .clipShape(Circle())
                            VStack(alignment: .leading, spacing: 2) {
                                Text(artist.name).font(.system(size: 16, weight: .semibold)).lineLimit(1)
                                line(artist.count).font(.system(size: 13))
                            }
                            Spacer(minLength: 0)
                        }
                        .foregroundStyle(.white)
                        .padding(9)
                        .recapCard()
                        .arrives(Double(index) + 3, from: CGSize(width: index.isMultiple(of: 2) ? 90 : -90, height: 0))
                    }
                }
            }
        }
        .onAppear { if !reduceMotion { drifting = true } }
    }

    private var heading: some View {
        RecapHeading(text: String(localized: "Artists in your Recap"), size: 26, alignment: wide ? .leading : .center).arrives(0)
    }

    private func line(_ count: Int) -> some View {
        Text(String(localized: "\(count) of your \(total) songs")).foregroundStyle(.white.opacity(0.8))
    }

    private var marquee: some View {
        VStack(alignment: .leading, spacing: 2) {
            ForEach(0..<8, id: \.self) { row in
                Text(names.isEmpty ? "" : (0..<10).map { names[(row * 7 + $0) % names.count] }.joined(separator: "   "))
                    .font(.system(size: 62, weight: .black).width(.expanded))
                    .lineLimit(1)
                    .fixedSize()
                    .offset(x: drifting == row.isMultiple(of: 2) ? -260 : -40)
            }
        }
        .animation(.linear(duration: 14), value: drifting)
        .foregroundStyle(.white.opacity(0.07))
        .frame(width: 100, alignment: .leading)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
        .accessibilityHidden(true)
        .allowsHitTesting(false)
    }
}

/// The year's badges, dealt like cards (yearly Recaps only).
struct BadgesPage: View {
    let badges: [RecapBadge]
    @Environment(\.recapWide) private var wide

    var body: some View {
        VStack(spacing: 22) {
            RecapHeading(text: String(localized: "Your badges")).arrives(0)
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 12), count: wide ? 2 : 1), spacing: 12) {
                ForEach(Array(badges.prefix(wide ? 4 : 5).enumerated()), id: \.offset) { index, badge in
                    HStack(spacing: 14) {
                        ArtworkView(url: badge.imageUrl, data: nil, side: 90, fill: true)
                            .frame(width: 56, height: 56)
                            .clipShape(Circle())
                            .overlay(alignment: .bottomTrailing) {
                                if let badgeUrl = badge.badgeUrl {
                                    ArtworkView(url: badgeUrl, data: nil, side: 36, fill: true)
                                        .frame(width: 24, height: 24)
                                        .clipShape(Circle())
                                        .offset(x: 4, y: 4)
                                }
                            }
                        VStack(alignment: .leading, spacing: 3) {
                            Text(badge.title).font(.system(size: 16, weight: .bold)).lineLimit(2)
                            if !badge.detail.isEmpty {
                                Text(badge.detail).font(.system(size: 13)).opacity(0.8).lineLimit(2)
                            }
                        }
                        Spacer(minLength: 0)
                    }
                    .foregroundStyle(.white)
                    .padding(12)
                    .recapCard()
                    .arrives(Double(index) + 1, from: CGSize(width: index.isMultiple(of: 2) ? -140 : 140, height: 60), turn: 30)
                }
            }
        }
        .padding(.horizontal, wide ? 44 : 26)
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// The other Recaps of this year, each with its cover and its top song.
struct SeasonsPage: View {
    let seasons: [RecapEntry]
    let store: RecapStore
    var onOpen: (RecapEntry) -> Void
    @State private var topSongs: [String: DetailPageModel.SongPayload] = [:]
    @Environment(\.recapWide) private var wide

    var body: some View {
        VStack(spacing: 24) {
            RecapHeading(text: String(localized: "Your seasons")).arrives(0)
            let layout = wide ? AnyLayout(HStackLayout(spacing: 16)) : AnyLayout(VStackLayout(spacing: 14))
            layout {
                ForEach(Array(seasons.prefix(4).enumerated()), id: \.offset) { index, season in
                    Button { onOpen(season) } label: { card(season) }
                        .buttonStyle(.plain)
                        .arrives(Double(index) + 1, from: CGSize(width: 0, height: 160), scale: 0.7, turn: 40)
                        .task {
                            topSongs[season.browseId] = try? await store.songs(for: season).first
                        }
                }
            }
        }
        .padding(.horizontal, wide ? 44 : 26)
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func card(_ season: RecapEntry) -> some View {
        let few = seasons.count <= 2
        let layout = wide ? AnyLayout(VStackLayout(alignment: .leading, spacing: 10)) : AnyLayout(HStackLayout(spacing: 14))
        return layout {
            RecapCover(url: season.coverUrl, side: wide ? 150 : few ? 120 : 84, radius: 16)
            VStack(alignment: .leading, spacing: 4) {
                Text(season.title).font(.system(size: 17, weight: .bold)).lineLimit(2)
                Group {
                    if let top = topSongs[season.browseId] {
                        Text(String(localized: "Top song: \(top.title)"))
                    } else if let count = season.songCount {
                        Text(Counted.songs(count))
                    }
                }
                .font(.system(size: 14))
                .opacity(0.8)
                .lineLimit(2)
            }
            .multilineTextAlignment(.leading)
            if !wide { Spacer(minLength: 0) }
        }
        .foregroundStyle(.white)
        .padding(12)
        .frame(maxWidth: wide ? 210 : .infinity, alignment: .leading)
        .recapCard(24)
        .contentShape(.rect)
    }
}

/// The top five of the last Recap of this kind beside this one's. What stayed
/// is marked.
struct BeforePage: View {
    let before: (year: Int, songs: [DetailPageModel.SongPayload])
    let now: (year: Int, songs: [DetailPageModel.SongPayload])
    @Environment(\.recapWide) private var wide

    var body: some View {
        HStack(alignment: .top, spacing: wide ? 28 : 12) {
            column(before, side: -1).opacity(0.85)
            column(now, side: 1)
        }
        .padding(.horizontal, wide ? 44 : 18)
        .padding(.bottom, 26)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func column(_ recap: (year: Int, songs: [DetailPageModel.SongPayload]), side: CGFloat) -> some View {
        let stayed = Set(before.songs.map(\.videoId)).intersection(now.songs.map(\.videoId))
        return VStack(alignment: .leading, spacing: wide ? 8 : 12) {
            RecapHeading(text: String(recap.year), size: wide ? 34 : 38, alignment: .leading)
                .lineLimit(1)
                .arrives(side < 0 ? 0 : 3, from: CGSize(width: side * 80, height: 0))
            ForEach(Array(recap.songs.enumerated()), id: \.offset) { index, song in
                HStack(spacing: 9) {
                    RecapCover(url: song.thumbnailUrl, side: wide ? 42 : 50)
                        .overlay {
                            if stayed.contains(song.videoId) {
                                RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(.white, lineWidth: 2.5)
                            }
                        }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(song.title).font(.system(size: 14, weight: .bold)).lineLimit(wide ? 1 : 2)
                        Text(song.artist).font(.system(size: 12)).opacity(0.75).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                }
                .foregroundStyle(.white)
                .padding(7)
                .recapCard(16)
                .arrives((side < 0 ? 1 : 4) + Double(index), from: CGSize(width: side * 90, height: 0))
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

/// The playlist: its cover, Play, Shuffle, and Save to Library, which really
/// saves and says how it went. Play and Shuffle close the story.
struct PlaylistPage: View {
    let entry: RecapEntry
    let saveState: RecapSaveState
    var onPlay: () -> Void
    var onShuffle: () -> Void
    var onSave: () -> Void
    @Environment(AuthController.self) private var auth

    var body: some View {
        RecapSplit {
            ZStack {
                // The record half out of its sleeve.
                Circle()
                    .fill(RadialGradient(colors: [.white.opacity(0.9), .black, .black.opacity(0.85)], center: .center, startRadius: 8, endRadius: 20))
                    .overlay { Circle().strokeBorder(.white.opacity(0.12), lineWidth: 1).padding(26) }
                    .overlay { Circle().strokeBorder(.white.opacity(0.10), lineWidth: 1).padding(48) }
                    .frame(width: 216, height: 216)
                    .offset(x: 62)
                    .arrives(3, from: CGSize(width: -70, height: 0), scale: 1)
                RecapCover(url: entry.coverUrl, side: 230, radius: 22)
                    .shadow(color: .black.opacity(0.4), radius: 24, y: 12)
                    .offset(x: -28)
            }
            .rotationEffect(.degrees(-4))
            .arrives(0, scale: 0.6, turn: 50)
        } detail: {
            VStack(spacing: 12) {
                RecapHeading(text: entry.title, size: 28).padding(.bottom, 6).arrives(1)
                HStack(spacing: 12) {
                    RecapPill(title: String(localized: "Play"), symbol: "play.fill", filled: true, action: onPlay)
                    RecapPill(title: String(localized: "Shuffle"), symbol: "shuffle", action: onShuffle)
                }
                .arrives(2)
                if auth.signedIn {
                    save.disabled(saveState == .saving || saveState == .saved).arrives(3)
                }
            }
        }
    }

    private var save: RecapPill {
        switch saveState {
        case .idle: RecapPill(title: String(localized: "Save to Library"), symbol: "plus", action: onSave)
        case .saving: RecapPill(title: String(localized: "Saving…"), symbol: "arrow.triangle.2.circlepath", action: onSave)
        case .saved: RecapPill(title: String(localized: "Saved"), symbol: "checkmark", action: onSave)
        case .failed: RecapPill(title: String(localized: "Try Again"), symbol: "arrow.clockwise", action: onSave)
        }
    }
}

/// The end: one shareable card, and on iPhone and iPad the way to the rest of
/// the story, which YouTube gives only to its own app.
struct SummaryPage: View {
    let entry: RecapEntry
    let songs: [DetailPageModel.SongPayload]
    let songInfos: [RecapSongInfo]
    var onShare: () -> Void

    var body: some View {
        RecapSplit {
            RecapShareCard(item: RecapShareItem(entry: entry, songs: songs, songInfos: songInfos), preloadedImages: [:])
                .frame(width: 176, height: 313)
                .clipShape(.rect(cornerRadius: 20, style: .continuous))
                .shadow(color: .black.opacity(0.45), radius: 26, y: 12)
                .rotationEffect(.degrees(-3))
                .arrives(1, from: CGSize(width: 0, height: 200), scale: 0.6, turn: -60)
        } detail: {
            VStack(spacing: 12) {
                RecapHeading(text: String(localized: "That was your Recap"), size: 28).arrives(0)
                RecapPill(title: String(localized: "Share"), symbol: "square.and.arrow.up", filled: true, action: onShare)
                    .arrives(2)
                #if os(iOS)
                Link(destination: URL(string: "https://music.youtube.com/recap")!) {
                    VStack(spacing: 3) {
                        Text(String(localized: "Full story in YouTube Music")).font(.system(size: 16, weight: .semibold))
                        Text(String(localized: "Minutes, genres and more are in the YouTube Music app."))
                            .font(.system(size: 12))
                            .opacity(0.75)
                            .multilineTextAlignment(.center)
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 9)
                    .frame(maxWidth: .infinity)
                    .recapCard(24)
                }
                .arrives(3)
                #endif
            }
        }
    }
}

/// The shareable summary card: artwork, top five songs, and the outright
/// most-songs artist when there is one. Uses its full 1080x1920 frame. When
/// `preloadedImages` carries the cover and song pictures (as the share sheet
/// passes after loading them), those are drawn directly so the rendered image
/// is never blank.
struct RecapShareCard: View {
    let item: RecapShareItem
    let preloadedImages: [String: PlatformImage]
    var colors: [Color] = []

    var body: some View {
        GeometryReader { geo in
            let k = geo.size.width / 1080
            ZStack {
                RecapStoryBackdrop(url: item.entry.coverUrl, preset: colors)
                LinearGradient(
                    colors: [.black.opacity(0.3), .black.opacity(0.75)],
                    startPoint: .top, endPoint: .bottom
                )
                VStack(alignment: .leading, spacing: 20 * k) {
                    // Cover — from the preloaded image when available.
                    if let url = item.entry.coverUrl, let img = preloadedImages[url] {
                        platformImage(img)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 280 * k, height: 280 * k)
                            .clipShape(.rect(cornerRadius: 24 * k, style: .continuous))
                    } else {
                        ArtworkView(url: item.entry.coverUrl, data: nil, side: 540, fill: true)
                            .frame(width: 280 * k, height: 280 * k)
                            .clipShape(.rect(cornerRadius: 24 * k, style: .continuous))
                    }
                    Text(item.entry.title)
                        .font(.system(size: 64 * k, weight: .heavy, design: .rounded))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                    if let count = item.entry.songCount {
                        Text(Counted.songs(count))
                            .font(.system(size: 36 * k, weight: .medium))
                            .foregroundStyle(.white.opacity(0.8))
                    }
                    VStack(alignment: .leading, spacing: 12 * k) {
                        ForEach(Array(item.songs.enumerated()), id: \.element.videoId) { index, song in
                            HStack(spacing: 16 * k) {
                                Text("\(index + 1)")
                                    .font(.system(size: 44 * k, weight: .bold, design: .rounded))
                                    .foregroundStyle(.yellow)
                                    .frame(width: 50 * k)
                                if let url = song.thumbnailUrl, let img = preloadedImages[url] {
                                    platformImage(img)
                                        .resizable()
                                        .aspectRatio(contentMode: .fill)
                                        .frame(width: 72 * k, height: 72 * k)
                                        .clipShape(.rect(cornerRadius: 10 * k, style: .continuous))
                                }
                                VStack(alignment: .leading, spacing: 2 * k) {
                                    Text(song.title)
                                        .font(.system(size: 36 * k, weight: .semibold))
                                        .foregroundStyle(.white)
                                        .lineLimit(1)
                                    Text(song.artist)
                                        .font(.system(size: 28 * k))
                                        .foregroundStyle(.white.opacity(0.7))
                                        .lineLimit(1)
                                }
                            }
                        }
                    }
                    // "Most songs: X" only when X leads outright — we do not
                    // know YouTube's artist ranking.
                    if let leader = recapOutrightLeader(songs: item.songInfos) {
                        Text(String(localized: "Most songs: \(leader.name)"))
                            .font(.system(size: 34 * k, weight: .medium))
                            .foregroundStyle(.white.opacity(0.85))
                    }
                    Spacer(minLength: 0)
                    Text("BITCHORD")
                        .font(.system(size: 28 * k, weight: .bold))
                        .foregroundStyle(.white.opacity(0.5))
                }
                .padding(48 * k)
            }
        }
        .aspectRatio(9.0 / 16.0, contentMode: .fit)
    }

    private func platformImage(_ img: PlatformImage) -> Image {
        #if os(iOS)
        Image(uiImage: img)
        #else
        Image(nsImage: img)
        #endif
    }
}
