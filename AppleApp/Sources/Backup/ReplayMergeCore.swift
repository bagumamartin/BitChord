import Foundation

/// What a restore copied into a device's own listening store, and the pure
/// merge that computes combined Replay totals without counting that copy twice.
///
/// Restoring device X's snapshot on device Y *replaces* Y's local listening
/// with a copy of X's. X's own stats file still holds the same plays, so a
/// plain sum counts them twice. Y therefore records what it imported and from
/// whom, with whatever X had itself imported nested inside.
///
/// The merge does not subtract copies from totals. It splits every device's
/// store by the device each play was first made on (its *origin*), keeps the
/// fullest copy of each origin, and sums the origins. One origin counts once
/// however many devices restored it, in whatever order, and whether or not
/// the origin's own file is still in the folder.

// MARK: - Imported entry

/// One restore's provenance.
///
/// `months` is the exact listening that was imported from `sourceDeviceId` at
/// restore time. `imported` carries the source's own baselines (nested), so a
/// chain of restores — Y restored from X, X restored from Z — can be resolved
/// even when intermediate devices' files are no longer in the folder.
struct ImportedEntry: Codable {
    var months: [ListeningStore.StoredBucket]
    /// The source device's own imported baselines, keyed by their source id.
    var imported: [String: ImportedEntry]

    init(months: [ListeningStore.StoredBucket], imported: [String: ImportedEntry] = [:]) {
        self.months = months
        self.imported = imported
    }
}

// MARK: - Device data for the merge

/// One counted device's contribution to the merge: its months and its
/// imported baselines.
struct MergeDeviceInput {
    var deviceId: String
    var months: [ListeningStore.StoredBucket]
    var imported: [String: ImportedEntry]
}

// MARK: - The pure merge function

enum ReplayMergeCore {

    /// The combined months of every counted device, each play counted once.
    static func mergedMonths(devices: [MergeDeviceInput]) -> [ListeningStore.StoredBucket] {
        sumAll(fullestByOrigin(devices).values.flatMap { $0 })
    }

    /// What the peers add to `local`: the merged total minus what this
    /// device's own store already holds, origin by origin. Never negative.
    static func peerContribution(
        local: MergeDeviceInput,
        peers: [MergeDeviceInput]
    ) -> [ListeningStore.StoredBucket] {
        let mine = byOrigin(local)
        var extra: [ListeningStore.StoredBucket] = []
        for (origin, months) in fullestByOrigin([local] + peers) {
            extra += subtract(mine[origin] ?? [], from: months)
        }
        return sumAll(extra)
    }

    /// The fullest copy of every origin across `devices`. A later copy of a
    /// device's listening contains the earlier one, so the larger counter wins.
    private static func fullestByOrigin(
        _ devices: [MergeDeviceInput]
    ) -> [String: [ListeningStore.StoredBucket]] {
        var result: [String: [ListeningStore.StoredBucket]] = [:]
        for device in devices {
            for (origin, months) in byOrigin(device) {
                result[origin] = result[origin].map { fullest($0, months) } ?? months
            }
        }
        return result
    }

    /// A device's store split into its own plays and the plays each restore
    /// brought in, following nested restores down.
    private static func byOrigin(_ device: MergeDeviceInput) -> [String: [ListeningStore.StoredBucket]] {
        var result: [String: [ListeningStore.StoredBucket]] = [:]
        func add(_ id: String, _ months: [ListeningStore.StoredBucket], _ imported: [String: ImportedEntry]) {
            var own = months
            for entry in imported.values { own = subtract(entry.months, from: own) }
            // Parts of one store never overlap, so a device met again further
            // down (restored from each other) adds to what is already there.
            result[id] = sumAll((result[id] ?? []) + own)
            for (source, entry) in imported { add(source, entry.months, entry.imported) }
        }
        add(device.deviceId, device.months, device.imported)
        return result
    }

    /// The counter-by-counter maximum of two copies of the same listening.
    private static func fullest(
        _ a: [ListeningStore.StoredBucket],
        _ b: [ListeningStore.StoredBucket]
    ) -> [ListeningStore.StoredBucket] {
        sumAll(a + subtract(a, from: b))
    }

    // MARK: - Bucket arithmetic

    /// Sums any number of month buckets into one list, merging buckets that
    /// share a month key counter-by-counter.
    static func sumAll(_ buckets: [ListeningStore.StoredBucket]) -> [ListeningStore.StoredBucket] {
        var byMonth: [String: ListeningStore.StoredBucket] = [:]
        for bucket in buckets {
            if var existing = byMonth[bucket.month] {
                existing = plus(existing, bucket)
                byMonth[bucket.month] = existing
            } else {
                byMonth[bucket.month] = bucket
            }
        }
        return byMonth.values.sorted { $0.month < $1.month }
    }

