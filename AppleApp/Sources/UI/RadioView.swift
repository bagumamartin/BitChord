import SwiftUI
import BitChordShared

/// YouTube Music's signed-in "Mixed for you" page, presented as Radio.
///
/// Upstream's `MixesScreen` flattens the service's cards and sorts them into
/// signature stations, the listener's own mixes, and one shelf per mood. The
/// Apple bridge requests this feed in English, so the displayed titles are also
/// the English keys used by upstream's grouping.
struct RadioView: View {
    @Environment(AuthController.self) private var auth
    @State private var model = RadioPageModel()

    var body: some View {
        PageStack {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    #if os(macOS)
                    // The Mac toolbar title is small, so the page carries the
                    // same large heading that iOS draws in its navigation bar.
                    Text("Radio")
                        .font(.largeTitle.bold())
                        .padding(.horizontal, 16)
                        .padding(.top, 8)
                        .padding(.bottom, 14)
                    #endif
                    content
                }
            }
            .navigationTitle("Radio")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                TopBarLeadingItems()
                ToolbarItem(placement: .topBarTrailing) { TopBarAccountButton() }
            }
            #endif
            .refreshable {
                guard auth.signedIn else { return }
                await model.load(force: true)
            }
            .task(id: auth.sessionEpoch) {
                guard auth.signedIn else { return }
                await model.load(force: false)
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        if !auth.signedIn {
            SignInBanner { auth.loginPresented = true }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
        } else {
            switch model.phase {
            case .loading:
                RadioLoading()
            case .failed(let message):
                RadioMessageState(message, actionTitle: "Retry") {
                    Task { await model.retry() }
                }
            case .loaded(let sections):
                if sections.isEmpty {
                    RadioMessageState(
                        "No mixes yet. Keep listening and YouTube Music will make some for you."
                    )
                } else {
                    RadioSectionsView(sections: sections)
                }
            }
        }
    }
}

@MainActor @Observable
final class RadioPageModel {
    enum Phase {
        case loading
        case loaded(RadioSections)
        case failed(String)
    }

    private(set) var phase: Phase = .loading
    private var loadedGeneration: Int64?
    private var requestID = UUID()

    func load(force: Bool) async {
        let generation = PageSession.generation()
        let id = UUID()
        requestID = id
        if loadedGeneration != generation { phase = .loading }
        loadedGeneration = generation

        do {
            let shelves = try await InnertubeFeed.shared.madeForYou(force: force)
            guard generation == PageSession.generation(), requestID == id, !Task.isCancelled else { return }
            let mixes = shelves.flatMap(\.items).map {
                RadioMix(item: $0, englishTitle: $0.title)
            }
            phase = .loaded(RadioMixGrouping.group(mixes))
        } catch {
            guard generation == PageSession.generation(), requestID == id, !Task.isCancelled else { return }
            AuthController.reportIfSessionExpired(error)
            phase = .failed(error.localizedDescription)
        }
    }

    func retry() async {
        phase = .loading
        await load(force: true)
    }
}

/// A mix card beside the English title used to classify it.
struct RadioMix: Identifiable, Hashable {
    let item: ShelfCard
    let englishTitle: String

    var id: String { item.browseId ?? item.title }
}

struct RadioMoodMixes: Identifiable, Hashable {
    let key: String
    let name: String
    let items: [RadioMix]

    var id: String { key }
}

struct RadioSections: Hashable {
    let stations: [RadioMix]
    let yours: [RadioMix]
    let moods: [RadioMoodMixes]

    var isEmpty: Bool { stations.isEmpty && yours.isEmpty && moods.isEmpty }
}

/// Port of upstream `groupMixes` and `moodHeading` from `MixesScreen.kt`.
enum RadioMixGrouping {
    private struct RankedMix {
        let mix: RadioMix
        let order: Int
        let index: Int
    }

    private struct MoodBucket {
        let englishName: String
        var members: [RankedMix]
    }

    private static let signatureMixes = [
        "my supermix", "discover mix", "new release mix",
        "replay mix", "archive mix", "liked music",
    ]

    private static let moodSupermix = try! NSRegularExpression(
        pattern: #"^(.+?)\s+supermix$"#, options: [.caseInsensitive]
    )
    private static let numberedMix = try! NSRegularExpression(
        pattern: #"^(.+?)\s+mix\s*(\d+)$"#, options: [.caseInsensitive]
    )

