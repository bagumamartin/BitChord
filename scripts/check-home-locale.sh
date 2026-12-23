#!/bin/bash
# Syntax and logic check for the Home locale + local-rows changes.
# Uses only swiftc -parse and pure-Swift extraction — no framework build.
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build

echo "== swiftc -parse on changed Swift files =="
for f in \
  AppleApp/Sources/App/InnertubeHome.swift \
  AppleApp/Sources/App/PageSession.swift \
  AppleApp/Sources/UI/FeedViews.swift \
  AppleApp/Sources/UI/Library/HomeView.swift \
  AppleApp/Sources/UI/Library/HomeLayout.swift \
  AppleApp/Sources/UI/Library/HomeLocalRows.swift \
  AppleApp/Sources/UI/Library/TopPicksShelf.swift \
  AppleApp/Sources/UI/Library/FindYourMoodShelf.swift \
  AppleApp/Sources/UI/Library/MoodStation.swift \
; do
  xcrun swiftc -parse "$f"
  echo "  OK $f"
done

echo "== HomeLayout.naturalSections: local rows spread between feed shelves =="
{
  # Extract the pure-logic parts of HomeLayout.swift (no SwiftUI, no BitChordShared).
  sed '/import BitChordShared/d; /^@MainActor/,$d' AppleApp/Sources/UI/Library/HomeLayout.swift
  cat <<'SWIFT'

// Minimal stand-ins for the types HomeLayout references.
struct FeedShelf {
    let title: String
    let items: [ShelfCard]
    let subtitle: String?
    let layout: String?
    let moreBrowseId: String?
    let moreParams: String?
    var id: String { title }
}
struct ShelfCard {
    let title: String
    let subtitle: String?
    let thumbnailUrl: String?
    let videoId: String?
    let browseId: String?
    let isExplicit: Bool?
    let isVideo: Bool?
    var id: String { videoId ?? browseId ?? title }
}

func verify() {
    // Feed with 5 shelves.
    let shelves = (0..<5).map { i in
        FeedShelf(title: "Shelf \(i)", items: [], subtitle: nil, layout: nil,
                  moreBrowseId: nil, moreParams: nil)
    }
    let localRows: [(key: String, shelf: FeedShelf)] = [
        ("local:on_repeat", FeedShelf(title: "On Repeat", items: [], subtitle: nil, layout: "LIST", moreBrowseId: nil, moreParams: nil)),
        ("local:jump_back_in", FeedShelf(title: "Jump Back In", items: [], subtitle: nil, layout: nil, moreBrowseId: nil, moreParams: nil)),
        ("local:more_like", FeedShelf(title: "More like X", items: [], subtitle: nil, layout: nil, moreBrowseId: nil, moreParams: nil)),
    ]
    let sections = HomeLayout.naturalSections(
        shelves: shelves, showsTopPicks: true, showsFindYourMood: true,
        localRows: localRows
    )
    let keys = sections.map { $0.key }

    // Top Picks first.
    precondition(keys.first == HomeLayout.topPicks, "Top Picks should lead")
    // On Repeat near the top (right after Top Picks).
    let onRepeatIdx = keys.firstIndex(of: "local:on_repeat")!
    precondition(onRepeatIdx == 1, "On Repeat should be at position 1, got \(onRepeatIdx)")
    // Jump Back In spread between feed shelves (after the 2nd shelf).
    let jumpIdx = keys.firstIndex(of: "local:jump_back_in")!
    precondition(jumpIdx > 2, "Jump Back In should be spread into the feed, got \(jumpIdx)")
    // More like spread further down (after the 4th shelf).
    let moreIdx = keys.firstIndex(of: "local:more_like")!
    precondition(moreIdx > jumpIdx, "More like should come after Jump Back In")
    // All three local rows present.
    precondition(keys.contains("local:on_repeat"))
    precondition(keys.contains("local:jump_back_in"))
    precondition(keys.contains("local:more_like"))
    // Find Your Mood present.
    precondition(keys.contains(HomeLayout.findYourMood))

    // Fixed moreLike key: hiding survives daily rotation.
    precondition(HomeLayout.isLocalRow("local:more_like"))
    precondition(HomeLayout.isLocalRow("local:on_repeat"))
    precondition(HomeLayout.isLocalRow("local:jump_back_in"))
    precondition(!HomeLayout.isLocalRow("shelf:something"))

    // Short feed: local rows still appear (appended at the end).
    let shortShelves = Array(shelves.prefix(1))
    let shortSections = HomeLayout.naturalSections(
        shelves: shortShelves, showsTopPicks: false, showsFindYourMood: true,
        localRows: localRows
    )
    let shortKeys = shortSections.map { $0.key }
    precondition(shortKeys.contains("local:on_repeat"))
    precondition(shortKeys.contains("local:jump_back_in"))
    precondition(shortKeys.contains("local:more_like"))

    print("PASS local rows spread, fixed keys, short-feed fallback")
}
verify()
SWIFT
} > build/home-layout-check.swift
xcrun swift build/home-layout-check.swift

echo "== All checks passed =="
