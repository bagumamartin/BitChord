import Foundation
import BitChordShared

/// The legacy backup codec and the preferences object every backup path
/// shares.
///
/// `prefsObject()` and `applyPrefs(_:)` are the two halves of the settings
/// side of a snapshot: the first is what `AppSettings.exportPrefsJson()`
/// reads (which never includes the secret keys — see `BackupSecrets`), plus
/// the `replay_genres` override the old export made because the switch's read
/// side lives in `PlatformSettings` while `AppSettings` keeps its own copy.
/// The second writes an object back through `importPrefsJson`, which ignores
/// keys it does not know and refuses the secret ones, and mirrors
/// `replay_genres` into `PlatformSettings` so the settings screen — whose
/// state reads from there — shows the restored value.
///
/// `importText(_:)` is the v1 path, kept so files the old Export Data row
/// wrote still restore: an envelope with `prefs` and `listening`, or a bare
/// preferences object. New snapshots are written and read by
/// `BackupSnapshotCodec`; this enum is what they and the v1 files share.
@MainActor
enum BitChordBackup {

    /// The preferences object a snapshot carries: `exportPrefsJson()`'s flat
    /// string map with `replay_genres` taken from the store the switch reads.
    static func prefsObject() -> [String: Any] {
        var prefs = (try? JSONSerialization.jsonObject(
            with: Data(AppSettings.shared.exportPrefsJson().utf8)
        )) as? [String: Any] ?? [:]
        let genres = PlatformSettings.shared.getBoolean(key: "replay_genres", default: true)
        prefs["replay_genres"] = genres ? "true" : "false"
        return prefs
    }

    /// Applies a preferences object, dropping secret keys first so even a
    /// hand-edited file cannot write one. Returns the keys that were dropped,
    /// for the report the restore shows.
    @discardableResult
    static func applyPrefs(_ obj: [String: Any]) -> [String] {
        let stripped = BackupSecrets.strip(obj)
        guard let data = try? JSONSerialization.data(withJSONObject: stripped.kept),
              let text = String(data: data, encoding: .utf8) else {
            return stripped.removed
        }
        AppSettings.shared.importPrefsJson(raw: text)
        // The switch's read side is PlatformSettings, so the restored value is
        // mirrored there as well; importPrefsJson only writes AppSettings' own
        // store.
        let flag = (stripped.kept["replay_genres"] as? String)
            ?? (stripped.kept["replay_genres"] as? Bool).map { $0 ? "true" : "false" }
        if let flag {
            PlatformSettings.shared.putBoolean(key: "replay_genres", value: flag == "true")
        }
        return stripped.removed
    }

    /// The v1 import: an envelope's `listening` and `prefs`, or a bare
    /// preferences object, exactly as the old Import Data row applied it.
    static func importText(_ raw: String) {
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            AppSettings.shared.importPrefsJson(raw: raw)
            return
        }
        if let listening = obj["listening"],
           let payload = try? JSONSerialization.data(withJSONObject: listening) {
            ListeningStore.shared.importJSON(payload)
        }
        if let prefs = obj["prefs"] as? [String: Any] {
            applyPrefs(prefs)
            return
        }
        AppSettings.shared.importPrefsJson(raw: raw)
    }
}
