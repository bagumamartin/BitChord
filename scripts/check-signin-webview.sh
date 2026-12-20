#!/usr/bin/env bash
# Actual WebKit capture/verification flow, using only synthetic HTML and cookies.
set -euo pipefail
repo="$(cd "$(dirname "$0")/.." && pwd)"
work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT

# YtMusicLoginView reads four members of the app shell's AuthController, which
# cannot join this standalone compile: the real class reaches the account
# store, Keychain and the party/playback infrastructure — most of the app. The
# harness compiles the stand-in in signin-webview-verify/AuthControllerStub.swift
# instead, pinned to the real declarations below (the same way check-auth.sh
# pins the shared credential's edges), so a rename or re-type on either side
# fails here loudly rather than drifting silently.
auth="$repo/AppleApp/Sources/App/AuthController.swift"
grep -Fq '@MainActor @Observable' "$auth" || exit 2
grep -Fq 'private(set) var sharedSessionOffer: SharedSessionCredential?' "$auth" || exit 2
grep -Fq 'var sessionUnavailableReason: String?' "$auth" || exit 2
grep -Fq 'func adoptSharedSessionOffer(onComplete: @escaping (Bool) -> Void)' "$auth" || exit 2
grep -Fq 'func dismissSharedSessionOffer()' "$auth" || exit 2

fw="$repo/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
xcrun swiftc -parse-as-library -module-cache-path "$work/modules" \
  -target arm64-apple-macos15.0 -swift-version 5 \
  -F "$fw" -framework BitChordShared \
  -Xlinker -rpath -Xlinker "$fw/BitChordShared.framework/Versions/A" \
  "$repo/AppleApp/Sources/UI/SignInNavigation.swift" \
  "$repo/AppleApp/Sources/UI/SignInUserAgent.swift" \
  "$repo/AppleApp/Sources/UI/SignInCapture.swift" \
  "$repo/AppleApp/Sources/UI/Theme.swift" \
  "$repo/AppleApp/Sources/App/SharedSessionCredential.swift" \
  "$repo/AppleApp/Sources/UI/YtMusicLoginView.swift" \
  "$repo/AppleApp/Sources/PlaybackSession/ProxyTransport.swift" "$repo/AppleApp/Sources/App/GuardedHTTP.swift" \
  "$repo/scripts/signin-webview-verify/AuthControllerStub.swift" \
  "$repo/scripts/signin-webview-verify/main.swift" -o "$work/check"
"$work/check"
