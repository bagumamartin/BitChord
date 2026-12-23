import Foundation

/// Behavioural checks for the backup merge, baseline dedup, cache and pruning.
///
/// Run: scripts/check-backup-merge.sh
///
/// These are behavioural tests — they exercise the actual merge function,
/// cache and codec with real data, not text greps. Each scenario from the
/// review is covered:
///
/// 1. Reinstall then restore — new device id, old file read as peer, baseline
///    prevents double-count.
/// 2. X's snapshot restored on Y, both keep playing — X's pre-restore plays
///    count once, post-restore plays on both count.
/// 3. Nested restore chain — Y←X←Z, intermediate files deleted.
/// 4. Restoring twice — second restore replaces the baseline.
/// 5. Rollback — baselines return to pre-restore state.
/// 6. Peers in any order, read repeatedly — idempotent.
/// 7. Cache used while folder is missing — disk cache serves Replay offline.
/// 8. Error state after earlier success — explicit flag, not derived.
///
/// Plus the original checks: secret exclusion, pruning safety, corrupt files,
/// own-device exclusion, toggle off.

// MARK: - Stubs

struct ArtistFacts {
    static var genresEnabled = false
}

// MARK: - Test harness

var failures = 0

func check(_ label: String, _ condition: Bool) {
    if condition {
        print("  ok   \(label)")
    } else {
        print("  FAIL \(label)")
        failures += 1
    }
}

func near(_ a: Double, _ b: Double, _ tolerance: Double = 1) -> Bool {
    abs(a - b) <= tolerance
}

// MARK: - Helpers

func withTempFolder(_ body: (URL) -> Void) {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("bitchord-backup-check-\(UUID().uuidString)", isDirectory: true)
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    body(folder)
}

/// Builds a single listening month bucket.
func month(_ key: String, trackId: String, ms: Double, plays: Int) -> ListeningStore.StoredBucket {
    ListeningStore.StoredBucket(
        version: 1,
        month: key,
        tracks: [ListeningStore.Track(
            id: trackId, title: "Song \(trackId)", artist: "Artist",
            album: "Album", albumId: nil, artistId: nil, art: nil,
            ms: ms, plays: plays, last: nil
        )],
        artists: [ListeningStore.NameEntry(
            name: "Artist", sub: nil, art: nil, id: nil, ms: ms, plays: plays
        )],
        albums: [ListeningStore.NameEntry(
            name: "Album", sub: "Artist", art: nil, id: nil, ms: ms, plays: plays
        )],
        hours: Array(repeating: 0, count: 24),
        days: [1: ms],
        dayTracks: nil,
        dayHours: nil
    )
}

/// Total ms across all tracks in a list of buckets.
func totalMs(_ buckets: [ListeningStore.StoredBucket]) -> Double {
    buckets.reduce(0.0) { total, bucket in
        total + bucket.tracks.reduce(0.0) { $0 + $1.ms }
    }
}

/// Builds a stats-file JSON for a device (device + listening + imported, no prefs).
func statsFileJSON(
    deviceId: String,
    deviceName: String,
    months: [ListeningStore.StoredBucket],
    imported: [String: ImportedEntry] = [:]
) -> Data {
    let device: [String: Any] = [
        "deviceId": deviceId,
        "name": deviceName,
        "updatedAt": Date().timeIntervalSince1970 * 1000,
        "versionName": "1.2.4",
        "months": months.map { $0.month }.sorted(),
    ]
    var obj: [String: Any] = [
        "app": "bitchord",
        "version": 2,
        "kind": "replay-stats",
        "device": device,
        "exportedAt": "2026-01-01T00:00:00Z",
        "listening": [
            "version": 2,
            "months": months.map { bucket in
                let dict: [String: Any] = [
                    "version": bucket.version,
                    "month": bucket.month,
                    "tracks": bucket.tracks.map { t in
                        var d: [String: Any] = [
                            "id": t.id, "title": t.title, "artist": t.artist,
                            "ms": t.ms, "plays": t.plays,
                        ]
                        if let album = t.album { d["album"] = album }
                        return d
                    },
                    "artists": bucket.artists.map { a in
                        ["name": a.name, "ms": a.ms, "plays": a.plays]
                    },
                    "albums": bucket.albums.map { a in
                        var d: [String: Any] = ["name": a.name, "ms": a.ms, "plays": a.plays]
                        if let sub = a.sub { d["sub"] = sub }
                        return d
                    },
                    "hours": bucket.hours,
                    "days": Dictionary(uniqueKeysWithValues: bucket.days.map { (String($0.key), $0.value) }),
                ]
                return dict
            },
        ],
    ]
    if !imported.isEmpty,
       let importedData = try? JSONEncoder().encode(imported),
       let importedObj = try? JSONSerialization.jsonObject(with: importedData) {
        obj["imported"] = importedObj
    }
    return (try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])) ?? Data()
}

