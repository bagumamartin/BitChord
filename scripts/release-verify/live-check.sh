#!/bin/bash
# Exercise the app's actual network path, including the redirect-refusing delegate.
set -euo pipefail
cd "$(dirname "$0")/../.."
fw="$PWD/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
out="$PWD/build/release-check"
mkdir -p "$out"
for platform in macos ios; do
sed -e '/^struct UpdateSheet:/,$d' -e "s/let platform = \"macos\"/let platform = \"$platform\"/" AppleApp/Sources/UI/UpdateChecker.swift >"$out/Checker.swift"
cat >"$out/main.swift" <<'SWIFT'
import Foundation
let checker = UpdateChecker.shared
await checker.pollOnce()
guard let release = checker.latest, let file = release.download, let artifact = release.artifact,
      artifact.name == file.name, release.identity.build != nil else {
    fatalError(checker.problem ?? "Missing published manifest or installer")
}
print(release.identity.label, file.name, artifact.sha256)
SWIFT
xcrun swiftc -F "$fw" -framework BitChordShared -Xlinker -rpath -Xlinker "$fw" \
    AppleApp/Sources/PlaybackSession/ProxyTransport.swift AppleApp/Sources/UI/ReleaseIdentity.swift \
    "$out/Checker.swift" "$out/main.swift" -o "$out/check"
"$out/check"
done
