#!/usr/bin/env bash
# Archive the Intel Mac app. It is a separate app from the Apple silicon one,
# because its shared Kotlin framework needs an older compiler: Kotlin 2.5 refuses
# to build for Intel Macs (settings.gradle.kts picks 2.4 for this build only).
#
# Usage: scripts/build-mac-intel.sh <archive-path> <derived-data> [--skip-prereqs] [SETTING=VALUE ...]
#
# --skip-prereqs reuses AppleApp/Frameworks-intel. Remaining arguments go to
# xcodebuild. AppleApp/BitChord.xcodeproj must already exist.
set -euo pipefail

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
[[ $# -ge 2 ]] || { sed -n '2,10p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
archive="$1"; derived="$2"; shift 2
skip_prereqs=0
[[ "${1:-}" == --skip-prereqs ]] && { skip_prereqs=1; shift; }
cd "$(dirname "$0")/.."
[[ -d AppleApp/BitChord.xcodeproj ]] || fail 'AppleApp/BitChord.xcodeproj is missing; generate it first'

if [[ "$skip_prereqs" -eq 0 ]]; then
  BITCHORD_MAC_INTEL=1 scripts/build-native-core.sh
  BITCHORD_MAC_INTEL=1 CONFIG=release scripts/build-shared-framework.sh
fi
intel=AppleApp/Frameworks-intel
regular=AppleApp/Frameworks
parked=AppleApp/Frameworks-parked
for name in NativeCoreFFI BitChordShared; do
  [[ -d "$intel/$name.xcframework/macos-x86_64" ]] || fail "$intel/$name.xcframework has no Intel slice"
done
[[ ! -e "$parked" ]] || fail "$parked exists: an earlier run was killed. Move it back to $regular first"

# The project names one Frameworks folder, so the Intel one stands in for it
# while this archive is built, and the regular one is put back however it ends.
restore() {
  [[ ! -e "$regular" || -e "$intel" ]] || mv "$regular" "$intel"
  [[ ! -e "$parked" ]] || mv "$parked" "$regular"
}
trap restore EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
[[ ! -e "$regular" ]] || mv "$regular" "$parked"
mv "$intel" "$regular"

xcodebuild \
  -project AppleApp/BitChord.xcodeproj \
  -scheme BitChord \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$archive" \
  -derivedDataPath "$derived" \
  archive \
  ARCHS=x86_64 \
  EXCLUDED_ARCHS=arm64 \
  ONLY_ACTIVE_ARCH=NO \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY= \
  "$@"