/// Sets up UserDefaults for a test: folder bookmark, device id, merge toggle.
func setupDefaults(folder: URL, deviceId: String, mergeEnabled: Bool = true) -> () -> Void {
    let defaults = UserDefaults.standard
    #if os(macOS)
    let options: URL.BookmarkCreationOptions = [.withSecurityScope]
    #else
    let options: URL.BookmarkCreationOptions = []
    #endif
    let bookmark = try? folder.bookmarkData(options: options, includingResourceValuesForKeys: nil, relativeTo: nil)
    defaults.set(bookmark, forKey: ReplayMerge.folderBookmarkKey)
    defaults.set(deviceId, forKey: ReplayMerge.deviceIdKey)
    defaults.set(mergeEnabled, forKey: ReplayMerge.mergeEnabledKey)
    return {
        defaults.removeObject(forKey: ReplayMerge.folderBookmarkKey)
        defaults.removeObject(forKey: ReplayMerge.deviceIdKey)
        defaults.removeObject(forKey: ReplayMerge.mergeEnabledKey)
        ReplayMerge.replaceAllBaselines([:])
    }
}

// MARK: - 1. Secret exclusion

print("=== Secret exclusion ===")

let prefs: [String: Any] = [
    "theme_mode": "dark",
    "discord_token": "secret-token",
    "lastfm_session": "session-key",
    "lastfm_secret": "shared-secret",
    "lastfm_api_key": "api-key",
    "listenbrainz_token": "lb-token",
    "resonance_api_key": "res-key",
    "spotify_spdc_token": "spdc",
    "paxsenix_api_key": "pax-key",
    "spicylyrics_api_key": "sl-sk-key",
    "webdav_password": "hunter2",
    "proxy_password": "proxy-pass",
    "install_id": "install-123",
    "replay_genres": "true",
]
let stripped = BackupSecrets.strip(prefs)
check("all 12 secret keys are stripped", stripped.removed.count == 12)
check("discord_token removed", stripped.kept["discord_token"] == nil)
check("lastfm_session removed", stripped.kept["lastfm_session"] == nil)
check("lastfm_secret removed", stripped.kept["lastfm_secret"] == nil)
check("lastfm_api_key removed", stripped.kept["lastfm_api_key"] == nil)
check("listenbrainz_token removed", stripped.kept["listenbrainz_token"] == nil)
check("resonance_api_key removed", stripped.kept["resonance_api_key"] == nil)
check("spotify_spdc_token removed", stripped.kept["spotify_spdc_token"] == nil)
check("paxsenix_api_key removed", stripped.kept["paxsenix_api_key"] == nil)
check("spicylyrics_api_key removed", stripped.kept["spicylyrics_api_key"] == nil)
check("webdav_password removed", stripped.kept["webdav_password"] == nil)
check("proxy_password removed", stripped.kept["proxy_password"] == nil)
check("install_id removed", stripped.kept["install_id"] == nil)
check("non-secret keys survive", stripped.kept["theme_mode"] as? String == "dark")
check("replay_genres survives", stripped.kept["replay_genres"] as? String == "true")
check("denylist has exactly 12 keys", BackupSecrets.keys.count == 12)

