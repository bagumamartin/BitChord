import Foundation

/// The snapshot file format, its validation and the preview drawn from it.
///
/// A snapshot is one device's settings and listening history as a single JSON
/// file the listener owns, written through the system's document providers —
/// iCloud Drive, Google Drive (when its app is installed), a USB stick, any
/// folder. It is the Apple-port answer to upstream `Backup.kt` (the file) and
/// `ReplaySync.kt`'s `DeviceManifest` (the device record inside it): where
/// upstream keeps per-device partitions in Google Drive proper, here the
/// "Drive" is whatever folder the listener picks in the document picker, and
/// each file carries the device record upstream keeps beside the months.
///
/// Two shapes are read:
///
/// - **v2, `device-snapshot`** — what this build writes: an envelope with the
///   device record, the flat preferences object and the listening envelope.
/// - **v1, legacy** — what the old Export Data row wrote (and bare preference
///   objects with no envelope at all), still restorable so files already
///   saved keep working.
///
/// Everything is validated before anything is applied, and a file from a
/// newer schema is refused whole rather than partially read — a half-applied
/// import leaves settings from two devices mixed together with nothing to say
/// which came from where.

/// Keys that must never leave the device in a snapshot, and must never be
/// written back by one.
///
/// This restates `AppSettings.SECRET_KEYS` from the shared module (private
/// there, so the list is mirrored here) plus `install_id`, which `InstallId`
/// keeps out of every export so two machines never claim one identity, plus
/// `proxy_password`, which the Kotlin `SECRET_KEYS` includes as
/// `KEY_PROXY_PASSWORD`. The credentials themselves live in the Keychain
/// behind `PlatformSettings.getSecret` and the backup code never reads them,
/// so they cannot enter a file by accident; the denylist is the second lock,
/// and the reason a hand-edited file cannot inject one either. Upstream
/// states the same rule in `backup_rules.xml`.
///
/// # URL-embedded credentials
///
/// `webdav_url` is exported (the share's address, not its password — see
/// `AppSettings.exportPrefsJson`), but `WebDavConfig.normalizeUrl` does not
/// strip userinfo: a listener who pastes `https://sam:pw@host` gets the
/// credential stored inside the URL string itself. `strip()` therefore also
/// sanitizes any string value that parses as a URL with a userinfo component,
/// replacing `user:pass@host` with `host`. This catches `webdav_url`,
/// `resonance_server`, `listen_together_server`, and any future URL-valued
/// setting, without needing to know which keys are URLs.
enum BackupSecrets {
    static let keys: Set<String> = [
        "discord_token", "lastfm_session", "lastfm_secret", "lastfm_api_key",
        "listenbrainz_token", "resonance_api_key", "spotify_spdc_token", "paxsenix_api_key", "spicylyrics_api_key",
        "webdav_password", "proxy_password", "install_id",
    ]

    /// Splits a preferences object into what may be written or applied and the
    /// secret keys that were dropped, so the preview can report them. String
    /// values that are URLs with embedded credentials (`user:pass@host`) have
    /// the userinfo stripped.
    static func strip(_ prefs: [String: Any]) -> (kept: [String: Any], removed: [String]) {
        var kept = prefs
        var removed: [String] = []
        for key in keys where kept[key] != nil {
            kept.removeValue(forKey: key)
            removed.append(key)
        }
        // Sanitize URL-embedded credentials in the surviving values.
        for (key, value) in kept {
            if let string = value as? String, let sanitized = sanitizeURL(string), sanitized != string {
                kept[key] = sanitized
            }
        }
        return (kept, removed.sorted())
    }

    /// Strips the userinfo component from a URL string. Returns the original
    /// string when it is not a URL or has no userinfo. `https://sam:pw@host/path`
    /// becomes `https://host/path`.
    static func sanitizeURL(_ string: String) -> String? {
        guard let components = URLComponents(string: string),
              components.user != nil || components.password != nil,
              components.host != nil
        else { return nil }
        var sanitized = components
        sanitized.user = nil
        sanitized.password = nil
        return sanitized.string ?? string
    }
}

/// The device record inside a snapshot — upstream `DeviceManifest`, minus the
/// parts that only a sync service can use. Provenance for the preview and the
/// folder listing: which device wrote this file, when, with which build, and
/// which months it held. A restore never adopts this identity (see
/// `BackupStore`), so it is metadata, not a claim.
struct BackupDevice: Codable {
    var deviceId: String = ""
    var name: String = ""
    /// Milliseconds since epoch, upstream's `updatedAt` unit.
    var updatedAt: Double = 0
    var versionName: String = ""
    /// Month keys (`yyyy-MM`) the file's listening covers.
    var months: [String] = []
}

/// The listening sub-object as `ListeningStore.exportJSON()` writes it.
struct BackupListening: Codable {
    var version: Int = 2
    var months: [ListeningStore.StoredBucket] = []
}

