import SwiftUI
import BitChordShared
#if os(iOS)
import UIKit
#else
import AppKit
#endif

// MARK: - Mood model

/// A Find Your Mood tile: one of Apple Music's moods or activities, played
/// from one of YouTube Music's mood categories.
///
/// Port of upstream `TopPickMood` (TopPicks.kt). The first seven are Apple
/// Music's "Find Your Mood" stations; the rest are the activities in its
/// Moods and Activities room, shown on the Show All grid. Each is played
/// from one of YouTube Music's eleven mood categories, found by its `params`
/// id — the same in every interface language, so no category list fetch is
/// needed.
enum FindYourMood: String, CaseIterable, Codable, Hashable, Identifiable {
    // Find Your Mood — Apple's seven stations.
    case energy, relax, feelingBlue, feelGood, focus, heartbreak, love
    // Moods and Activities — the Show All grid's remaining tiles.
    case afterHours, aloneTime, chill, commuting, eatingCooking, evening,
         fitness, gaming, home, morning, motivation, outdoors, party, sleep,
         social, sports, summertime, holiday, weekend, wellbeing, work

    var id: String { rawValue }

    /// One of Apple's seven "Find Your Mood" stations, rather than an activity.
    var isCoreMood: Bool {
        switch self {
        case .energy, .relax, .feelingBlue, .feelGood, .focus, .heartbreak, .love:
            return true
        default:
            return false
        }
    }

    /// The YouTube Music mood category this mood is played from.
    var params: String {
        switch self {
        case .energy, .motivation, .sports:
            return "ggMPOg1uX2lRZUZiMnNrQnJW" // Energize
        case .relax, .afterHours, .aloneTime, .chill, .eatingCooking, .evening, .home, .wellbeing:
            return "ggMPOg1uX1JOQWZFeDByc2Jm" // Chill
        case .feelingBlue, .heartbreak:
            return "ggMPOg1uX3NISTh4UmtWcFgz" // Sad
        case .feelGood, .morning, .summertime, .holiday:
            return "ggMPOg1uXzZQbDB5eThLRTQ3" // Feel good
        case .focus, .work:
            return "ggMPOg1uX0NvNGNhWThMYWRh" // Focus
        case .love:
            return "ggMPOg1uX1JCQnB2QXVYVEIz" // Romance
        case .commuting:
            return "ggMPOg1uX044Z2o5WERLckpU" // Commute
        case .fitness, .outdoors:
            return "ggMPOg1uXzIxYkNac21YZ2Z0" // Workout
        case .gaming:
            return "ggMPOg1uX3NmUVV4Vzl3WGQ0" // Gaming
        case .party, .social, .weekend:
            return "ggMPOg1uX2w1aW1CRDFTSUNo" // Party
        case .sleep:
            return "ggMPOg1uX1MxaFQ3Z0JMZkN4" // Sleep
        }
    }

    /// The same category by its live name, which outlives the id: YouTube
    /// rotates the category ids (the Sad id this enum once shipped with now
    /// answers 404, while Chill, Energize and the rest kept theirs), so the
    /// name is what the station resolves its category by, and [params] is the
    /// fallback for a category grid that cannot be read.
    var categoryName: String {
        switch self {
        case .energy, .motivation, .sports:
            return "Energize"
        case .relax, .afterHours, .aloneTime, .chill, .eatingCooking, .evening, .home, .wellbeing:
            return "Chill"
        case .feelingBlue, .heartbreak:
            return "Sad"
        case .feelGood, .morning, .summertime, .holiday:
            return "Feel good"
        case .focus, .work:
            return "Focus"
        case .love:
            return "Romance"
        case .commuting:
            return "Commute"
        case .fitness, .outdoors:
            return "Workout"
        case .gaming:
            return "Gaming"
        case .party, .social, .weekend:
            return "Party"
        case .sleep:
            return "Sleep"
        }
    }

    var displayName: String {
        switch self {
        case .energy:        return "Energy"
        case .relax:         return "Relax"
        case .feelingBlue:   return "Feeling Blue"
        case .feelGood:      return "Feel Good"
        case .focus:         return "Focus"
        case .heartbreak:    return "Heartbreak"
        case .love:          return "Love"
        case .afterHours:    return "After Hours"
        case .aloneTime:     return "Alone Time"
        case .chill:         return "Chill"
        case .commuting:     return "Commuting"
        case .eatingCooking: return "Eating & Cooking"
        case .evening:       return "Evening"
        case .fitness:       return "Fitness"
        case .gaming:        return "Gaming"
        case .home:          return "Home"
        case .morning:       return "Morning"
        case .motivation:    return "Motivation"
        case .outdoors:      return "Outdoors"
        case .party:         return "Party"
        case .sleep:         return "Sleep"
        case .social:        return "Social"
        case .sports:        return "Sports"
        case .summertime:    return "Summertime Sounds"
        case .holiday:       return "Holiday"
        case .weekend:       return "Weekend"
        case .wellbeing:     return "Wellbeing"
        case .work:          return "Work"
        }
    }