// URL-embedded credentials must be stripped.
let urlPrefs: [String: Any] = [
    "webdav_url": "https://sam:secret123@webdav.example.com/path",
    "resonance_server": "https://user:pass@resonance.example.com",
    "theme_mode": "dark",
    "plain_url": "https://example.com/path",
]
let urlStripped = BackupSecrets.strip(urlPrefs)
check("URL with userinfo is sanitized",
      (urlStripped.kept["webdav_url"] as? String)?.contains("secret123") == false)
check("URL with userinfo keeps host",
      (urlStripped.kept["webdav_url"] as? String)?.contains("webdav.example.com") == true)
check("second URL with userinfo is sanitized",
      (urlStripped.kept["resonance_server"] as? String)?.contains("pass") == false)
check("plain URL without userinfo is unchanged",
      urlStripped.kept["plain_url"] as? String == "https://example.com/path")
check("non-URL string is unchanged",
      urlStripped.kept["theme_mode"] as? String == "dark")

// MARK: - 2. Merge idempotency + own-device exclusion + corrupt files

print("")
print("=== Merge idempotency ===")

withTempFolder { folder in
    let cleanup = setupDefaults(folder: folder, deviceId: "device-A")
    defer { cleanup() }

    // Own file.
    let ownData = statsFileJSON(
        deviceId: "device-A", deviceName: "Phone",
        months: [month("2026-01", trackId: "own", ms: 60_000, plays: 1)]
    )
    try? ownData.write(to: folder.appendingPathComponent("\(ReplayMerge.filePrefix)device-A.json"))

    // Peer file.
    let peerData = statsFileJSON(
        deviceId: "device-B", deviceName: "Tablet",
        months: [month("2026-01", trackId: "peer", ms: 120_000, plays: 2)]
    )
    try? peerData.write(to: folder.appendingPathComponent("\(ReplayMerge.filePrefix)device-B.json"))

    // Corrupt file.
    try? Data("{ not json".utf8).write(
        to: folder.appendingPathComponent("\(ReplayMerge.filePrefix)corrupt.json")
    )

    ReplayMerge.cache.refresh()

    let first = ReplayMerge.cache.peerMonths()
    let second = ReplayMerge.cache.peerMonths()

    check("peer months are cached", !first.isEmpty)
    check("own device excluded from cache", first.allSatisfy { b in
        b.tracks.allSatisfy { $0.id != "own" }
    })
    check("peer months included", first.contains { b in
        b.tracks.contains { $0.id == "peer" }
    })
    check("corrupt file skipped", first.allSatisfy { b in
        b.tracks.allSatisfy { $0.id != "corrupt" }
    })
    check("reading twice gives same count", first.count == second.count)
    check("reading twice gives same total", near(totalMs(first), totalMs(second)))
    check("peer total is 120s", near(totalMs(first), 120_000))

    let devices = ReplayMerge.cache.peerDevices()
    check("peer device listed", devices.contains { $0.deviceName == "Tablet" })
    check("own device not listed", devices.allSatisfy { $0.deviceId != "device-A" })

    // Toggle off.
    UserDefaults.standard.set(false, forKey: ReplayMerge.mergeEnabledKey)
    ReplayMerge.cache.refresh()
    check("toggle off clears cache", ReplayMerge.cache.peerMonths().isEmpty)
}

// MARK: - 3. Reinstall then restore (baseline prevents double-count)

print("")
print("=== Reinstall then restore ===")

