#!/bin/bash
# Live smoke check using the production Swift decoder and Kotlin browse bridge.
set -euo pipefail
cd "$(dirname "$0")/.."
fw="$PWD/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
out="$PWD/build/home-collections"
mkdir -p "$out"
sed -n '1,/static let shared = InnertubeFeed()/p; /    func collection(/,/^    }/p; /    private func fetch(/,/^private final class MoodCallbackAdapter/{ /MoodCallbackAdapter/!p; }' AppleApp/Sources/App/InnertubeHome.swift >"$out/Feed.swift"
cat >"$out/main.swift" <<'SWIFT'
import Foundation
for kind in ["albums", "videos"] {
    let page = try await InnertubeFeed.shared.collection(
        browseId: "FEmusic_new_releases_" + kind, params: nil, token: nil)
    let cards = page.shelves.flatMap(\.items)
    let targets = cards.filter { kind == "albums" ? $0.browseId != nil : $0.videoId != nil }
    print(kind, cards.count, "cards,", targets.count, "destinations,", cards.filter { $0.isVideo == true }.count, "video flags")
    guard !targets.isEmpty, Set(cards.map(\.id)).count == cards.count else { exit(1) }
}
SWIFT
xcrun swiftc -F "$fw" -framework BitChordShared -Xlinker -rpath -Xlinker "$fw" \
    "$out/Feed.swift" "$out/main.swift" -o "$out/check"
"$out/check"