    /// A short caption line for the mood, shown under its name on a Top Picks
    /// mood card. The seven core moods carry the same lines HomeMood always
    /// had; the activities get one in the same voice.
    var line: String {
        switch self {
        case .energy:        return String(localized: "Upbeat hits to power through")
        case .relax:         return String(localized: "Unwind with calm favourites")
        case .feelingBlue:   return String(localized: "Songs for a quiet moment")
        case .feelGood:      return String(localized: "Happy tunes to lift your mood")
        case .focus:         return String(localized: "Concentration-friendly picks")
        case .heartbreak:    return String(localized: "For when you need a good cry")
        case .love:          return String(localized: "Romantic tracks for two")
        case .afterHours:    return String(localized: "Late-night sounds for after dark")
        case .aloneTime:     return String(localized: "Music for your own company")
        case .chill:         return String(localized: "Laid-back tracks to settle into")
        case .commuting:     return String(localized: "Sounds for the ride there and back")
        case .eatingCooking: return String(localized: "Kitchen and table company")
        case .evening:       return String(localized: "Wind down as the day ends")
        case .fitness:       return String(localized: "Push through the next rep")
        case .gaming:        return String(localized: "Fuel for the next level")
        case .home:          return String(localized: "Easy listening for home")
        case .morning:       return String(localized: "Start the day on the right note")
        case .motivation:    return String(localized: "Get moving and stay moving")
        case .outdoors:      return String(localized: "Tracks for fresh air")
        case .party:         return String(localized: "Turn it up and dance")
        case .sleep:         return String(localized: "Drift off to these")
        case .social:        return String(localized: "Good times with good company")
        case .sports:        return String(localized: "Game-day energy")
        case .summertime:    return String(localized: "Warm-weather favourites")
        case .holiday:       return String(localized: "Festive sounds for the season")
        case .weekend:       return String(localized: "Make the weekend count")
        case .wellbeing:     return String(localized: "Breathe in, breathe out")
        case .work:          return String(localized: "Focus for the workday")
        }
    }

    /// The tile's flat background, in the hand of Apple Music's mood tiles.
    var backgroundColor: Color {
        switch self {
        case .energy:        return Color(red: 0.12, green: 0.74, blue: 0.22)
        case .relax:         return Color(red: 0.19, green: 0.69, blue: 0.95)
        case .feelingBlue:   return Color(red: 0.15, green: 0.23, blue: 0.70)
        case .feelGood:      return Color(red: 0.95, green: 0.66, blue: 0.00)
        case .focus:         return Color(red: 0.95, green: 0.52, blue: 0.00)
        case .heartbreak:    return Color(red: 0.92, green: 0.21, blue: 0.13)
        case .love:          return Color(red: 0.95, green: 0.30, blue: 0.63)
        case .afterHours:    return Color(red: 0.23, green: 0.12, blue: 0.47)
        case .aloneTime:     return Color(red: 0.17, green: 0.43, blue: 0.55)
        case .chill:         return Color(red: 0.07, green: 0.54, blue: 0.53)
        case .commuting:     return Color(red: 0.09, green: 0.52, blue: 0.37)
        case .eatingCooking: return Color(red: 0.85, green: 0.38, blue: 0.10)
        case .evening:       return Color(red: 0.16, green: 0.23, blue: 0.55)
        case .fitness:       return Color(red: 0.55, green: 0.69, blue: 0.08)
        case .gaming:        return Color(red: 0.14, green: 0.60, blue: 0.16)
        case .home:          return Color(red: 0.05, green: 0.54, blue: 0.42)
        case .morning:       return Color(red: 0.94, green: 0.55, blue: 0.10)
        case .motivation:    return Color(red: 0.75, green: 0.12, blue: 0.29)
        case .outdoors:      return Color(red: 0.30, green: 0.54, blue: 0.12)
        case .party:         return Color(red: 0.76, green: 0.16, blue: 0.48)
        case .sleep:         return Color(red: 0.15, green: 0.15, blue: 0.43)
        case .social:        return Color(red: 0.88, green: 0.31, blue: 0.48)
        case .sports:        return Color(red: 0.11, green: 0.42, blue: 0.82)
        case .summertime:    return Color(red: 1.00, green: 0.55, blue: 0.00)
        case .holiday:       return Color(red: 0.78, green: 0.16, blue: 0.16)
        case .weekend:       return Color(red: 0.48, green: 0.24, blue: 0.76)
        case .wellbeing:     return Color(red: 0.21, green: 0.66, blue: 0.54)
        case .work:          return Color(red: 0.24, green: 0.39, blue: 0.79)
        }
    }