/// What a parsed file turned out to contain, for the preview sheet and the
/// folder listing. Nothing here is applied; `BackupStore.restore` does that.
struct BackupPreview {
    var deviceName: String = String(localized: "Unknown device")
    var deviceId: String?
    var exportedAt: Date?
    var exportedAtText: String?
    var sourceVersion: String = ""
    var schemaVersion: Int = 1
    var isLegacy: Bool = false
    var settingsCount: Int = 0
    /// Secret keys found in the file and dropped before anything is applied.
    var ignoredSecretKeys: [String] = []
    var monthCount: Int?
    var firstMonth: String?
    var lastMonth: String?
    var totalListeningMs: Double?
    var fileSizeBytes: Int?
    /// Set when the file must not be restored at all; the sheet disables the
    /// button and says why rather than failing halfway.
    var refusal: String?
    var warnings: [String] = []
}

/// A file that parsed and validated, ready to preview or restore.
struct ParsedBackup {
    enum Kind {
        /// A v2 device snapshot; `prefs` and `listeningData` are applied.
        case snapshot
        /// A v1 envelope or a bare preferences object; the raw text goes
        /// through the legacy import path.
        case legacy
    }

    var kind: Kind
    var rawText: String
    /// The preferences object, secrets still in — stripping happens at apply
    /// time and is reported by the preview.
    var prefs: [String: Any]
    /// The listening sub-object re-serialized, for `ListeningStore.importJSON`.
    var listeningData: Data?
    /// The decoded months, when the listening could be read at all.
    var months: [ListeningStore.StoredBucket]
    /// The imported baselines this snapshot carried — the sources this device
    /// restored from, with their exact months and nested baselines. Empty for
    /// files written before baselines existed.
    var imported: [String: ImportedEntry]
    var preview: BackupPreview
}

enum BackupError: LocalizedError {
    case unreadable
    case foreignApp

    var errorDescription: String? {
        switch self {
        case .unreadable: String(localized: "That file is not a BitChord backup.")
        case .foreignApp: String(localized: "That backup is from another app.")
        }
    }
}

enum BackupSnapshotCodec {
    static let appTag = "bitchord"
    static let kindTag = "device-snapshot"
    /// Bump when the shape stops being readable by an older build. A file from
    /// a newer schema is refused rather than partially read; an older one is
    /// read as-is.
    static let schemaVersion = 2

    /// Parses and validates a file. Throws only when the file is not a
    /// BitChord backup at all; a newer-schema or half-readable file comes back
    /// as a `ParsedBackup` whose preview carries the refusal, so the listing
    /// can still show it and the sheet can say why it cannot be restored.
    static func parse(data: Data, fileSize: Int? = nil) throws -> ParsedBackup {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawText = String(data: data, encoding: .utf8) else {
            throw BackupError.unreadable
        }
        // No envelope at all: the legacy import accepted a bare preferences
        // object, so the preview has to say what it is rather than refuse it.
        guard let app = obj["app"] as? String else {
            return legacy(rawText: rawText, obj: obj, fileSize: fileSize, bare: true)
        }
        guard app == appTag else { throw BackupError.foreignApp }
        let version = obj["version"] as? Int ?? 1
        if version > schemaVersion {
            var preview = basePreview(obj: obj, version: version, fileSize: fileSize)
            preview.refusal = String(localized: "That snapshot was written by a newer version of BitChord.")
            return ParsedBackup(
                kind: .snapshot, rawText: rawText, prefs: [:],
                listeningData: nil, months: [], imported: [:], preview: preview
            )
        }
        if version >= 2 {
            return snapshot(rawText: rawText, obj: obj, version: version, fileSize: fileSize)
        }
        return legacy(rawText: rawText, obj: obj, fileSize: fileSize, bare: false)
    }

    // MARK: - v2 snapshot

    private static func snapshot(rawText: String, obj: [String: Any], version: Int, fileSize: Int?) -> ParsedBackup {
        var preview = basePreview(obj: obj, version: version, fileSize: fileSize)
        var warnings: [String] = []

        let device = (obj["device"] as? [String: Any]).flatMap(decodeDevice)
        if obj["device"] != nil && device == nil {
            warnings.append(String(localized: "The device record in this file could not be read."))
        }
        if let kind = obj["kind"] as? String, kind != kindTag {
            warnings.append(String(localized: "This file is not marked as a device snapshot."))
        }
        if let device {
            preview.deviceName = device.name.isEmpty ? String(localized: "Unknown device") : device.name
            preview.deviceId = device.deviceId
            if preview.sourceVersion.isEmpty { preview.sourceVersion = device.versionName }
        }

        let prefs = obj["prefs"] as? [String: Any] ?? [:]
        if obj["prefs"] != nil && !(obj["prefs"] is [String: Any]) {
            preview.refusal = String(localized: "The settings in this file could not be read.")
        }
        let stripped = BackupSecrets.strip(prefs)
        preview.settingsCount = stripped.kept.count
        preview.ignoredSecretKeys = stripped.removed

        var months: [ListeningStore.StoredBucket] = []
        var listeningData: Data?
        if let listeningObj = obj["listening"] {
            guard let data = try? JSONSerialization.data(withJSONObject: listeningObj),
                  let decoded = decodeMonths(from: listeningObj) else {
                preview.refusal = String(localized: "The listening history in this file could not be read.")
                preview.warnings = warnings
                return ParsedBackup(
                    kind: .snapshot, rawText: rawText, prefs: prefs,
                    listeningData: nil, months: [], imported: [:], preview: preview
                )
            }
            listeningData = data
            months = decoded
            fillListening(&preview, months: decoded)
        }
        let imported = decodeImported(from: obj)
        preview.warnings = warnings
        return ParsedBackup(
            kind: .snapshot, rawText: rawText, prefs: prefs,
            listeningData: listeningData, months: months, imported: imported, preview: preview
        )
    }

