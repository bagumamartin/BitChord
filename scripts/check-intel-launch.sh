#!/usr/bin/env bash
# Open a packaged Mac app on an Intel Mac and check that it stays open. Nothing
# else catches a missing symbol or an instruction the older processors lack: the
# release is built on Apple silicon, which cannot run this app.
#
# Usage: scripts/check-intel-launch.sh <dmg> [report-dir]
set -euo pipefail

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }
[[ $# -ge 1 ]] || { sed -n '2,6p' "$0" | sed 's/^# \{0,1\}//' >&2; exit 2; }
[[ "$(uname -m)" == x86_64 ]] || fail 'this check needs an Intel Mac'
dmg="$1"; report="${2:-build/intel-launch}"
mkdir -p "$report"
work="$(mktemp -d)"
cleanup() {
  pkill -f "$work/BitChord.app/Contents/MacOS/BitChord" 2>/dev/null || true
  hdiutil detach "$work/mount" -quiet 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT
mkdir "$work/mount"
hdiutil attach "$dmg" -readonly -nobrowse -mountpoint "$work/mount" >/dev/null
ditto "$work/mount/BitChord.app" "$work/BitChord.app"
xattr -dr com.apple.quarantine "$work/BitChord.app" 2>/dev/null || true
codesign --verify --deep --strict "$work/BitChord.app"

touch "$work/started"
open -n --stdout "$PWD/$report/stdout.txt" --stderr "$PWD/$report/stderr.txt" "$work/BitChord.app"
for second in $(seq 1 45); do
  sleep 1
  if pgrep -f "$work/BitChord.app/Contents/MacOS/BitChord" >/dev/null; then seen=1
  elif [[ -n "${seen:-}" || "$second" -gt 20 ]]; then
    sleep 10 # the crash report is written after the process has gone
    find ~/Library/Logs/DiagnosticReports -name 'BitChord*' -newer "$work/started" -exec cp {} "$report/" \; 2>/dev/null || true
    tail -20 "$report/stderr.txt" >&2 || true
    fail "BitChord was not running after $second s; see $report"
  fi
done
screencapture -x "$report/screen.png" 2>/dev/null || true
echo "PASS BitChord stayed open for 45 s on macOS $(sw_vers -productVersion), $(sysctl -n machdep.cpu.brand_string)"