    /// The emblem's stroke colour — a pale tint of the background.
    var strokeColor: Color {
        switch self {
        case .energy:        return Color(red: 0.89, green: 0.96, blue: 0.64)
        case .relax:         return Color(red: 0.71, green: 0.91, blue: 1.00)
        case .feelingBlue:   return Color(red: 0.42, green: 0.77, blue: 1.00)
        case .feelGood:      return Color(red: 1.00, green: 0.91, blue: 0.63)
        case .focus:         return Color(red: 1.00, green: 0.84, blue: 0.64)
        case .heartbreak:    return Color(red: 1.00, green: 0.65, blue: 0.56)
        case .love:          return Color(red: 1.00, green: 0.72, blue: 0.86)
        case .afterHours:    return Color(red: 0.79, green: 0.71, blue: 1.00)
        case .aloneTime:     return Color(red: 0.66, green: 0.89, blue: 0.96)
        case .chill:         return Color(red: 0.65, green: 0.94, blue: 0.90)
        case .commuting:     return Color(red: 0.66, green: 0.94, blue: 0.82)
        case .eatingCooking: return Color(red: 1.00, green: 0.83, blue: 0.66)
        case .evening:       return Color(red: 0.72, green: 0.78, blue: 1.00)
        case .fitness:       return Color(red: 0.94, green: 1.00, blue: 0.66)
        case .gaming:        return Color(red: 0.72, green: 1.00, blue: 0.69)
        case .home:          return Color(red: 0.66, green: 0.95, blue: 0.86)
        case .morning:       return Color(red: 1.00, green: 0.89, blue: 0.65)
        case .motivation:    return Color(red: 1.00, green: 0.70, blue: 0.78)
        case .outdoors:      return Color(red: 0.83, green: 0.96, blue: 0.66)
        case .party:         return Color(red: 1.00, green: 0.75, blue: 0.88)
        case .sleep:         return Color(red: 0.76, green: 0.78, blue: 1.00)
        case .social:        return Color(red: 1.00, green: 0.82, blue: 0.87)
        case .sports:        return Color(red: 0.72, green: 0.85, blue: 1.00)
        case .summertime:    return Color(red: 1.00, green: 0.90, blue: 0.66)
        case .holiday:       return Color(red: 1.00, green: 0.78, blue: 0.78)
        case .weekend:       return Color(red: 0.89, green: 0.80, blue: 1.00)
        case .wellbeing:     return Color(red: 0.78, green: 0.97, blue: 0.90)
        case .work:          return Color(red: 0.77, green: 0.82, blue: 1.00)
        }
    }

    /// The browse id for YouTube Music's Moods & moments category page.
    static let categoryBrowseId = "FEmusic_moods_and_genres_category"

    /// The seven core moods, in Apple Music's order.
    static var coreMoods: [FindYourMood] {
        allCases.filter { $0.isCoreMood }
    }
}

// MARK: - Find Your Mood shelf

/// Home's "Find Your Mood" row: a horizontal run of square mood tiles, each
/// starting its mood's station on tap, with a Show All chevron that opens the
/// full grid of moods and activities.
///
/// Port of upstream `FindYourMoodShelf` (TopPicksShelf.kt). The upstream
/// shuffles the core moods anew on each launch and pull-to-refresh; this port
/// shuffles on each appearance of the feed, held still while the page is
/// scrolled or left and come back to. A tile's queue is fetched when tapped,
/// the same path the Top Picks mood card takes.
struct FindYourMoodShelf: View {
    /// The side padding of the page the shelf sits in; see [ShelfScroller].
    var inset: CGFloat = 24

    @Environment(PlaybackController.self) private var controller
    @Environment(ToastCenter.self) private var toast
    @Environment(\.horizontalSizeClass) private var sizeClass
    @State private var seed: Int = Int.random(in: 0..<Int.max)
    @State private var width: CGFloat = 0
    @State private var loadingMood: FindYourMood?

