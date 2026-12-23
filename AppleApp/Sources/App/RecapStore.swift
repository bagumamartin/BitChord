import Foundation
import BitChordShared

/// The listener's own Recaps, shared by Home and Library.
///
/// One request serves both: Home's feed carries the page alongside its
/// shelves, and Library opened first loads it itself. The last page is
/// remembered on disk per account so Library paints at once — any cached page
/// is painted immediately, even when stale, and refreshed only when it is
/// older than six hours. A failed refresh keeps the old page on screen. The
/// cache is cleared on sign-out and account removal (see
/// `RecapStore.clearDiskCache()`, called from `AuthController.signOut()` and
/// `AuthController.removeAccount(accountId:)`).
@MainActor @Observable
final class RecapStore {
    static let shared = RecapStore()

    /// The current page, or nil when the account has no Recaps (or is signed
    /// out). Nil and empty are different: nil has not loaded yet.
    private(set) var page: RecapPage?
    /// The year's playlists as the account has them. Nil until they are known.
    private(set) var playlists: YearPlaylists?
    private(set) var loading = false
    private(set) var error: String?

    /// Songs of one Recap's playlist, in rank order, cached per browse id.
    private var songCache: [String: [DetailPageModel.SongPayload]] = [:]
    private var songFlights: [String: Task<[DetailPageModel.SongPayload], Error>] = [:]

    private var loadedIdentity: String?
    private var loadedAt: Date?
    private var loadTask: Task<Void, Never>?

    /// The disk cache: one file per identity, holding the page and when it
    /// was fetched.
    private struct DiskCache: Codable {
        var page: RecapPage
        var fetchedAt: Date
        var playlists: YearPlaylists?
    }

    struct YearPlaylists: Codable {
        /// The shelf's, and everything there is for the year.
        var row: [ShelfCard]
        var all: [ShelfCard]
        var fetchedAt: Date
    }

    private static let maxAge: TimeInterval = 6 * 60 * 60
    /// Gathering these takes a couple of dozen searches, and the set hardly
    /// ever changes.
    private static let playlistsMaxAge: TimeInterval = 24 * 60 * 60

