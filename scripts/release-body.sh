#!/usr/bin/env bash
# Print the text of a GitHub release: the release notes, with a list of which
# file is for which device ahead of the first heading. The app shows this text
# too and draws no tables, so it is a list.
#
# Usage: scripts/release-body.sh <tag> <release-notes.md> <folder with the installers>
set -euo pipefail

fail() { printf 'Error: %s\n' "$*" >&2; exit 1; }
[[ $# -eq 3 ]] || { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
tag="$1"; notes="$2"; folder="$3"
[[ -f "$notes" ]] || fail "no release notes at $notes"
version="${tag#nightly-}"; version="${version#v}"
base="https://github.com/${GITHUB_REPOSITORY:-bagumamartin/BitChord}/releases/download/$tag"

link() {
  local files=("$folder"/BitChord-"$version"-build*-"$1")
  [[ ${#files[@]} -eq 1 && -f "${files[0]}" ]] || fail "expected exactly one $1 for $version in $folder"
  local name; name="$(basename "${files[0]}")"
  printf '[%s](%s/%s)' "$name" "$base" "$name"
}
arm="$(link mac-arm64.dmg)"; intel="$(link mac-intel.dmg)"; ios="$(link ios-unsigned.ipa)"
page=https://bagumamartin.github.io/BitChord/
[[ "$tag" != nightly-* ]] || page+=nightly/

guide="## Which file do I need?

- **Mac with an Apple chip (M1 or later):** $arm
- **Mac with an Intel processor:** $intel
- **iPhone or iPad:** [open the install page]($page) on it, or download $ios. It needs a signing app; the steps are below.

Not sure which Mac you have? Choose **About This Mac** in the Apple menu. It names either an Apple chip or an Intel processor.
"
line="$(grep -n -m1 '^## ' "$notes" | cut -d: -f1 || true)"
[[ -n "$line" ]] || fail "$notes has no heading to put the download list before"
head -n "$((line - 1))" "$notes"
printf '%s\n' "$guide"
tail -n "+$line" "$notes"