    /// The core moods, shuffled by the current seed.
    private var moods: [FindYourMood] {
        var rng = SeededRandomNumberGenerator(seed: seed)
        return FindYourMood.coreMoods.shuffled(using: &rng)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Metrics.headingSpacing) {
            FeedSectionHeader(title: String(localized: "Find Your Mood"), showAll: { MoodGridPage() })
            ShelfScroller(inset: inset) {
                LazyHStack(alignment: .top, spacing: 14) {
                    ForEach(moods) { mood in
                        FindYourMoodTile(mood: mood, side: tileSide) {
                            Task { await playMood(mood) }
                        }
                        .overlay {
                            if loadingMood == mood {
                                ProgressView()
                                    .controlSize(.small)
                                    .tint(.white)
                            }
                        }
                        .disabled(loadingMood != nil)
                    }
                }
                .padding(.vertical, 2)
            }
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width = $0 }
    }

    /// A tile's side: the shelf card width on a phone, wider on a regular-size
    /// window, matching `ShelfCarousel.cardSide`.
    private var tileSide: CGFloat {
        ShelfCarousel.cardSide(width: width, sizeClass: sizeClass)
    }

    private func playMood(_ mood: FindYourMood) async {
        loadingMood = mood
        defer { loadingMood = nil }
        let genres = ListeningStore.shared.summary(period: .thisMonth, includeGenres: true)
            .genres.prefix(3).map { $0.name }
        await MoodStation.play(mood, controller: controller, toast: toast, genreHints: Array(genres))
    }
}

/// One Find Your Mood tile: a square of mood artwork with the vendor logo at
/// its top end, and the mood's name under it. Tapping starts the mood's
/// station. Port of upstream `MoodTile` (TopPicksShelf.kt).
struct FindYourMoodTile: View {
    let mood: FindYourMood
    let side: CGFloat
    let onTap: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .topTrailing) {
                    MoodTileArtwork(mood: mood)
                    Image(.bchLogo)
                        .renderingMode(.template)
                        .resizable()
                        .scaledToFit()
                        .foregroundStyle(.white)
                        .frame(height: 11)
                        .frame(width: 11 * 730 / 484)
                        .padding(.top, 8)
                        .padding(.trailing, 8)
                }
                .frame(width: side, height: side)
                .clipShape(.rect(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                Text(mood.displayName.localizedLabel)
                    .font(Theme.Fonts.itemTitle)
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .frame(width: side, alignment: .leading)
            }
        }
        .buttonStyle(.plain)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(hovering ? Color.primary.opacity(0.06) : .clear)
                .padding(-6)
        }
        .contentShape(.rect)
        .onHover { hovering = $0 }
        .modifier(MacCardHoverLift())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(mood.displayName.localizedLabel)
        .accessibilityHint("Plays this mood")
        .accessibilityAddTraits(.isButton)
    }
}

// MARK: - Mood grid page (Show All destination)

/// Every mood and activity, laid out as a grid — the Show All page for Find
/// Your Mood. Apple's seven core moods come first, then the activities.
///
/// Port of upstream `MoodGridPage` (TopPicksShelf.kt), which lays the tiles
/// out as the Library's Show all grid is — the same columns, card width and
/// spacing.
struct MoodGridPage: View {
    @Environment(PlaybackController.self) private var controller
    @Environment(ToastCenter.self) private var toast
    @State private var loadingMood: FindYourMood?

    @State private var gridWidth: CGFloat = 0
    private var count: Int { min(5, max(2, Int((gridWidth + 12) / 152))) }
    private var columns: [GridItem] { Array(repeating: GridItem(.flexible(), spacing: 12), count: count) }
    private var side: CGFloat { max(1, (gridWidth - CGFloat(count - 1) * 12) / CGFloat(count)) }

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(FindYourMood.allCases) { mood in
                    FindYourMoodTile(mood: mood, side: side) {
                        Task { await playMood(mood) }
                    }
                    .overlay {
                        if loadingMood == mood {
                            ProgressView()
                                .controlSize(.small)
                                .tint(.white)
                        }
                    }
                    .disabled(loadingMood != nil)
                }
            }
            .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { gridWidth = $0 }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .navigationTitle("Find Your Mood")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
    }

    private func playMood(_ mood: FindYourMood) async {
        loadingMood = mood
        defer { loadingMood = nil }
        let genres = ListeningStore.shared.summary(period: .thisMonth, includeGenres: true)
            .genres.prefix(3).map { $0.name }
        await MoodStation.play(mood, controller: controller, toast: toast, genreHints: Array(genres))
    }
}

// MARK: - Seeded shuffle

/// A random number generator seeded from an integer, so a shelf's shuffle is
/// stable across redraws and changes only when the seed does — upstream's
/// `Random(seed)` for the mood row.
private struct SeededRandomNumberGenerator: RandomNumberGenerator {
    private var state: UInt64

    init(seed: Int) {
        state = UInt64(truncatingIfNeeded: seed) &* 6364136223846793005 &+ 1442695040888963407
    }

    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}
