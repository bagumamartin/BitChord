#!/usr/bin/env bash
set -euo pipefail
cd "$(dirname "$0")/.."
release_history="AppleApp/Sources/UI/ReleaseHistory.swift"
audio_settings="AppleApp/Sources/UI/Settings/AudioSettingsPageView.swift"
audio_quality="AppleApp/Sources/UI/Settings/SettingsView+AudioQuality.swift"
settings="AppleApp/Sources/UI/Settings/SettingsView.swift"
persistence="AppleApp/Sources/UI/Settings/SettingsPersistence.swift"
resolver="AppleApp/Sources/App/InnertubeStreamResolver.swift"
if ! grep -Fq 'ReleaseNotesView(markdown: entry.notes)' "$release_history" ||
   ! grep -Fq 'if line.hasPrefix("![") { continue }' "$release_history" ||
   ! grep -Fq 'AttributedString(markdown: text, options: options)' "$release_history"; then
  echo "FAIL: release notes must render real Markdown entries and skip image lines" >&2
  exit 1
fi
echo "  ok  release notes render real Markdown entries without image lines"
if ! grep -Fq 'Picker(item.title, selection: preferences.$ytmCodecPreference)' "$audio_settings" ||
   ! grep -Fq 'Text("Auto").tag("AUTO")' "$audio_settings" ||
   ! grep -Fq 'Text("Opus").tag("OPUS")' "$audio_settings" ||
   ! grep -Fq 'Text("AAC").tag("AAC")' "$audio_settings" ||
   ! grep -Fq '@State var ytmCodecPreference = PlatformSettings.shared.getString(key: "ytm_codec_preference", default: "AUTO")' "$settings" ||
   ! grep -Fq 'ytmCodecPreference: $ytmCodecPreference,' "$settings" ||
   ! grep -Fq 'ytmCodecPreference: $ytmCodecPreference,' "$audio_quality" ||
   ! grep -Fq '@Binding var ytmCodecPreference: String' "$persistence" ||
   ! grep -Fq '.onChange(of: ytmCodecPreference) { _, value in AppSettings.shared.setYtmCodecPreference(value: value) }' "$persistence" ||
   ! grep -Fq 'case "OPUS": return .opus' "$resolver" ||
   ! grep -Fq 'case "AAC": return .aac' "$resolver" ||
   ! grep -Fq 'default: return .auto_' "$resolver" ||
   ! grep -Fq 'codecPreference: kotlinCodec,' "$resolver"; then
  echo "FAIL: YouTube Music codec choices must persist and reach stream resolution" >&2
  exit 1
fi
echo "  ok  YouTube Music codec choices persist and reach stream resolution"
scratch="$(mktemp -d "${TMPDIR:-/tmp}/bitchord-settings-audio.XXXXXX")"
trap 'rm -rf "$scratch"' EXIT
xcrun swiftc -module-cache-path "$scratch/modules" -parse-as-library \
  AppleApp/Sources/UI/Settings/AudioSettingsCatalog.swift \
  AppleApp/Sources/UI/ReleaseIdentity.swift scripts/settings-audio-verify/check.swift -o "$scratch/check"
"$scratch/check"
python3 scripts/release-verify/check.py
