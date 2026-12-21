#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
mkdir -p build
{
  sed '/import BitChordShared/d; /^private struct FeedPage/,$d' AppleApp/Sources/App/InnertubeHome.swift
  sed '/import BitChordShared/d; /^@MainActor/,$d' AppleApp/Sources/UI/Library/HomeLayout.swift
  echo 'struct Loader { enum Source { case home, explore }; let source = Source.home'
  sed -n '/    private func mergeProgressive/,/    private func supplementMixesIfNeeded/{ /    private func supplementMixesIfNeeded/!p; }' AppleApp/Sources/UI/FeedViews.swift
  sed -n '/^private extension Array where Element == FeedShelf/,/^}/p' AppleApp/Sources/UI/FeedViews.swift >build/home-overlap.swift
  cat <<'SWIFT'
    func verify() {
        let a = FeedShelf(title: "For you", items: [ShelfCard(title: "A", browseId: "a")])
        let b = FeedShelf(title: "For you", items: [ShelfCard(title: "B", browseId: "b")])
        let repeatA = FeedShelf(title: "More", items: a.items)
        let history = FeedShelf(title: "Recents", items: [ShelfCard(title: "Song", videoId: "v")])
        var rows: [FeedShelf] = []
        mergeProgressive([a], into: &rows)
        precondition(rows == [a])
        mergeProgressive([history, a, repeatA, b], into: &rows)
        precondition(rows == [history, a, b])
        let sections = HomeLayout.naturalSections(shelves: rows, showsTopPicks: false, showsFindYourMood: false)
        precondition(sections.count == 3 && sections[1].key == HomeLayout.shelfKey(title: a.title))
        precondition(sections[1].key != sections[2].key)
        print("PASS first shelf, progressive merge, Recents, overlapping items, duplicate titles and saved keys")
    }
}
Loader().verify()
SWIFT
  cat build/home-overlap.swift
} >build/home-check.swift
xcrun swift build/home-check.swift
