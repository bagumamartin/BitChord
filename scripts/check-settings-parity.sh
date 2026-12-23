#!/bin/bash
set -euo pipefail

repo="$(cd "$(dirname "$0")/.." && pwd)"
require() {
  local file="$1" pattern="$2"
  if ! grep -Fq "$pattern" "$repo/$file"; then
    echo "missing settings parity contract: $file: $pattern" >&2
    exit 1
  fi
}

require AppleApp/Sources/UI/Settings/SettingsView+Playback.swift 'rows.row("Blend Length"'
require AppleApp/Sources/UI/Settings/SettingsView+Playback.swift 'controller.setAutomixPhraseBars($0)'
require AppleApp/Sources/UI/Settings/SettingsView+Playback.swift 'Text("Automatic").tag(0)'
require AppleApp/Sources/UI/Settings/SettingsView+Playback.swift 'Text("8 Bars").tag(8)'
require AppleApp/Sources/UI/Settings/SettingsView+Playback.swift 'Text("16 Bars").tag(16)'
require AppleApp/Sources/App/SettingsDeepLink.swift 'url.host?.lowercased() == "settings"'
require AppleApp/Sources/App/SettingsDeepLink.swift '?? SettingsView.SettingsSection.account.rawValue'
require AppleApp/Sources/App/SettingsDeepLink.swift 'openSettings()'
require AppleApp/Sources/UI/Settings/SettingsView.swift 'controller.updateLoudnessMode(controller.loudnessMode)'
require AppleApp/Sources/UI/Settings/SettingsView.swift 'navigationDestination(item: $openSection)'
require AppleApp/Sources/UI/Settings/SettingsView.swift 'SettingsSplitView('
require AppleApp/Sources/UI/Settings/SettingsSplitView.swift 'NavigationSplitView'
require AppleApp/Sources/UI/Settings/SettingsView+AudioQuality.swift 'rows.row("Loudness Normalization"'
require AppleApp/Sources/UI/Settings/SettingsView+AudioQuality.swift 'Text("By Track").tag("TRACK")'
require AppleApp/Sources/UI/Settings/SettingsView+AudioQuality.swift 'Text("By Album").tag("ALBUM")'
require AppleApp/Sources/UI/Settings/SettingsView+AudioQuality.swift 'Normalize on Built-In Speaker'
require AppleApp/Sources/UI/Settings/SettingsView+Playback.swift 'rows.row("Show Queue History"'
require AppleApp/Sources/UI/Settings/SettingsView+Playback.swift 'rows.row("When the Window Closes"'
require AppleApp/Sources/UI/Settings/SettingsView+Appearance.swift 'rows.row("Status Bar"'
require AppleApp/Sources/UI/SourcesView.swift 'Length Tolerance'
require AppleApp/Sources/UI/Settings/SettingsPersistence.swift 'value ? loudnessModeSelection : "OFF"'
require AppleApp/Sources/UI/Settings/SettingsView+Storage.swift 'rows.row("Show Cached Songs in Library"'
require AppleApp/Sources/UI/Settings/SettingsView+Appearance.swift 'rows.row("Artist Signatures"'
require AppleApp/Sources/UI/Settings/SettingsView+Appearance.swift 'AppSettings.shared.setArtistSignaturesEnabled(value: value)'
require AppleApp/Sources/UI/Settings/SettingsView+Appearance.swift 'AppSettings.shared.setArtistSignaturesWikimediaUrl(value: value)'
require AppleApp/Sources/UI/NowPlaying/NowPlayingView.swift '.statusBarHidden(hideStatusBarInPlayer)'
require AppleApp/Sources/UI/NowPlaying/UpNextPane.swift 'Text("Previously Played")'
require shared/src/commonMain/kotlin/com/music/bitchord/data/settings/AppSettings.kt 'fun setUpgradeLengthSlackSeconds(value: Int)'
require shared/src/commonMain/kotlin/com/music/bitchord/data/settings/AppSettings.kt 'KEY_UPGRADE_LENGTH_SLACK_SECONDS'
require shared/src/commonTest/kotlin/com/music/bitchord/data/settings/UpgradeLengthSlackTest.kt 'slack is bounded persisted and included in settings backup'
require shared/src/commonTest/kotlin/com/music/bitchord/data/settings/UpgradeLengthSlackTest.kt 'artist signature preferences persist and restore'
require AppleApp/Sources/UI/SearchView.swift 'typeaheadMaxResults = 15'
require AppleApp/Sources/UI/SearchView.swift 'TYPEAHEAD_MAX_RESULTS'
require AppleApp/Sources/UI/SearchView.swift 'typeaheadHits.prefix(Self.typeaheadMaxResults)'

echo "settings parity source contracts passed"
