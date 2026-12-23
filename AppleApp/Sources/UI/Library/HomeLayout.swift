import Foundation
import BitChordShared

/// One row of Home as the listener arranged it: a stable `key` to match the
/// row the feed hands over, the `title` the editor calls it, and whether it is
/// `visible` on Home.
///
/// Port of upstream `HomeSectionPref` (HomeLayout.kt). The key is what
/// survives feeds changing under it: built-in rows have reserved keys and a
/// YouTube shelf is named by its title, so a row keeps its place and its
/// switch across refetches, restarts and new shelves appearing above it.
struct HomeSectionPref: Codable, Hashable, Identifiable {
    let key: String
    let title: String
    var visible: Bool = true

    var id: String { key }
}

/// The listener's own order and visibility for Home's rows.
///
/// Port of upstream `HomeLayout` (HomeLayout.kt). An empty `sections` list is
/// deliberately the default: it means "everything the feed offers, in the
/// order it arrives", which is what Home did before it was adjustable and
/// what "Restore default" goes back to. Storing choices only once they have
/// been made also means a new built-in row, or a shelf YouTube started
/// serving, appears without anyone having to have toggled it on.
struct HomeLayout: Codable, Hashable {
    var sections: [HomeSectionPref] = []

    var isDefault: Bool { sections.isEmpty }

    func isVisible(key: String) -> Bool {
        sections.first { $0.key == key }?.visible ?? true
    }

    static let `default` = HomeLayout()

    /// Home's Top Picks for You row.
    static let topPicks = "top_picks"

    /// Find Your Mood, the lead row of moods.
    static let findYourMood = "find_your_mood"

    /// The dedicated Recently played shelf, which has its own switch too.
    static let recents = "recents"

    /// Locally built rows — "Jump Back In", "On Repeat", "More like …" —
    /// carry their own keys so the editor lists them like any feed shelf.
    /// See HomeLocalRows.
    static let jumpBackIn = "local:jump_back_in"
    static let onRepeat = "local:on_repeat"
    static let moreLike = "local:more_like"

    /// Whether a key names one of the locally built rows.
    static func isLocalRow(_ key: String) -> Bool {
        key == jumpBackIn || key == onRepeat || key == moreLike
    }

    private static let shelfPrefix = "shelf:"

    /// The key a YouTube shelf is known by: its title, case-folded.
    static func shelfKey(title: String) -> String {
        shelfPrefix + title.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    }

    static func isShelfKey(_ key: String) -> Bool { key.hasPrefix(shelfPrefix) }

    /// The key for a shelf: `recents` for the dedicated history row, so its
    /// own switch and this editor agree, and `shelfKey` for the rest.
    /// "Recently played" is accepted alongside `recentTitle` — the earlier
    /// Apple bridge titled the history row that way, and Home has always
    /// given it the recents treatment.
    static func keyForShelf(title: String, recentTitle: String = "Recents") -> String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.caseInsensitiveCompare(recentTitle.trimmingCharacters(in: .whitespacesAndNewlines)) == .orderedSame {
            return recents
        }
        if trimmed.caseInsensitiveCompare("Recently played") == .orderedSame {
            return recents
        }
        return shelfKey(title: title)
    }
}