    static func group(_ mixes: [RadioMix]) -> RadioSections {
        var seen = Set<String>()
        let unique = mixes.filter { seen.insert($0.id).inserted }
        var stations: [RankedMix] = []
        var yours: [RadioMix] = []
        var moodOrder: [String] = []
        var moodBuckets: [String: MoodBucket] = [:]

        func addMood(_ name: String, order: Int, mix: RadioMix, index: Int) {
            let key = name.lowercased()
            if moodBuckets[key] == nil { moodOrder.append(key) }
            var bucket = moodBuckets[key] ?? MoodBucket(englishName: name, members: [])
            bucket.members.append(RankedMix(mix: mix, order: order, index: index))
            moodBuckets[key] = bucket
        }

        for (index, mix) in unique.enumerated() {
            let key = mix.englishTitle.trimmingCharacters(in: .whitespacesAndNewlines)
            let rank = signatureMixes.firstIndex(of: key.lowercased())
            if let rank {
                stations.append(RankedMix(mix: mix, order: rank, index: index))
                continue
            }
            if let groups = captures(moodSupermix, in: key) {
                addMood(groups[1], order: 0, mix: mix, index: index)
                continue
            }
            if let groups = captures(numberedMix, in: key), groups[1].lowercased() != "my" {
                addMood(
                    groups[1], order: Int(groups[2]) ?? Int.max,
                    mix: mix, index: index
                )
                continue
            }
            yours.append(mix)
        }

        let sortedStations = stations.sorted { lhs, rhs in
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return lhs.index < rhs.index
        }.map(\.mix)

        let moods = moodOrder.compactMap { key -> RadioMoodMixes? in
            guard let bucket = moodBuckets[key] else { return nil }
            let members = bucket.members.sorted { lhs, rhs in
                if lhs.order != rhs.order { return lhs.order < rhs.order }
                return lhs.index < rhs.index
            }
            return RadioMoodMixes(
                key: key,
                name: moodHeading(englishName: bucket.englishName, members: members),
                items: members.map(\.mix)
            )
        }

        return RadioSections(stations: sortedStations, yours: yours, moods: moods)
    }

    private static func captures(_ regex: NSRegularExpression, in value: String) -> [String]? {
        let range = NSRange(value.startIndex..<value.endIndex, in: value)
        guard let match = regex.firstMatch(in: value, range: range) else { return nil }
        var groups: [String] = []
        for index in 0..<match.numberOfRanges {
            guard let groupRange = Range(match.range(at: index), in: value) else { return nil }
            groups.append(String(value[groupRange]))
        }
        return groups
    }

    private static func moodHeading(englishName: String, members: [RankedMix]) -> String {
        let shownInEnglish = members.allSatisfy {
            $0.mix.item.title.trimmingCharacters(in: .whitespacesAndNewlines)
                == $0.mix.englishTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if shownInEnglish { return englishName }

        let numbered = members.filter { $0.order > 0 }.map {
            $0.mix.item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        var heading: String
        if numbered.count >= 2 {
            heading = numbered.dropFirst().reduce(into: numbered[0]) { result, title in
                result = commonPrefix(result, title)
            }
        } else if numbered.count == 1 {
            heading = numbered[0]
        } else {
            heading = members.first?.mix.item.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        }
        while let last = heading.last, !last.isLetter { heading.removeLast() }

        if heading.count >= 2 { return heading }
        return members.first?.mix.item.title.trimmingCharacters(in: .whitespacesAndNewlines) ?? englishName
    }

    private static func commonPrefix(_ lhs: String, _ rhs: String) -> String {
        var prefix = ""
        for (left, right) in zip(lhs, rhs) {
            guard left == right else { break }
            prefix.append(left)
        }
        return prefix
    }
}

private struct RadioSectionsView: View {
    let sections: RadioSections

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !sections.stations.isEmpty {
                RadioStationGrid(items: sections.stations)
                    .padding(.bottom, 26)
            }
            if !sections.yours.isEmpty {
                RadioFeatureCarousel(items: sections.yours)
                    .padding(.bottom, 26)
            }
            ForEach(sections.moods) { mood in
                ShelfCarousel(
                    shelf: FeedShelf(title: mood.name, items: mood.items.map(\.item)),
                    inset: 16
                )
                .padding(.horizontal, 16)
                .padding(.bottom, 26)
            }
        }
    }
}

/// The named mixes as square station tiles, three across and six when the
/// content width reaches upstream's 600pt wide-grid threshold.
private struct RadioStationGrid: View {
    let items: [RadioMix]
    @State private var width: CGFloat = 0

    private var columnCount: Int { width - 32 >= 600 ? 6 : 3 }
    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: columnCount)
    }

    var body: some View {
        LazyVGrid(columns: columns, spacing: 12) {
            ForEach(items) { mix in
                RadioStationTile(mix: mix)
            }
        }
        .padding(.horizontal, 16)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }
}

private struct RadioStationTile: View {
    let mix: RadioMix

