#!/usr/bin/env bash
#
# The haptic-feedback switch, asked directly.
#
# A haptic that bypasses the switch is invisible in code review — it looks
# like every other feedback call — so the enforcement points are pinned here:
# the gate in Haptics.swift, the absence of direct generator calls anywhere
# else, and the Settings row that persists the preference.
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
cd "$repo"

failures=0
check() {
  if [ "$2" -eq 0 ]; then
    echo "  ok   $1"
  else
    echo "  FAIL $1"
    failures=$((failures + 1))
  fi
}

echo "haptics: every path respects the switch"

# The gate reads the persisted setting, not a hardcoded flag.
grep -Fq 'PlatformSettings.shared.getBoolean(key: "haptic_feedback_enabled", default: true)' \
  AppleApp/Sources/PlaybackSession/Haptics.swift
check "Haptics.isEnabled reads haptic_feedback_enabled from PlatformSettings" $?

# play() checks isEnabled before doing anything.
grep -Fq 'guard isEnabled, !reduceMotion else { return }' \
  AppleApp/Sources/PlaybackSession/Haptics.swift
check "Haptics.play guards on isEnabled" $?

# No direct feedback-generator calls remain outside Haptics.swift.
# Look for actual instantiation/call patterns, not just the class name in
# a comment. A generator call always has `(` after the class name.
direct=$(grep -rn "UIImpactFeedbackGenerator(\|UISelectionFeedbackGenerator(\|UINotificationFeedbackGenerator(\|\.sensoryFeedback(" \
  AppleApp/Sources --include="*.swift" | grep -v "Haptics.swift" | grep -v "^Binary" || true)
if [ -z "$direct" ]; then
  check "no direct feedback-generator calls outside Haptics.swift" 0
else
  echo "$direct"
  check "no direct feedback-generator calls outside Haptics.swift" 1
fi

# The Settings row exists and is iPhone-only.
grep -Fq 'rows.row("Haptic Feedback"' AppleApp/Sources/UI/Settings/SettingsView+Playback.swift
check "Settings row for Haptic Feedback exists" $?

grep -Fq 'UIDevice.current.userInterfaceIdiom == .phone' AppleApp/Sources/UI/Settings/SettingsView+Playback.swift
check "Haptic Feedback row is iPhone-only" $?

# The setting persists through PlatformSettings like its neighbours.
grep -Fq 'putBoolean(key: "haptic_feedback_enabled"' AppleApp/Sources/UI/Settings/SettingsPersistence.swift
check "haptic_feedback_enabled persists via PlatformSettings" $?

# The @State property is wired into the persist modifier.
grep -Fq 'hapticFeedback: $hapticFeedback' AppleApp/Sources/UI/Settings/SettingsView.swift
check "hapticFeedback binding wired into SettingsPlaybackPersist" $?

echo ""
if [ "$failures" -gt 0 ]; then
  echo "$failures checks FAILED"
  exit 1
fi
echo "all checks passed"