    /// Adds two buckets for the same month, counter by counter.
    static func plus(
        _ a: ListeningStore.StoredBucket,
        _ b: ListeningStore.StoredBucket
    ) -> ListeningStore.StoredBucket {
        var result = a

        // Tracks, keyed by id.
        var tracks: [String: ListeningStore.Track] = [:]
        for t in a.tracks { tracks[t.id] = t }
        for t in b.tracks {
            if var existing = tracks[t.id] {
                existing.ms += t.ms
                existing.plays += t.plays
                if existing.album == nil { existing.album = t.album }
                if existing.albumId == nil { existing.albumId = t.albumId }
                if existing.artistId == nil { existing.artistId = t.artistId }
                if existing.art == nil { existing.art = t.art }
                if let last = t.last, (existing.last ?? 0) < last { existing.last = last }
                tracks[t.id] = existing
            } else {
                tracks[t.id] = t
            }
        }
        result.tracks = Array(tracks.values)

        // Artists, keyed by lowercased lead name.
        var artists: [String: ListeningStore.NameEntry] = [:]
        for e in a.artists { artists[e.name.lowercased()] = e }
        for e in b.artists {
            let key = e.name.lowercased()
            if var existing = artists[key] {
                existing.ms += e.ms
                existing.plays += e.plays
                if existing.art == nil { existing.art = e.art }
                if existing.id == nil { existing.id = e.id }
                artists[key] = existing
            } else {
                artists[key] = e
            }
        }
        result.artists = Array(artists.values)

        // Albums, keyed by name + sub.
        var albums: [String: ListeningStore.NameEntry] = [:]
        for e in a.albums { albums[albumKey(e)] = e }
        for e in b.albums {
            let key = albumKey(e)
            if var existing = albums[key] {
                existing.ms += e.ms
                existing.plays += e.plays
                if existing.art == nil { existing.art = e.art }
                if existing.id == nil { existing.id = e.id }
                albums[key] = existing
            } else {
                albums[key] = e
            }
        }
        result.albums = Array(albums.values)

        // Hours, element-wise.
        for i in 0..<min(a.hours.count, b.hours.count, 24) {
            result.hours[i] = a.hours[i] + b.hours[i]
        }

        // Days, keyed by day-of-month.
        var days = a.days
        for (day, ms) in b.days { days[day, default: 0] += ms }
        result.days = days

        // Day tracks, keyed by ISO day then track id.
        var dayTracks = a.dayTracks ?? [:]
        for (day, entries) in (b.dayTracks ?? [:]) {
            var existing = dayTracks[day] ?? []
            for t in entries {
                if let idx = existing.firstIndex(where: { $0.id == t.id }) {
                    existing[idx].ms += t.ms
                    existing[idx].plays += t.plays
                    if let last = t.last, (existing[idx].last ?? 0) < last {
                        existing[idx].last = last
                    }
                } else {
                    existing.append(t)
                }
            }
            dayTracks[day] = existing
        }
        result.dayTracks = dayTracks.isEmpty ? nil : dayTracks

        // Day hours, keyed by ISO day then hour.
        var dayHours = a.dayHours ?? [:]
        for (day, hours) in (b.dayHours ?? [:]) {
            var existing = dayHours[day] ?? Array(repeating: 0.0, count: 24)
            for i in 0..<min(hours.count, 24) { existing[i] += hours[i] }
            dayHours[day] = existing
        }
        result.dayHours = dayHours.isEmpty ? nil : dayHours

        return result
    }

    /// Subtracts `baseline` buckets from `target` buckets, counter by counter,
    /// clamping every field at zero. Buckets are matched by month key.
    ///
    /// The result never goes negative: a field that the baseline exceeds is
    /// clamped to zero rather than wrapping. This matters when the baseline
    /// was recorded at restore time and the target has since been pruned or
    /// partially overwritten.
    static func subtract(
        _ baseline: [ListeningStore.StoredBucket],
        from target: [ListeningStore.StoredBucket]
    ) -> [ListeningStore.StoredBucket] {
        var result = target
        for base in baseline {
            guard let idx = result.firstIndex(where: { $0.month == base.month }) else { continue }
            result[idx] = subtractBucket(base, from: result[idx])
        }
        // Drop months that are now completely empty.
        return result.filter { !isEmpty($0) }
    }

