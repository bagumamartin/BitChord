#!/usr/bin/env bash
# Build one Apple release from a clean checkout: the unsigned IPA, the ad-hoc
# signed Mac DMGs (Apple silicon and Intel) with their dSYMs, and release.json / SHA256.txt / INSTALL.md.
# The same script runs on a developer Mac and on the GitHub release workflow.
# It never uploads anything; publishing is a separate, explicit step.
#
# Usage: scripts/release-apple.sh <version> [--nightly] [--output-dir DIR] [--skip-prereqs] [--part apple|intel|finish]
#
# --part does one piece of the release, so that GitHub can build the Intel app
# on a second machine at the same time: apple makes the IPA and the Apple
# silicon DMG, intel makes the Intel DMG, and finish writes the manifest once
# all three are in the output folder. Without it, everything is done in turn.
#
# --skip-prereqs reuses the native core, shared framework and Xcode project
# already generated in this checkout instead of rebuilding them.
#
# --nightly stamps the built apps as belonging to the Nightly channel: they
# then follow the nightly appcast and the repository's nightly prereleases by
# default. The artifacts themselves are identical either way.
set -euo pipefail

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
[[ $# -ge 1 ]] || { sed -n '2,12p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
version="$1"; shift
[[ "$version" =~ ^[0-9]+\.[0-9]+\.[0-9]+$ ]] || fail 'version must look like 1.0.0'
repo_root="$(cd "$(dirname "$0")/.." && pwd)"
output_dir="$repo_root/build/release"
skip_prereqs=0
nightly=0
part=all
while [[ $# -gt 0 ]]; do
  case "$1" in
    --output-dir) [[ $# -ge 2 ]] || fail '--output-dir needs a path'; output_dir="$2"; shift 2 ;;
    --skip-prereqs) skip_prereqs=1; shift ;;
    --nightly) nightly=1; shift ;;
    --part) [[ $# -ge 2 ]] || fail '--part needs apple, intel or finish'; part="$2"; shift 2 ;;
    *) fail "Unknown option: $1" ;;
  esac
done
case "$part" in all|apple|intel|finish) ;; *) fail "Unknown part: $part" ;; esac
channel=stable
[[ "$nightly" -eq 1 ]] && channel=nightly

cd "$repo_root"
spec_version="$(sed -n 's/^ *MARKETING_VERSION: "\(.*\)"$/\1/p' AppleApp/project.yml | head -1)"
spec_build="$(sed -n 's/^ *CURRENT_PROJECT_VERSION: "\(.*\)"$/\1/p' AppleApp/project.yml | head -1)"
[[ "$spec_version" == "$version" ]] || fail "AppleApp/project.yml says $spec_version, not $version"
[[ "$spec_build" =~ ^[0-9]+$ ]] || fail 'AppleApp/project.yml has no numeric CURRENT_PROJECT_VERSION'
if ! git diff --quiet HEAD -- || [[ -n "$(git ls-files --others --exclude-standard)" ]]; then
  fail 'the working tree has uncommitted changes; a release is built from a clean commit'
fi
revision="$(git rev-parse --short=12 HEAD)"
printf 'Building BitChord %s (build %s) at %s\n' "$version" "$spec_build" "$revision"

if [[ "$skip_prereqs" -eq 0 && "$part" != finish ]]; then
  if [[ "$part" == intel ]]; then
    # The project lists the generated Swift bindings, so they come first.
    BITCHORD_MAC_INTEL=1 scripts/build-native-core.sh
    BITCHORD_MAC_INTEL=1 CONFIG=release scripts/build-shared-framework.sh
  else
    # Device slices only: a release never runs in the Simulator.
    NATIVE_TARGETS="aarch64-apple-darwin aarch64-apple-ios" scripts/build-native-core.sh
    CONFIG=release scripts/build-shared-framework.sh
  fi
  (cd AppleApp && xcodegen generate --spec project.yml)
fi
[[ "$part" == finish || -d AppleApp/BitChord.xcodeproj ]] || fail 'AppleApp/BitChord.xcodeproj is missing; run without --skip-prereqs'

mkdir -p "$output_dir"
output_dir="$(cd "$output_dir" && pwd)"
work="$repo_root/build/release-work"
rm -rf "$work"
mkdir -p "$work"
archive="$work/BitChord-mac.xcarchive"
export_dir="$work/mac-export"

if [[ "$part" == all || "$part" == apple ]]; then
BITCHORD_BUILD_REVISION="$revision" BITCHORD_UPDATE_CHANNEL="$channel" scripts/package-ios-ipa.sh "$version" --output-dir "$output_dir" --overwrite

xcodebuild \
  -project AppleApp/BitChord.xcodeproj \
  -scheme BitChord \
  -configuration Release \
  -destination 'generic/platform=macOS' \
  -archivePath "$archive" \
  -derivedDataPath "$work/DerivedData-mac" \
  archive \
  BITCHORD_BUILD_REVISION="$revision" \
  BITCHORD_UPDATE_CHANNEL="$channel" \
  CODE_SIGNING_ALLOWED=NO \
  CODE_SIGNING_REQUIRED=NO \
  CODE_SIGN_IDENTITY=
mkdir -p "$export_dir"
ditto "$archive/Products/Applications/BitChord.app" "$export_dir/BitChord.app"
ditto "$archive/dSYMs" "$export_dir/dSYMs"
scripts/package-mac-dmg.sh "$version" "$export_dir" --output-dir "$output_dir" --overwrite
rm -rf "$archive" "$export_dir" "$work/DerivedData-mac"

fi

if [[ "$part" == all || "$part" == intel ]]; then
intel_args=()
[[ "$skip_prereqs" -eq 0 && "$part" == all ]] || intel_args=(--skip-prereqs)
scripts/build-mac-intel.sh "$archive" "$work/DerivedData-mac-intel" ${intel_args[@]+"${intel_args[@]}"} \
  BITCHORD_BUILD_REVISION="$revision" BITCHORD_UPDATE_CHANNEL="$channel"
mkdir -p "$export_dir"
ditto "$archive/Products/Applications/BitChord.app" "$export_dir/BitChord.app"
ditto "$archive/dSYMs" "$export_dir/dSYMs"
scripts/package-mac-dmg.sh "$version" "$export_dir" --output-dir "$output_dir" --overwrite

fi

if [[ "$part" == apple || "$part" == intel ]]; then
  rm -rf "$work"
  printf '\nBuilt the %s part in %s\n' "$part" "$output_dir"
  exit 0
fi

ipa="$output_dir/BitChord-$version-build$spec_build-ios-unsigned.ipa"
dmg="$output_dir/BitChord-$version-build$spec_build-mac-arm64.dmg"
intel_dmg="$output_dir/BitChord-$version-build$spec_build-mac-intel.dmg"
[[ -f "$ipa" ]] || fail "expected IPA not found: $ipa"
[[ -f "$dmg" ]] || fail "expected DMG not found: $dmg"
[[ -f "$intel_dmg" ]] || fail "expected Intel DMG not found: $intel_dmg"
python3 scripts/prepare-apple-release.py --ipa "$ipa" --dmg "$dmg" --intel-dmg "$intel_dmg" --output-dir "$output_dir"

rm -rf "$work"
printf '\nRelease files in %s:\n' "$output_dir"
for f in "$ipa" "$dmg" "$intel_dmg" "$output_dir/release.json" "$output_dir/SHA256.txt" "$output_dir/INSTALL.md"; do
  printf '  %s\n' "$(basename "$f")"
done
