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
            return "ggMPOg1uX0JLQ0gySWZKZVY1" // Sad
        case .feelGood, .morning, .summertime, .holiday:
            return "ggMPOg1uXzZQbDB5eThLRTQ3" // Feel good
        case .focus, .work:
            return "ggMPOg1uX0NvNGNhWThMYWRh" // Focus
        case .love:
            return "ggMPOg1uX0FzQ2FhZWtUY211" // Romance
        case .commuting:
            return "ggMPOg1uX044Z2o5WERLckpU" // Commute
        case .fitness, .outdoors:
            return "ggMPOg1uX09LWkhnTjRGRUJh" // Workout
        case .gaming:
            return "ggMPOg1uX3NmUVV4Vzl3WGQ0" // Gaming
        case .party, .social, .weekend:
            return "ggMPOg1uX0pmQ0s2V0JRclZs" // Party
        case .sleep:
            return "ggMPOg1uX1MxaFQ3Z0JMZkN4" // Sleep
        }
    }

    var displayName: String {
        switch self {
        case .energy:        return "Energize"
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
        case .summertime:    return "Summertime"
        case .holiday:       return "Holiday"
        case .weekend:       return "Weekend"
        case .wellbeing:     return "Wellbeing"
        case .work:          return "Work"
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

    /// The emblem drawn on the tile, as an SF Symbol.
    var emblem: String {
        switch self {
        case .energy:        return "bolt.fill"
        case .relax:         return "leaf.fill"
        case .feelingBlue:   return "cloud.rain.fill"
        case .feelGood:      return "sun.max.fill"
        case .focus:         return "circle.circle.fill"
        case .heartbreak:    return "heart.slash.fill"
        case .love:          return "heart.fill"
        case .afterHours:    return "moon.stars.fill"
        case .aloneTime:     return "person.fill"
        case .chill:         return "water.waves"
        case .commuting:     return "car.fill"
        case .eatingCooking: return "fork.knife"
        case .evening:       return "sunset.fill"
        case .fitness:       return "figure.run"
        case .gaming:        return "gamecontroller.fill"
        case .home:          return "house.fill"
        case .morning:       return "sunrise.fill"
        case .motivation:    return "flame.fill"
        case .outdoors:      return "mountain.2.fill"
        case .party:         return "party.popper.fill"
        case .sleep:         return "bed.double.fill"
        case .social:        return "person.2.fill"
        case .sports:        return "sportscourt.fill"
        case .summertime:    return "sun.min.fill"
        case .holiday:       return "gift.fill"
        case .weekend:       return "calendar"
        case .wellbeing:     return "sparkles"
        case .work:          return "briefcase.fill"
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
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center) {
                Text("Find Your Mood")
                    .font(.headline)
                    .lineLimit(2)
                Spacer(minLength: 8)
                PushLink(destination: MoodGridPage()) {
                    HStack(spacing: 2) {
                        Text("Show all")
                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                    }
                    .font(.callout)
                    .foregroundStyle(.tint)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Show all moods")
            }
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

    /// A mood tile's queue: the mood category's own playlists, the first
    /// shelf's first playlist fetched and played shuffled — the same path the
    /// Top Picks mood card takes.
    private func playMood(_ mood: FindYourMood) async {
        loadingMood = mood
        defer { loadingMood = nil }
        do {
            let shelves = try await InnertubeFeed.shared.moodGenreShelves(
                browseId: FindYourMood.categoryBrowseId, params: mood.params
            )
            for shelf in shelves {
                for item in shelf.items {
                    guard let browseId = item.browseId, browseId.hasPrefix("VL") else { continue }
                    let page = try await InnertubeDetail.shared.browse(browseId: browseId)
                    let entries = page.songs.map { $0.asEntry(fallbackArt: page.thumbnailUrl) }
                    guard !entries.isEmpty else { continue }
                    controller.play(
                        entries,
                        context: mood.displayName,
                        contextID: browseId,
                        shuffleRequested: true,
                        shuffleStart: true
                    )
                    return
                }
            }
            toast.show("No playlists for this mood right now")
        } catch {
            AuthController.reportIfSessionExpired(error)
            toast.show("Couldn't play this mood")
        }
    }
}

/// One Find Your Mood tile: a square of flat colour with a pale emblem, and
/// the mood's name under it. Tapping starts the mood's station.
struct FindYourMoodTile: View {
    let mood: FindYourMood
    let side: CGFloat
    let onTap: () -> Void

    @State private var hovering = false

    var body: some View {
        Button(action: onTap) {
            VStack(alignment: .leading, spacing: 8) {
                ZStack {
                    mood.backgroundColor
                    Image(systemName: mood.emblem)
                        .font(.system(size: side * 0.32, weight: .light))
                        .foregroundStyle(mood.strokeColor)
                }
                .frame(width: side, height: side)
                .clipShape(.rect(cornerRadius: 12, style: .continuous))
                .shadow(color: .black.opacity(0.15), radius: 5, y: 2)
                Text(mood.displayName)
                    .font(.callout.weight(.semibold))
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
        .accessibilityLabel(mood.displayName)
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

    private let columns = [GridItem(.adaptive(minimum: 150, maximum: 180), spacing: 16)]

    var body: some View {
        ScrollView {
            LazyVGrid(columns: columns, spacing: 20) {
                ForEach(FindYourMood.allCases) { mood in
                    FindYourMoodTile(mood: mood, side: 160) {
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
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .navigationTitle("Find Your Mood")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.large)
        #endif
    }

    /// A mood tile's queue: the mood category's own playlists, the first
    /// shelf's first playlist fetched and played shuffled — the same path the
    /// Top Picks mood card takes.
    private func playMood(_ mood: FindYourMood) async {
        loadingMood = mood
        defer { loadingMood = nil }
        do {
            let shelves = try await InnertubeFeed.shared.moodGenreShelves(
                browseId: FindYourMood.categoryBrowseId, params: mood.params
            )
            for shelf in shelves {
                for item in shelf.items {
                    guard let browseId = item.browseId, browseId.hasPrefix("VL") else { continue }
                    let page = try await InnertubeDetail.shared.browse(browseId: browseId)
                    let entries = page.songs.map { $0.asEntry(fallbackArt: page.thumbnailUrl) }
                    guard !entries.isEmpty else { continue }
                    controller.play(
                        entries,
                        context: mood.displayName,
                        contextID: browseId,
                        shuffleRequested: true,
                        shuffleStart: true
                    )
                    return
                }
            }
            toast.show("No playlists for this mood right now")
        } catch {
            AuthController.reportIfSessionExpired(error)
            toast.show("Couldn't play this mood")
        }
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