    /// Subtracts one baseline bucket from one target bucket, field by field.
    static func subtractBucket(
        _ base: ListeningStore.StoredBucket,
        from target: ListeningStore.StoredBucket
    ) -> ListeningStore.StoredBucket {
        var result = target

        // Indexed: a month can hold thousands of tracks.
        let baseTracks = Dictionary(base.tracks.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        result.tracks = target.tracks.compactMap { t in
            guard let b = baseTracks[t.id] else { return t }
            var copy = t
            copy.ms = max(0, t.ms - b.ms)
            copy.plays = max(0, t.plays - b.plays)
            return (copy.ms > 0 || copy.plays > 0) ? copy : nil
        }

        func remaining(
            _ entries: [ListeningStore.NameEntry],
            minus baseEntries: [ListeningStore.NameEntry],
            by key: (ListeningStore.NameEntry) -> String
        ) -> [ListeningStore.NameEntry] {
            let indexed = Dictionary(baseEntries.map { (key($0), $0) }, uniquingKeysWith: { a, _ in a })
            return entries.compactMap { e in
                guard let b = indexed[key(e)] else { return e }
                var copy = e
                copy.ms = max(0, e.ms - b.ms)
                copy.plays = max(0, e.plays - b.plays)
                return (copy.ms > 0 || copy.plays > 0) ? copy : nil
            }
        }
        result.artists = remaining(target.artists, minus: base.artists) { $0.name.lowercased() }
        result.albums = remaining(target.albums, minus: base.albums, by: albumKey)

        // Hours: element-wise, clamped.
        for i in 0..<min(base.hours.count, result.hours.count, 24) {
            result.hours[i] = max(0, result.hours[i] - base.hours[i])
        }

        // Days: per day-of-month, clamped.
        for (day, ms) in base.days {
            if let existing = result.days[day] {
                let remaining = max(0, existing - ms)
                if remaining > 0 { result.days[day] = remaining }
                else { result.days.removeValue(forKey: day) }
            }
        }

        // Day tracks: per ISO day, per track id.
        if var dayTracks = result.dayTracks {
            for (day, baseEntries) in (base.dayTracks ?? [:]) {
                guard var entries = dayTracks[day] else { continue }
                entries = entries.compactMap { t in
                    guard let b = baseEntries.first(where: { $0.id == t.id }) else { return t }
                    var copy = t
                    copy.ms = max(0, t.ms - b.ms)
                    copy.plays = max(0, t.plays - b.plays)
                    return (copy.ms > 0 || copy.plays > 0) ? copy : nil
                }
                if entries.isEmpty { dayTracks.removeValue(forKey: day) }
                else { dayTracks[day] = entries }
            }
            result.dayTracks = dayTracks.isEmpty ? nil : dayTracks
        }

        // Day hours: per ISO day, per hour.
        if var dayHours = result.dayHours {
            for (day, baseHours) in (base.dayHours ?? [:]) {
                guard var hours = dayHours[day] else { continue }
                for i in 0..<min(baseHours.count, hours.count, 24) {
                    hours[i] = max(0, hours[i] - baseHours[i])
                }
                if hours.allSatisfy({ $0 == 0 }) { dayHours.removeValue(forKey: day) }
                else { dayHours[day] = hours }
            }
            result.dayHours = dayHours.isEmpty ? nil : dayHours
        }

        return result
    }

    /// Whether a bucket has no listening in any field.
    static func isEmpty(_ bucket: ListeningStore.StoredBucket) -> Bool {
        bucket.tracks.allSatisfy { $0.ms <= 0 && $0.plays <= 0 }
            && bucket.artists.allSatisfy { $0.ms <= 0 && $0.plays <= 0 }
            && bucket.albums.allSatisfy { $0.ms <= 0 && $0.plays <= 0 }
            && bucket.hours.allSatisfy { $0 <= 0 }
            && bucket.days.allSatisfy { $0.value <= 0 }
            && (bucket.dayTracks ?? [:]).allSatisfy { _, entries in
                entries.allSatisfy { $0.ms <= 0 && $0.plays <= 0 }
            }
            && (bucket.dayHours ?? [:]).allSatisfy { _, hours in hours.allSatisfy { $0 <= 0 } }
    }

    private static func albumKey(_ entry: ListeningStore.NameEntry) -> String {
        entry.name.lowercased() + "\u{1F}" + (entry.sub ?? "").lowercased()
    }
}