    private var cacheURL: URL? {
        let identity = PageSession.capture().identity
        guard identity != "guest", identity != "locked" else { return nil }
        let digest = PageRequestCoordinator.digest(identity)
        return FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)
            .first?.appendingPathComponent("recap-7-\(digest).json")
    }

    /// The cached page on disk for the current identity, regardless of age —
    /// a stale page is still painted while a refresh runs.
    private func readDiskCache() -> DiskCache? {
        guard let url = cacheURL,
              let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(DiskCache.self, from: data)
        else { return nil }
        return cache
    }

    private func writeDiskCache(_ page: RecapPage) {
        guard let url = cacheURL else { return }
        let cache = DiskCache(page: page, fetchedAt: loadedAt ?? Date(), playlists: playlists)
        guard let data = try? JSONEncoder().encode(cache) else { return }
        try? data.write(to: url, options: .atomic)
    }

    /// Removes the disk cache for every identity. Called from
    /// `AuthController.signOut()` and `AuthController.removeAccount(accountId:)`
    /// so a signed-out device never paints another account's Recaps.
    static func clearDiskCache() {
        let dir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
        guard let dir else { return }
        let files = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil
        )) ?? []
        for file in files where file.lastPathComponent.hasPrefix("recap-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Loads the page. Shared by Home and Library: a load already running is
    /// awaited rather than duplicated. Any cached page for this account is
    /// painted at once; a refresh runs only when the cache is older than
    /// [maxAge] or [force] asks for one. A failed refresh keeps the old page.
    func load(force: Bool = false) async {
        let identity = PageSession.capture().identity
        if identity != loadedIdentity {
            loadTask?.cancel()
            loadTask = nil
            songCache.removeAll()
            songFlights.removeAll()
            loadedIdentity = identity
            loadedAt = nil
            // Paint any cached page for this account at once, even stale.
            if let disk = readDiskCache() {
                page = disk.page.isEmpty ? nil : disk.page
                playlists = disk.playlists
                loadedAt = disk.fetchedAt
            } else {
                page = nil
                playlists = nil
            }
        }
        if let loadTask { await loadTask.value; return }
        // Refresh only when there is no page, or the cache is stale, or force.
        let action = recapCacheAction(
            fetchedAt: loadedAt, now: Date(), maxAge: Self.maxAge, force: force
        )
        let refreshPlaylists = force || playlists.map { Date().timeIntervalSince($0.fetchedAt) > Self.playlistsMaxAge } ?? true
        guard action.refresh || refreshPlaylists else { return }
        let task = Task {
            if action.refresh { await self.fetch(identity: identity) }
            if refreshPlaylists { await self.fetchPlaylists(identity: identity) }
        }
        loadTask = task
        await task.value
        if loadedIdentity == identity { loadTask = nil }
    }

    private func fetch(identity: String) async {
        loading = true
        error = nil
        defer { loading = false }
        do {
            let result = try await InnertubeFeed.shared.recap(force: true)
            guard PageSession.capture().identity == identity, !Task.isCancelled else { return }
            let fetched = result ?? RecapPage(recaps: [], badges: [], popular: [])
            page = fetched.isEmpty ? nil : fetched
            loadedAt = Date()
            if let page { writeDiskCache(page); Self.noteSeen(page) }
            else if let url = cacheURL { try? FileManager.default.removeItem(at: url) }
        } catch {
            guard PageSession.capture().identity == identity, !Task.isCancelled else { return }
            AuthController.reportIfSessionExpired(error)
            // A failed refresh keeps the old page on screen.
            self.error = error.localizedDescription
        }
    }

    /// The Recap page names the set of wherever the connection is, so the
    /// account's own is gathered from search. When the account's own cannot be
    /// had, those found last time stay, and failing that the page's.
    private func fetchPlaylists(identity: String) async {
        guard let page, !page.popular.isEmpty else { return }
        do {
            let found = try await InnertubeFeed.shared.yearPlaylists()
            guard PageSession.capture().identity == identity, !Task.isCancelled else { return }
            if let found {
                playlists = YearPlaylists(row: found.row, all: found.all, fetchedAt: Date())
                writeDiskCache(page)
            }
            PlaybackDebugLog.shared.record("recap: playlists \(found?.row.count ?? 0) of \(found?.all.count ?? 0)")
        } catch {
            guard PageSession.capture().identity == identity, !Task.isCancelled else { return }
            PlaybackDebugLog.shared.record("recap: playlists failed: \(error.localizedDescription)")
        }
        if playlists == nil { playlists = YearPlaylists(row: page.popular, all: page.popular, fetchedAt: .distantPast) }
    }

    // MARK: - What is new

    private static let seenKey = "recap_first_seen"

    /// Remembers when each Recap first appeared. Those there from the start
    /// are not news, whatever they are.
    static func noteSeen(_ page: RecapPage) {
        let known = UserDefaults.standard.dictionary(forKey: seenKey) as? [String: Double]
        var seen = known ?? [:]
        for entry in page.recaps where seen[entry.browseId] == nil {
            seen[entry.browseId] = known == nil ? 0 : Date().timeIntervalSince1970
        }
        if seen != known { UserDefaults.standard.set(seen, forKey: seenKey) }
    }

    /// The Recap Home's badge shows: the best of those that are news now, or
    /// none, which is most of the year.
    static func fresh(in page: RecapPage, now: Date = Date()) -> RecapEntry? {
        let seen = UserDefaults.standard.dictionary(forKey: seenKey) as? [String: Double] ?? [:]
        let news = page.recaps.filter { entry in
            recapIsFresh(
                yearly: entry.yearly, year: entry.year,
                artName: entry.coverUrl.flatMap { URL(string: $0)?.lastPathComponent } ?? "",
                firstSeen: seen[entry.browseId].flatMap { $0 > 0 ? Date(timeIntervalSince1970: $0) : nil }, now: now
            )
        }
        let id = recapBadgeEntry(recaps: news.map { ($0.browseId, $0.year, $0.yearly) })
        return news.first { $0.browseId == id }
    }

    /// Every song of a Recap's playlist, in rank order — the first is the top
    /// song, the first five the top five. All continuation pages are walked;
    /// the result is cached per browse id for the session. A result is
    /// discarded when the account changed while it was in flight.
    func songs(for entry: RecapEntry) async throws -> [DetailPageModel.SongPayload] {
        let identity = PageSession.capture().identity
        if let cached = songCache[entry.browseId] { return cached }
        if let flight = songFlights[entry.browseId] {
            let songs = try await flight.value
            // Ignore the result if the account changed meanwhile.
            guard PageSession.capture().identity == identity else {
                throw CancellationError()
            }
            return songs
        }
        let task = Task { () -> [DetailPageModel.SongPayload] in
            var page = try await InnertubeDetail.shared.browse(browseId: entry.browseId, force: true)
            var songs = page.songs
            while let token = page.continuation, !token.isEmpty {
                page = try await InnertubeDetail.shared.more(token: token)
                songs.append(contentsOf: page.songs)
            }
            return songs
        }
        songFlights[entry.browseId] = task
        do {
            let songs = try await task.value
            // Ignore the result if the account changed meanwhile.
            guard PageSession.capture().identity == identity else {
                songFlights.removeValue(forKey: entry.browseId)
                throw CancellationError()
            }
            songCache[entry.browseId] = songs
            songFlights.removeValue(forKey: entry.browseId)
            return songs
        } catch {
            songFlights.removeValue(forKey: entry.browseId)
            throw error
        }
    }

    /// Drops everything held for the previous account. Called when the session
    /// epoch changes.
    func reset() {
        loadTask?.cancel()
        loadTask = nil
        page = nil
        playlists = nil
        loading = false
        error = nil
        loadedIdentity = nil
        loadedAt = nil
        songCache.removeAll()
        songFlights.removeAll()
    }
}