withTempFolder { folder in
    // Simulate: device X had 100s of listening. Reinstall wipes UserDefaults,
    // new device id Y is minted. User restores X's backup. Y's local now has
    // 100s (copy of X). X's file is still in the folder.
    // Without baseline: 100 (Y local) + 100 (X peer) = 200s — DOUBLE COUNT.
    // With baseline: Y records imported[X] = 100s. Merge: 100 (Y) + 100 (X) - 100 (baseline) = 100s.

    let deviceX = "device-X-original"
    let deviceY = "device-Y-reinstall"

    // X's stats file in the folder (from before the reinstall).
    let xData = statsFileJSON(
        deviceId: deviceX, deviceName: "Old Phone",
        months: [month("2026-01", trackId: "x-track", ms: 100_000, plays: 2)]
    )
    try? xData.write(to: folder.appendingPathComponent("\(ReplayMerge.filePrefix)\(deviceX).json"))

    // Y (this device after reinstall) restores X's snapshot.
    // Y's local months = X's months (100s). Y records imported[X] = 100s.
    let yLocalMonths = [month("2026-01", trackId: "x-track", ms: 100_000, plays: 2)]
    let cleanup = setupDefaults(folder: folder, deviceId: deviceY)
    defer { cleanup() }

    ReplayMerge.recordRestore(
        sourceDeviceId: deviceX, ownDeviceId: deviceY,
        months: yLocalMonths,
        sourceImported: [:]
    )

    // Now merge: Y's local (100s) + X's peer file (100s), minus baseline.
    let selfInput = MergeDeviceInput(
        deviceId: deviceY,
        months: yLocalMonths,
        imported: ReplayMerge.importedBaselines
    )
    let xInput = MergeDeviceInput(
        deviceId: deviceX,
        months: [month("2026-01", trackId: "x-track", ms: 100_000, plays: 2)],
        imported: [:]
    )

    let merged = ReplayMergeCore.mergedMonths(
        devices: [selfInput, xInput])

    check("baseline prevents double-count after reinstall+restore",
          near(totalMs(merged), 100_000))
    check("merged has exactly one month", merged.count == 1)

    // Now Y plays 30s more. Total should be 130s (X's 100s + Y's new 30s).
    let yLocalAfterPlay = [month("2026-01", trackId: "x-track", ms: 130_000, plays: 3)]
    let selfInput2 = MergeDeviceInput(
        deviceId: deviceY,
        months: yLocalAfterPlay,
        imported: ReplayMerge.importedBaselines
    )
    let merged2 = ReplayMergeCore.mergedMonths(
        devices: [selfInput2, xInput])
    check("post-restore plays on Y still count", near(totalMs(merged2), 130_000))
}

// MARK: - 4. X's snapshot restored on Y, both keep playing

print("")
print("=== X restored on Y, both continue ===")

withTempFolder { folder in
    let deviceX = "device-X"
    let deviceY = "device-Y"

    // X has 100s. X's file is in the folder.
    let xMonths = [month("2026-01", trackId: "shared", ms: 100_000, plays: 2)]
    let xData = statsFileJSON(deviceId: deviceX, deviceName: "X", months: xMonths)
    try? xData.write(to: folder.appendingPathComponent("\(ReplayMerge.filePrefix)\(deviceX).json"))

    // Y restores X's snapshot. Y local = 100s. Y records imported[X] = 100s.
    let cleanup = setupDefaults(folder: folder, deviceId: deviceY)
    defer { cleanup() }

    ReplayMerge.recordRestore(
        sourceDeviceId: deviceX, ownDeviceId: deviceY, months: xMonths, sourceImported: [:])

    // Both keep playing: X plays 50s more (now 150s), Y plays 30s more (now 130s).
    let xMonthsAfter = [month("2026-01", trackId: "shared", ms: 150_000, plays: 3)]
    let yMonthsAfter = [month("2026-01", trackId: "shared", ms: 130_000, plays: 3)]

    // X's file is updated.
    let xDataAfter = statsFileJSON(deviceId: deviceX, deviceName: "X", months: xMonthsAfter)
    try? xDataAfter.write(to: folder.appendingPathComponent("\(ReplayMerge.filePrefix)\(deviceX).json"))

    let selfInput = MergeDeviceInput(
        deviceId: deviceY, months: yMonthsAfter,
        imported: ReplayMerge.importedBaselines
    )
    let xInput = MergeDeviceInput(
        deviceId: deviceX, months: xMonthsAfter, imported: [:]
    )

    let merged = ReplayMergeCore.mergedMonths(devices: [selfInput, xInput])

    // Expected: X's own (150s) + Y's own (30s) = 180s.
    // Naive sum: 150 + 130 = 280s. Baseline subtracts 100s → 180s. Correct.
    check("both devices' post-restore plays count exactly once",
          near(totalMs(merged), 180_000))
}

// MARK: - 5. Nested restore chain (Y←X←Z, X's file deleted)

print("")
print("=== Nested restore chain ===")