extension HomeLayout {
    /// The order `natural` should be drawn in under this layout.
    ///
    /// Rows the layout names come first, in the layout's order, with the saved
    /// visibility applied. Rows it has never seen — a shelf YouTube only just
    /// started serving, or a built-in added in a later version — follow in the
    /// order the feed handed them over, so neither can vanish just because
    /// nobody has dragged them yet. Hidden rows are dropped.
    ///
    /// `natural` must therefore be the feed's own order, with every row
    /// visible, as Home would have drawn it without any layout at all.
    func arrange(natural: [HomeSectionPref]) -> [HomeSectionPref] {
        var seen = Set<String>()
        let rows = natural.filter { seen.insert($0.key).inserted }
        if sections.isEmpty { return rows.filter { $0.visible } }
        let byKey = Dictionary(rows.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var arrangedKeys = Set<String>()
        let arranged: [HomeSectionPref] = sections.reduce(into: []) { result, saved in
            guard arrangedKeys.insert(saved.key).inserted,
                  let naturalPref = byKey[saved.key] else { return }
            result.append(HomeSectionPref(key: naturalPref.key, title: naturalPref.title, visible: saved.visible))
        }
        // Keys are taken before hiding, or a row the listener switched off
        // would look unseen and reappear below the ones they kept.
        let unseen = rows.filter { !arrangedKeys.contains($0.key) && $0.visible }
        return arranged.filter { $0.visible } + unseen
    }

    /// This layout merged with the `natural` rows the feed currently offers,
    /// for editing: rows the listener has arranged keep their place and
    /// switch, and rows that have appeared since are appended so they can be
    /// seen and moved.
    func editableSections(natural: [HomeSectionPref]) -> [HomeSectionPref] {
        var seen = Set<String>()
        let rows = natural.filter { seen.insert($0.key).inserted }
        if sections.isEmpty { return rows }
        let byKey = Dictionary(rows.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
        var savedKeys = Set<String>()
        let saved: [HomeSectionPref] = sections.reduce(into: []) { result, pref in
            guard savedKeys.insert(pref.key).inserted else { return }
            if let natural = byKey[pref.key] {
                result.append(HomeSectionPref(key: natural.key, title: natural.title, visible: pref.visible))
            } else {
                result.append(pref)
            }
        }
        return saved + rows.filter { !savedKeys.contains($0.key) }
    }

    // Keep saved title keys for the first occurrence. Give additional rows
    // with the same heading their own server target or content identity.
    static func keyedShelves(_ shelves: [FeedShelf], recentsTitle: String) -> [(key: String, shelf: FeedShelf)] {
        var seen = Set<String>()
        return shelves.map { shelf in
            let base = keyForShelf(title: shelf.title, recentTitle: recentsTitle)
            let key = seen.insert(base).inserted || base == recents ? base : base + "|" + shelf.id
            return (key, shelf)
        }
    }

    /// Home's rows in the feed's own order, every row visible: Top Picks
    /// first when the row has content or is still building, then each shelf
    /// in the order the feed handed them over, with Find Your Mood following
    /// the lead shelf, deduped by key.
    ///
    /// Both the Home feed (`arrange(natural:)`) and the Customize Home sheet
    /// build their rows from here, so the editor can never list a row Home
    /// would not draw, or miss one it would.
    ///
    /// Port of upstream `homeRows`' natural-order build (HomeScreen.kt): Find
    /// Your Mood follows the lead shelf, as on Apple Music's Home, and stands
    /// alone when the feed carries no shelves.
    static func naturalSections(
        shelves: [FeedShelf],
        showsTopPicks: Bool,
        showsFindYourMood: Bool = true,
        recentsTitle: String = "Recents",
        localRows: [(key: String, shelf: FeedShelf)] = []
    ) -> [HomeSectionPref] {
        var result: [HomeSectionPref] = []
        if showsTopPicks {
            result.append(HomeSectionPref(key: topPicks, title: "Top Picks"))
        }

        // Local rows are spread through the feed rather than stacked on top:
        // On Repeat sits near the top (it is the listener's current obsession),
        // and the other two land between feed shelves so the page reads as one
        // mixed feed rather than "local block, then YouTube block".
        let localByKey = Dictionary(uniqueKeysWithValues: localRows.map { ($0.key, $0.shelf) })
        let onRepeat = localByKey[onRepeat].map { (onRepeat, $0) }
        let jumpBack = localByKey[jumpBackIn].map { (jumpBackIn, $0) }
        let moreLike = localByKey[moreLike].map { (moreLike, $0) }

        if let onRepeat { result.append(HomeSectionPref(key: onRepeat.0, title: onRepeat.1.title)) }

        var seen = Set<String>()
        var placedJumpBack = false
        var placedMoreLike = false
        let keyed = keyedShelves(shelves, recentsTitle: recentsTitle)
        for (index, pair) in keyed.enumerated() {
            let (key, shelf) = pair
            // Spread positions are checked before the duplicate guard: a
            // `continue` on a repeated title must not silently drop a local
            // row because the feed happened to repeat a shelf at index 1 or 3.
            if index == 1, let jumpBack, !placedJumpBack {
                result.append(HomeSectionPref(key: jumpBack.0, title: jumpBack.1.title))
                placedJumpBack = true
            }
            if index == 3, let moreLike, !placedMoreLike {
                result.append(HomeSectionPref(key: moreLike.0, title: moreLike.1.title))
                placedMoreLike = true
            }
            guard seen.insert(key).inserted else { continue }
            result.append(HomeSectionPref(key: key, title: shelf.title))
            // Find Your Mood follows the lead shelf, as on Apple Music's Home.
            if index == 0 && showsFindYourMood {
                result.append(HomeSectionPref(key: findYourMood, title: "Find Your Mood"))
            }
        }
        // Any local row the spread positions never reached — a short feed, or
        // every shelf at the spread index being a duplicate — is appended
        // rather than silently dropped.
        if !placedJumpBack, let jumpBack {
            result.append(HomeSectionPref(key: jumpBack.0, title: jumpBack.1.title))
        }
        if !placedMoreLike, let moreLike {
            result.append(HomeSectionPref(key: moreLike.0, title: moreLike.1.title))
        }
        if shelves.isEmpty && showsFindYourMood {
            result.append(HomeSectionPref(key: findYourMood, title: "Find Your Mood"))
        }
        return result
    }

    /// Speed Dial at the head of Home, unless the listener has placed its shelf.
    ///
    /// Port of upstream `withSpeedDialLeading` (HomeScreen.kt). Switched on,
    /// Speed Dial is the row meant to be at hand, so it leads the arranged
    /// rows. A listener who has moved that shelf in the Home editor has said
    /// where they want it — the saved layout naming the key is that say — and
    /// their place stands.
    func withSpeedDialLeading(_ rows: [HomeSectionPref], key: String?) -> [HomeSectionPref] {
        guard let key, !sections.contains(where: { $0.key == key }) else { return rows }
        guard let at = rows.firstIndex(where: { $0.key == key }), at > 0 else { return rows }
        var moved = rows
        moved.insert(moved.remove(at: at), at: 0)
        return moved
    }
}

// MARK: - Persistence

/// The listener's Home layout and Speed Dial switch, persisted through the
/// same `PlatformSettings` store the rest of the app uses (upstream keeps
/// them in `AppSettings` as `home_layout` / `home_speed_dial`; the Apple
/// shared `AppSettings` does not carry these keys, so they live here against
/// `PlatformSettings` directly).
@MainActor @Observable
final class HomePrefs {
    static let shared = HomePrefs()

    private static let layoutKeyPrefix = "home_layout"
    private static let speedDialKey = "home_speed_dial"

    /// Named rows carry stable keys that do not change with the interface
    /// language; only title-derived shelf keys do. The layout is therefore
    /// stored per language, and named-row preferences are carried across a
    /// language change so hiding Top Picks in English also hides it in German.
    private static func layoutKey(for language: String) -> String {
        "\(layoutKeyPrefix):\(language)"
    }

    /// The current app language tag, used to scope the layout.
    private var currentLanguage: String {
        let lang = PlatformSettings.shared.getString(key: "app_language", default: "")
        return lang.isEmpty ? Locale.autoupdatingCurrent.identifier : lang
    }

    private(set) var layout: HomeLayout = .default
    private(set) var speedDialEnabled: Bool = false

    /// The language the currently loaded layout belongs to.
    private var loadedLanguage: String?

    private init() { reload() }

    func reload() {
        let language = currentLanguage
        loadLayout(for: language)
        loadedLanguage = language
        speedDialEnabled = PlatformSettings.shared.getBoolean(key: Self.speedDialKey, default: false)
    }

    /// Loads the layout for `language`, carrying named-row preferences over
    /// from the previously loaded language when this language has no saved
    /// layout of its own yet.
    private func loadLayout(for language: String) {
        var json = PlatformSettings.shared.getString(key: Self.layoutKey(for: language), default: "")
        // One layout for every language is how it used to be kept. It belongs
        // to whichever language is in use at the first launch after that.
        let old = PlatformSettings.shared.getString(key: Self.layoutKeyPrefix, default: "")
        if !old.isEmpty {
            if json.isEmpty {
                json = old
                PlatformSettings.shared.putString(key: Self.layoutKey(for: language), value: old)
            }
            PlatformSettings.shared.putString(key: Self.layoutKeyPrefix, value: "")
        }
        if !json.isEmpty,
           let data = json.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(HomeLayout.self, from: data) {
            layout = decoded
        } else {
            // No layout saved for this language yet. Start from default, but
            // carry over the named rows (stable keys) from whatever layout was
            // previously loaded, so a language change does not reset the
            // listener's choices for Top Picks, Recents, Find Your Mood or the
            // local rows.
            let carried = layout.sections.filter { !HomeLayout.isShelfKey($0.key) }
            layout = HomeLayout(sections: carried)
        }
    }

    /// Called when the app language changes: saves the current layout under
    /// the old language's key, then loads the new language's layout.
    func languageDidChange() {
        if let loadedLanguage {
            saveLayout(layout, for: loadedLanguage)
        }
        let language = currentLanguage
        loadLayout(for: language)
        loadedLanguage = language
    }

    func setLayout(_ newValue: HomeLayout) {
        layout = newValue
        saveLayout(newValue, for: currentLanguage)
    }

    private func saveLayout(_ value: HomeLayout, for language: String) {
        if let data = try? JSONEncoder().encode(value),
           let json = String(data: data, encoding: .utf8) {
            PlatformSettings.shared.putString(key: Self.layoutKey(for: language), value: json)
        }
    }

    func resetLayout() { setLayout(.default) }

    func setSpeedDialEnabled(_ value: Bool) {
        speedDialEnabled = value
        PlatformSettings.shared.putBoolean(key: Self.speedDialKey, value: value)
    }
}