    var body: some View {
        RadioCardTap(card: mix.item) {
            GeometryReader { proxy in
                ZStack(alignment: .bottom) {
                    ArtworkView(url: mix.item.thumbnailUrl, data: nil, side: proxy.size.width, fill: true)
                        .scaleEffect(1.08)
                        .blur(radius: 3)
                    LinearGradient(colors: [.black.opacity(0.10), .black.opacity(0.24), .black.opacity(0.72)],
                                   startPoint: .top, endPoint: .bottom)
                    VStack(spacing: 0) {
                        ZStack {
                            Image(.bchLogo)
                                .renderingMode(.template)
                                .resizable()
                                .scaledToFit()
                                .frame(
                                    width: proxy.size.width * 0.42,
                                    height: proxy.size.width * 0.42 * 484 / 730
                                )
                                .foregroundStyle(.white)
                                .shadow(color: .black.opacity(0.45), radius: 4, y: 1)
                                .accessibilityHidden(true)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        Text(mix.item.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: .infinity)
                            .padding(.horizontal, 8)
                            .padding(.bottom, 9)
                    }
                }
            }
            .aspectRatio(1, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 12, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(.primary.opacity(0.10), lineWidth: 0.5)
            }
            .contentShape(.rect(cornerRadius: 12, style: .continuous))
            .modifier(MacCardHoverLift())
        }
        .shelfCardContextMenu(mix.item)
    }
}

/// The listener's own mixes as fixed-width cards with an artwork-tinted
/// caption band, upstream's `FeatureCarousel`.
private struct RadioFeatureCarousel: View {
    let items: [RadioMix]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text("Your Mixes")
                .font(.headline)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
            ShelfScroller(inset: 16) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(items) { mix in
                        RadioFeatureCard(mix: mix)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .padding(.horizontal, 16)
    }
}

private struct RadioFeatureCard: View {
    let mix: RadioMix
    @Environment(\.colorScheme) private var colorScheme
    @State private var artwork: Data?
    @State private var tint: ArtworkPalette.PageTint?

    private var card: ShelfCard { mix.item }
    private var wash: Color { tint?.wash ?? Color.secondary.opacity(0.14) }
    private var titleColor: Color { colorScheme == .dark ? .white : .primary }
    private var subtitleColor: Color {
        colorScheme == .dark ? .white.opacity(0.72) : .secondary
    }

    var body: some View {
        RadioCardTap(card: card) {
            VStack(alignment: .leading, spacing: 0) {
                ArtworkView(url: card.thumbnailUrl, data: nil, side: 240, fill: true)
                    .aspectRatio(1, contentMode: .fit)
                VStack(alignment: .leading, spacing: 2) {
                    Text(card.title)
                        .font(.headline)
                        .foregroundStyle(titleColor)
                        .lineLimit(1)
                    Text(card.subtitle ?? "")
                        .font(.subheadline)
                        .foregroundStyle(subtitleColor)
                        .lineLimit(2)
                        .frame(maxWidth: .infinity, minHeight: 40, alignment: .top)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 240)
            .background(wash)
            .clipShape(.rect(cornerRadius: 14, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(.primary.opacity(0.10), lineWidth: 0.5)
            }
            .contentShape(.rect(cornerRadius: 14, style: .continuous))
            .modifier(MacCardHoverLift())
        }
        .shelfCardContextMenu(card)
        .task(id: card.thumbnailUrl) { await loadArtwork() }
        .onChange(of: colorScheme) { _, _ in updateTint() }
    }

    private func loadArtwork() async {
        artwork = nil
        tint = nil
        guard let url = card.thumbnailUrl else { return }
        let sized = SharedArtwork.sized(url, 256) ?? url
        let headers = WebDavBridge.shared.playbackHeaders(fileUrl: sized)
        let data = await ArtworkRequests.shared.data(url: sized, headers: headers)
        guard !Task.isCancelled else { return }
        artwork = data
        updateTint()
    }

    private func updateTint() {
        guard let artwork else {
            tint = nil
            return
        }
        tint = ArtworkPalette.pageTint(
            from: artwork, seed: card.id.hashValue, dark: colorScheme == .dark
        )
    }
}

/// Radio cards open the playlist they represent. Upstream does not turn a
/// card without a browse id into a track radio from this page.
private struct RadioCardTap<Content: View>: View {
    let card: ShelfCard
    @ViewBuilder var content: Content

    var body: some View {
        if let browseId = card.browseId, !browseId.isEmpty {
            PushLink(destination: DetailView(browseId: browseId, initialTitle: card.title)) {
                content
            }
            .buttonStyle(.plain)
        } else {
            content
        }
    }
}

private struct RadioLoading: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 28) {
            ForEach(0..<3, id: \.self) { index in
                SkeletonShelf(titleWidth: [140, 110, 160][index], inset: 16)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
        .accessibilityElement()
        .accessibilityLabel("Loading")
    }
}

private struct RadioMessageState: View {
    let message: String
    var actionTitle: String? = nil
    var action: (() -> Void)? = nil

    init(_ message: String, actionTitle: String? = nil, action: (() -> Void)? = nil) {
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    var body: some View {
        VStack(spacing: 16) {
            Text(verbatim: message)
                .font(.body)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity)
            if let actionTitle, let action {
                Button(actionTitle, action: action)
                    .buttonStyle(.bordered)
            }
        }
        .padding(.horizontal, 22)
        .padding(.vertical, 48)
    }
}