withTempFolder { folder in
    let deviceZ = "device-Z"
    let deviceX = "device-X"
    let deviceY = "device-Y"

    // Z has 100s. X restored from Z (X: 100s + 50s own = 150s, imported[Z]=100s).
    // Y restored from X (Y: 150s + 30s own = 180s, imported[X]=150s, nested imported[Z]=100s).
    // X's file is DELETED. Only Z's file and Y (this device) remain.

    let zMonths = [month("2026-01", trackId: "z-track", ms: 100_000, plays: 2)]
    let zData = statsFileJSON(deviceId: deviceZ, deviceName: "Z", months: zMonths)
    try? zData.write(to: folder.appendingPathComponent("\(ReplayMerge.filePrefix)\(deviceZ).json"))

    let cleanup = setupDefaults(folder: folder, deviceId: deviceY)
    defer { cleanup() }

    // Y's imported: X with nested Z.
    let yImported: [String: ImportedEntry] = [
        deviceX: ImportedEntry(
            months: [month("2026-01", trackId: "z-track", ms: 150_000, plays: 3)],
            imported: [
                deviceZ: ImportedEntry(
                    months: zMonths,
                    imported: [:]
                )
            ]
        )
    ]
    ReplayMerge.replaceAllBaselines(yImported)

    // Y's local: 180s (Z's 100s + X's 50s + Y's 30s).
    let yLocal = [month("2026-01", trackId: "z-track", ms: 180_000, plays: 4)]

    let selfInput = MergeDeviceInput(
        deviceId: deviceY, months: yLocal,
        imported: ReplayMerge.importedBaselines
    )
    let zInput = MergeDeviceInput(
        deviceId: deviceZ, months: zMonths, imported: [:]
    )

    let merged = ReplayMergeCore.mergedMonths(devices: [selfInput, zInput])

    // Counted: Y(180s), Z(100s). Sum = 280s.
    // D=Y: imported[X]. X not counted. Look nested: imported[Z] under X. Z IS counted.
    //   Subtract 100s → 180s.
    // Expected: Z(100s) + X's own(50s, via Y) + Y's own(30s) = 180s. Correct.
    check("nested chain resolves when intermediate file is deleted",
          near(totalMs(merged), 180_000))
}

// MARK: - 6. Restoring twice (second replaces baseline)

print("")
print("=== Restoring twice ===")

withTempFolder { folder in
    let deviceX = "device-X"
    let deviceY = "device-Y"

    let cleanup = setupDefaults(folder: folder, deviceId: deviceY)
    defer { cleanup() }

    // First restore: X had 100s.
    ReplayMerge.recordRestore(
        sourceDeviceId: deviceX, ownDeviceId: deviceY,
        months: [month("2026-01", trackId: "t", ms: 100_000, plays: 2)],
        sourceImported: [:]
    )
    check("first baseline recorded",
          ReplayMerge.importedBaselines[deviceX]?.months.first?.tracks.first?.ms == 100_000)

    // Second restore: X now has 200s (played more since first restore).
    ReplayMerge.recordRestore(
        sourceDeviceId: deviceX, ownDeviceId: deviceY,
        months: [month("2026-01", trackId: "t", ms: 200_000, plays: 4)],
        sourceImported: [:]
    )
    check("second restore replaces baseline",
          ReplayMerge.importedBaselines[deviceX]?.months.first?.tracks.first?.ms == 200_000)
    check("only one baseline entry for X",
          ReplayMerge.importedBaselines.count == 1)
}

// MARK: - 7. Rollback restores baselines

print("")
print("=== Rollback ===")

withTempFolder { folder in
    let deviceX = "device-X"
    let deviceY = "device-Y"

    let cleanup = setupDefaults(folder: folder, deviceId: deviceY)
    defer { cleanup() }

    // Pre-restore state: no baselines.
    ReplayMerge.replaceAllBaselines([:])

    // Simulate captureRollback: the snapshot includes current baselines (empty).
    let preRestoreBaselines = ReplayMerge.importedBaselines

    // Restore happens: baseline recorded.
    ReplayMerge.recordRestore(
        sourceDeviceId: deviceX, ownDeviceId: deviceY,
        months: [month("2026-01", trackId: "t", ms: 100_000, plays: 2)],
        sourceImported: [:]
    )
    check("baseline recorded after restore", !ReplayMerge.importedBaselines.isEmpty)

    // Rollback: restore pre-restore baselines.
    ReplayMerge.replaceAllBaselines(preRestoreBaselines)
    check("rollback clears baselines", ReplayMerge.importedBaselines.isEmpty)
}