    // MARK: - v1 legacy

    private static func legacy(rawText: String, obj: [String: Any], fileSize: Int?, bare: Bool) -> ParsedBackup {
        let prefs = bare ? obj : (obj["prefs"] as? [String: Any] ?? [:])
        let stripped = BackupSecrets.strip(prefs)
        var preview = basePreview(obj: obj, version: obj["version"] as? Int ?? 1, fileSize: fileSize)
        preview.isLegacy = true
        preview.deviceName = bare ? String(localized: "Bare settings file") : String(localized: "Legacy backup")
        preview.settingsCount = stripped.kept.count
        preview.ignoredSecretKeys = stripped.removed
        var months: [ListeningStore.StoredBucket] = []
        if !bare, let listeningObj = obj["listening"] {
            if let decoded = decodeMonths(from: listeningObj) {
                months = decoded
                fillListening(&preview, months: decoded)
            } else {
                preview.warnings.append(String(localized: "The listening history in this file is in an old shape; it is restored through the legacy path."))
            }
        }
        if bare {
            preview.warnings.append(String(localized: "This file has no BitChord envelope; only settings can be restored from it."))
        }
        return ParsedBackup(
            kind: .legacy, rawText: rawText, prefs: prefs,
            listeningData: nil, months: months, imported: [:], preview: preview
        )
    }

    // MARK: - Shared pieces

    private static func basePreview(obj: [String: Any], version: Int, fileSize: Int?) -> BackupPreview {
        var preview = BackupPreview()
        preview.schemaVersion = version
        preview.fileSizeBytes = fileSize
        if let exportedAt = obj["exportedAt"] as? String {
            preview.exportedAtText = exportedAt
            preview.exportedAt = Self.iso8601.date(from: exportedAt)
        }
        if let device = (obj["device"] as? [String: Any]).flatMap(decodeDevice),
           preview.sourceVersion.isEmpty {
            preview.sourceVersion = device.versionName
        }
        return preview
    }

    /// Fills the listening counts of a preview from decoded months.
    private static func fillListening(_ preview: inout BackupPreview, months: [ListeningStore.StoredBucket]) {
        preview.monthCount = months.count
        let keys = months.map(\.month).sorted()
        preview.firstMonth = keys.first
        preview.lastMonth = keys.last
        preview.totalListeningMs = months.reduce(0.0) { total, month in
            total + month.tracks.reduce(0.0) { $0 + $1.ms }
        }
    }

    /// The months inside a listening sub-object, in any of the shapes
    /// `ListeningStore.importJSON` accepts. A bare v1 bucket (no `months` key)
    /// is not decoded here — the legacy path handles it at apply time.
    static func decodeMonths(from obj: Any) -> [ListeningStore.StoredBucket]? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        if let dict = obj as? [String: Any], dict["months"] != nil,
           let envelope = try? JSONDecoder().decode(BackupListening.self, from: data) {
            return envelope.months
        }
        if obj is [Any], let months = try? JSONDecoder().decode([ListeningStore.StoredBucket].self, from: data) {
            return months
        }
        return nil
    }

    private static func decodeDevice(_ obj: [String: Any]) -> BackupDevice? {
        guard let data = try? JSONSerialization.data(withJSONObject: obj) else { return nil }
        return try? JSONDecoder().decode(BackupDevice.self, from: data)
    }

    /// Decodes the `imported` baselines map from a snapshot object. Returns
    /// an empty map for files written before baselines existed or when the
    /// field is malformed — a missing baseline means the merge may
    /// double-count, but a crash on a hand-edited file is worse.
    static func decodeImported(from obj: [String: Any]) -> [String: ImportedEntry] {
        guard let importedObj = obj["imported"],
              let data = try? JSONSerialization.data(withJSONObject: importedObj),
              let decoded = try? JSONDecoder().decode([String: ImportedEntry].self, from: data)
        else { return [:] }
        return decoded
    }

    static let iso8601: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter
    }()

    // MARK: - Display text

    static func dateText(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }

    static func durationText(_ ms: Double) -> String {
        let hours = ms / 3_600_000
        if hours >= 1 {
            return String(format: "%.1f hours", hours)
        }
        return String(format: "%.0f minutes", ms / 60_000)
    }

    static func sizeText(_ bytes: Int?) -> String? {
        guard let bytes else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
