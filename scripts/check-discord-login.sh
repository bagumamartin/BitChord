#!/usr/bin/env bash
#
# The Discord login's navigation and capture rules, asked directly.
#
# A bug in a navigation delegate is invisible until somebody tries to sign in,
# and by then it looks like a broken account rather than a broken rule — so the
# rules are compiled from the app's own source and asked here, the same way
# scripts/check-signin.sh asks SignInNavigation. No web view, no window server
# session, no network, no human.
#
# The grep guards pin the enforcement points in the view's own source: the
# rules being correct is worth nothing while the delegate that must apply them
# is not applying them. A rename or re-type on either side fails here loudly
# rather than drifting silently.
set -uo pipefail

cd "$(dirname "$0")/.."
ROOT="$PWD"
HERE="$(cd "$(dirname "$0")" && pwd)"
CHECK_DIR="${TMPDIR:-/tmp}/bitchord-discord-login-check"

view="$ROOT/AppleApp/Sources/UI/DiscordLoginView.swift"

# The origin rule is enforced on main-frame navigations, not just declared.
grep -Fq 'DiscordLoginRules.isAllowedWebURL(navigationAction.request.url)' "$view" || exit 2
grep -Fq 'navigationAction.targetFrame?.isMainFrame == true' "$view" || exit 2
# The captured payload is shape-checked and origin-checked before it is kept.
grep -Fq 'DiscordLoginRules.isTokenShape(token)' "$view" || exit 2
grep -Fq 'DiscordLoginRules.isAllowedWebURL(webView.url)' "$view" || exit 2
# The login session is isolated in a non-persistent store…
grep -Fq 'configuration.websiteDataStore = .nonPersistent()' "$view" || exit 2
# …and the process-wide store's Discord leftovers are cleared on presentation.
grep -Fq 'DiscordWebSession.clear()' "$view" || exit 2

rm -rf "$CHECK_DIR"
mkdir -p "$CHECK_DIR"

fw="$ROOT/AppleApp/Frameworks/BitChordShared.xcframework/macos-arm64"
xcrun swiftc \
  -module-cache-path "$CHECK_DIR/modules" \
  -sdk "$(xcrun --show-sdk-path --sdk macosx)" \
  -target arm64-apple-macos15.0 \
  -swift-version 5 \
  -F "$fw" -framework BitChordShared \
  -Xlinker -rpath -Xlinker "$fw/BitChordShared.framework/Versions/A" \
  -o "$CHECK_DIR/check" \
  "$view" \
  "$ROOT/AppleApp/Sources/PlaybackSession/ProxyTransport.swift" \
  "$ROOT/AppleApp/Sources/PlaybackSession/DiscordGateway.swift" \
  "$HERE/discord-login-verify/main.swift" || exit 2

exec "$CHECK_DIR/check"