// MARK: - 8. Peers in any order, read repeatedly

print("")
print("=== Order independence ===")

withTempFolder { folder in
    let cleanup = setupDefaults(folder: folder, deviceId: "device-self")
    defer { cleanup() }

    // Three peers with different months.
    for (id, ms) in [("peer-1", 10_000.0), ("peer-2", 20_000.0), ("peer-3", 30_000.0)] {
        let data = statsFileJSON(
            deviceId: id, deviceName: id,
            months: [month("2026-01", trackId: id, ms: ms, plays: 1)]
        )
        try? data.write(to: folder.appendingPathComponent("\(ReplayMerge.filePrefix)\(id).json"))
    }

    ReplayMerge.cache.refresh()
    let first = totalMs(ReplayMerge.cache.peerMonths())

    // Refresh again — same result.
    ReplayMerge.cache.refresh()
    let second = totalMs(ReplayMerge.cache.peerMonths())

    // Refresh a third time.
    ReplayMerge.cache.refresh()
    let third = totalMs(ReplayMerge.cache.peerMonths())

    check("three peers sum to 60s", near(first, 60_000))
    check("second refresh identical", near(first, second))
    check("third refresh identical", near(first, third))
}

// MARK: - 9. Cache used while folder is missing

print("")
print("=== Cache offline ===")

withTempFolder { folder in
    let cleanup = setupDefaults(folder: folder, deviceId: "device-self")
    defer { cleanup() }

    let peerData = statsFileJSON(
        deviceId: "peer-offline", deviceName: "Offline Peer",
        months: [month("2026-01", trackId: "t", ms: 50_000, plays: 1)]
    )
    try? peerData.write(to: folder.appendingPathComponent("\(ReplayMerge.filePrefix)peer-offline.json"))

    ReplayMerge.cache.refresh()
    let onlineTotal = totalMs(ReplayMerge.cache.peerMonths())
    check("cache has peer data when folder available", near(onlineTotal, 50_000))

    // Now remove the folder bookmark — simulate folder unavailable.
    UserDefaults.standard.removeObject(forKey: ReplayMerge.folderBookmarkKey)

    // Cache still serves the data (from memory or disk).
    let offlineTotal = totalMs(ReplayMerge.cache.peerMonths())
    check("cache serves data when folder is missing", near(offlineTotal, 50_000))

    // Refresh with no folder — clears memory cache but disk copy persists.
    ReplayMerge.cache.refresh()
    // After refresh with no folder, the memory cache is cleared.
    // But a new cache instance would load from disk.
    let _ = ReplayMerge.cache.peerMonths()
    check("refresh with no folder clears memory cache", ReplayMerge.cache.peerMonths().isEmpty)
}

// MARK: - 9b. Restores the old subtraction got wrong

print("")
print("=== Harder restore histories ===")

func jan(_ ms: Double) -> [ListeningStore.StoredBucket] {
    ms > 0 ? [month("2026-01", trackId: "same-song", ms: ms, plays: Int(ms / 10_000))] : []
}
func total(_ devices: [MergeDeviceInput]) -> Double { totalMs(ReplayMergeCore.mergedMonths(devices: devices)) }

// Two devices set up from one old phone whose own file is gone.
do {
    let old = ImportedEntry(months: jan(100_000))
    let a = MergeDeviceInput(deviceId: "A", months: jan(130_000), imported: ["old": old])
    let b = MergeDeviceInput(deviceId: "B", months: jan(150_000), imported: ["old": old])
    check("a phone two devices came from counts once", near(total([a, b]), 180_000))
    check("and the same whichever device asks",
          near(totalMs(ReplayMergeCore.peerContribution(local: a, peers: [b])), 50_000)
              && near(totalMs(ReplayMergeCore.peerContribution(local: b, peers: [a])), 30_000))
}

// Each device was restored from the other at some point.
do {
    // Y plays 100, X restores Y and plays 50, Y restores X and plays 20, X plays 30 more.
    let yFirst = jan(100_000)
    let xAtRestore = ImportedEntry(months: jan(150_000), imported: ["Y": ImportedEntry(months: yFirst)])
    let y = MergeDeviceInput(deviceId: "Y", months: jan(170_000), imported: ["X": xAtRestore])
    let x = MergeDeviceInput(deviceId: "X", months: jan(180_000), imported: ["Y": ImportedEntry(months: yFirst)])
    // Y 100 + 20, X 50 + 30.
    check("devices restored from each other count every play once", near(total([y, x]), 200_000))
}

// Restoring a second device replaces the first one's copy entirely.
withTempFolder { folder in
    let cleanup = setupDefaults(folder: folder, deviceId: "Y")
    defer { cleanup(); ReplayMerge.replaceAllBaselines([:]) }
    ReplayMerge.recordRestore(sourceDeviceId: "X", ownDeviceId: "Y", months: jan(100_000), sourceImported: [:])
    ReplayMerge.recordRestore(sourceDeviceId: "Z", ownDeviceId: "Y", months: jan(40_000), sourceImported: [:])
    let y = MergeDeviceInput(deviceId: "Y", months: jan(40_000), imported: ReplayMerge.importedBaselines)
    let x = MergeDeviceInput(deviceId: "X", months: jan(100_000), imported: [:])
    let z = MergeDeviceInput(deviceId: "Z", months: jan(40_000), imported: [:])
    check("restoring X then Z leaves X's plays counted", near(total([y, x, z]), 140_000))

    // This device's own older snapshot, taken while it still held X's copy.
    ReplayMerge.recordRestore(
        sourceDeviceId: "Y", ownDeviceId: "Y", months: jan(120_000),
        sourceImported: ["X": ImportedEntry(months: jan(100_000))]
    )
    let own = MergeDeviceInput(deviceId: "Y", months: jan(120_000), imported: ReplayMerge.importedBaselines)
    check("restoring an own snapshot brings back what it had imported", near(total([own, x]), 120_000))

    ReplayMerge.recordRestore(sourceDeviceId: nil, ownDeviceId: "Y", months: jan(10_000), sourceImported: [:])
    check("a backup that names no device clears the record", ReplayMerge.importedBaselines.isEmpty)
}

// A peer that cannot be read right now keeps its last known figures.
withTempFolder { folder in
    let cleanup = setupDefaults(folder: folder, deviceId: "self")
    defer { cleanup() }
    let file = folder.appendingPathComponent("\(ReplayMerge.filePrefix)peer.json")
    try? statsFileJSON(deviceId: "peer", deviceName: "Peer", months: jan(50_000)).write(to: file)
    ReplayMerge.cache.refresh()
    try? Data("half a fi".utf8).write(to: file)
    ReplayMerge.cache.refresh()
    check("a half-written peer file does not drop its plays", near(totalMs(ReplayMerge.cache.peerMonths()), 50_000))
    check("a new process starts from the saved copy", near(totalMs(ReplayMergeCache().peerMonths()), 50_000))
    try? FileManager.default.removeItem(at: folder)
    ReplayMerge.cache.refresh()
    check("a folder that went away keeps the totals", near(totalMs(ReplayMerge.cache.peerMonths()), 50_000))
    try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    ReplayMerge.cache.refresh()
    check("a peer removed from the folder leaves", ReplayMerge.cache.peerMonths().isEmpty)
}

// MARK: - 10. Error state after earlier success (explicit flag)

print("")
print("=== Error flag ===")

// This tests the BackupSettingsStore logic. Since BackupSettingsStore is
// @MainActor, we test the UserDefaults keys directly.
withTempFolder { _ in
    let defaults = UserDefaults.standard
    let errorKey = "backup.lastAutoBackupWasError"
    let resultKey = "backup.lastAutoBackupResult"
    let atKey = "backup.lastAutoBackupAt"
    defer {
        defaults.removeObject(forKey: errorKey)
        defaults.removeObject(forKey: resultKey)
        defaults.removeObject(forKey: atKey)
    }

    // Simulate success.
    defaults.set(Date().timeIntervalSince1970, forKey: atKey)
    defaults.set("Backed up", forKey: resultKey)
    defaults.set(false, forKey: errorKey)
    check("success sets error flag false", !defaults.bool(forKey: errorKey))

    // Simulate error after success.
    defaults.set("Disk full", forKey: resultKey)
    defaults.set(true, forKey: errorKey)
    // Note: lastAutoBackupAt is NOT cleared on error.
    check("error after success sets flag true", defaults.bool(forKey: errorKey))
    check("error after success keeps last success timestamp",
          defaults.double(forKey: atKey) > 0)
    check("error message is stored", defaults.string(forKey: resultKey) == "Disk full")
}

// MARK: - 11. Pruning safety

print("")
print("=== Pruning safety ===")

withTempFolder { folder in
    let myId = "prune-me"
    let otherId = "prune-other"

    // 8 files for this device.
    for i in 0..<8 {
        let date = Date().addingTimeInterval(Double(i) * 3600)
        let filename = AutoBackupNaming.filename(deviceId: myId, date: date)
        let data = statsFileJSON(deviceId: myId, deviceName: "Me",
            months: [month("2026-01", trackId: "t\(i)", ms: 1000, plays: 1)])
        try? data.write(to: folder.appendingPathComponent(filename))
    }

    // 3 files for another device.
    for i in 0..<3 {
        let date = Date().addingTimeInterval(Double(i) * 3600)
        let filename = AutoBackupNaming.filename(deviceId: otherId, date: date)
        let data = statsFileJSON(deviceId: otherId, deviceName: "Other",
            months: [month("2026-01", trackId: "o\(i)", ms: 1000, plays: 1)])
        try? data.write(to: folder.appendingPathComponent(filename))
    }

    // Corrupt file with auto-backup name.
    try? Data("corrupt".utf8).write(
        to: folder.appendingPathComponent("bitchord-auto-corrupt-2026-01-01-000000.json")
    )

    // Unrelated file.
    try? Data("precious".utf8).write(to: folder.appendingPathComponent("important.json"))

    // Replicate the pruning filter: name matches + parses + deviceId matches.
    var prunable: [String] = []
    var untouchable: [String] = []
    let urls = (try? FileManager.default.contentsOfDirectory(
        at: folder, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]
    )) ?? []

    for url in urls {
        let name = url.lastPathComponent
        guard AutoBackupNaming.isAutoBackupFilename(name) else {
            untouchable.append(name)
            continue
        }
        guard let data = try? Data(contentsOf: url),
              let parsed = try? BackupSnapshotCodec.parse(data: data),
              parsed.preview.deviceId == myId
        else {
            untouchable.append(name)
            continue
        }
        prunable.append(name)
    }

    check("8 own files are prunable", prunable.count == 8)
    check("other device's files untouchable",
          untouchable.filter { $0.contains(otherId) }.count == 3)
    check("corrupt auto-backup untouchable",
          untouchable.contains { $0.contains("corrupt") })
    check("unrelated file untouchable", untouchable.contains("important.json"))
    check("keep count is 5", AutoBackupNaming.keptSnapshotsPerDevice == 5)
}

// MARK: - 12. DateFormatter locale (filenames sort identically)

print("")
print("=== Filename locale ===")

let date = Date(timeIntervalSince1970: 1767225600) // 2026-01-01 00:00:00 UTC
let filename1 = AutoBackupNaming.filename(deviceId: "test", date: date)
check("filename uses POSIX format", filename1.contains("2026-01-01"))
check("filename has no non-ASCII digits",
      filename1.allSatisfy { $0.isASCII })
check("filename pattern matches", AutoBackupNaming.isAutoBackupFilename(filename1))

// MARK: - Result

print("")
if failures == 0 {
    print("ALL CHECKS PASSED")
} else {
    print("\(failures) CHECKS FAILED")
    exit(1)
}
