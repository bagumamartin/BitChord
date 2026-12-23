import Foundation
import Observation
import BitChordShared
#if os(iOS)
import BackgroundTasks
#endif

/// Keeps downloaded playlists and Liked Music in step with their online
/// copies while the two settings are on — the port of upstream's
/// `PlaylistSync.kt`. The rules live in `DownloadSyncPolicy`; this actor only
/// reads pages and applies the decisions to `DownloadStore`.
///
/// Only ever adds: a song that left a playlist, was unliked, or was deleted by
/// hand keeps its file (and stays deleted), and a check that did not read
/// every page to its end is not recorded as successful, so an interrupted run
/// is simply due again at the next launch or foreground. One run at a time; a
/// trigger that arrives mid-run is coalesced into one follow-up.
@MainActor @Observable
final class DownloadSync {
    static let shared = DownloadSync()

    #if os(iOS)
    /// Declared in `BGTaskSchedulerPermittedIdentifiers` (project.yml); the
    /// two must match or the system never delivers the task.
    static let backgroundTaskIdentifier = "app.bitchord.download-sync"
    #endif

    /// A playlist with more new songs than `DownloadSyncPolicy.askAbove`
    /// waits here for the listener's answer instead of fetching.
    struct PendingApproval: Identifiable, Codable, Equatable {
        /// The collection's own record id (not the VL browse form).
        let browseId: String
        var title: String
        var newCount: Int
        /// Not Now holds until a later check finds more new songs than this.
        var dismissedCount: Int
        var id: String { browseId }
        var isHeld: Bool { newCount <= dismissedCount }
    }

    struct Settings {
        let playlists: Bool
        let liked: Bool
    }

    enum Mode: Equatable {
        /// Every downloaded playlist, then the whole of Liked Music.
        case full
        /// Upstream's quick look after a like: the newest page of Liked Music
        /// only, never stamped, and never retries a failed song.
        case likedOnly
    }

    private enum Outcome {
        case completed, partial, aborted, deferred
    }

    private let store: DownloadStore
    private let accountIdOverride: String?

    init(store: DownloadStore = .shared, accountId: String? = nil) {
        self.store = store
        self.accountIdOverride = accountId
    }

    /// Approvals waiting for the listener, per account. The Settings storage
    /// page and the Downloads manager draw their rows from this.
    private(set) var pendingApprovals: [PendingApproval] = []
    private var loadedAccount: String?

    private(set) var running = false
    private var pendingMode: Mode?
    private var runTask: Task<Bool, Never>?
    #if os(iOS)
    private var backgroundWorkTask: Task<Bool, Never>?
    #endif
    private var likedSettleTask: Task<Void, Never>?

    // MARK: - Triggers

    /// Funnels every trigger into the one live run task, so `handleBackground`
    /// always has the running work in hand to cancel. A trigger that arrives
    /// mid-run is coalesced: a launch or foreground is covered by the run
    /// itself, while an immediate one (a setting switched on, a like, an
    /// approval) earns a single follow-up. A trigger that arrives while the
    /// live task is already cancelled (backgrounded) still earns that
    /// follow-up — it must not be dropped on the floor.
    private func trigger(mode: Mode, immediate: Bool, interval: TimeInterval = DownloadSyncPolicy.catchUpInterval) {
        if running {
            let unwinding = runTask?.isCancelled == true
            if immediate || unwinding {
                if pendingMode == nil || mode == .full { pendingMode = mode }
            }
            return
        }
        runTask?.cancel()
        runTask = Task { await requestRun(mode: mode, immediate: immediate, interval: interval) }
    }

    func handleLaunch() {
        reloadPendingApprovals()
        scheduleBackgroundTask()
        trigger(mode: .full, immediate: false)
    }

    func handleForeground() {
        trigger(mode: .full, immediate: false)
    }

    /// The app went away: stop the run at its next checkpoint. Jobs already
    /// queued are durable in the store and resume on their own; whatever was
    /// not reached stays new for the next run. A follow-up queued before the
    /// backgrounding is stale and is cleared; one queued after it (a quick
    /// foreground) is honoured by the unwinding run.
    func handleBackground() {
        runTask?.cancel()
        #if os(iOS)
        backgroundWorkTask?.cancel()
        backgroundWorkTask = nil
        #endif
        pendingMode = nil
        likedSettleTask?.cancel()
        likedSettleTask = nil
    }

    /// A settings toggle changed. Switching either setting on earns an
    /// immediate check — turning it on was the ask — and the background task
    /// follows the settings.
    func settingsChanged(turnedOn: Bool) {
        let now = currentSettings
        if now.playlists || now.liked { scheduleBackgroundTask() } else { cancelBackgroundTask() }
        if turnedOn {
            trigger(mode: .full, immediate: true)
        }
    }

    /// A rating changed anywhere in the app. Only a new like matters, and the
    /// store's epoch cannot say which row moved, so — as upstream puts it — a
    /// rating read off the library counts too: the settled look costs one page
    /// at most and finds nothing new after an unlike.
    func ratingChanged() {
        guard currentSettings.liked else { return }
        likedSettleTask?.cancel()
        likedSettleTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(DownloadSyncPolicy.likedSettleDelay)) }
            catch { return }
            guard let self else { return }
            self.trigger(mode: .likedOnly, immediate: true)
        }
    }

    // MARK: - Approvals

    /// The row's Download button: fetch everything new now, without asking.
    func approve(recordId: String) {
        reloadPendingApprovals()
        pendingApprovals.removeAll { $0.browseId == recordId }
        savePendingApprovals()
        setApproved(recordId, true, account: currentAccountId)
        trigger(mode: .full, immediate: true)
    }

    /// The row's Not Now: hold until a later check finds more new songs than
    /// were dismissed.
    func dismiss(recordId: String) {
        reloadPendingApprovals()
        guard let i = pendingApprovals.firstIndex(where: { $0.browseId == recordId }) else { return }
        pendingApprovals[i].dismissedCount = pendingApprovals[i].newCount
        savePendingApprovals()
    }

    private func approvedRecords(_ account: String) -> Set<String> {
        let json = PlatformSettings.shared.getString(key: DownloadSyncPolicy.approvedKey(accountId: account), default: "")
        return (try? JSONDecoder().decode(Set<String>.self, from: Data(json.utf8))) ?? []
    }

    private func setApproved(_ recordId: String, _ approved: Bool, account: String) {
        var records = approvedRecords(account)
        guard approved ? records.insert(recordId).inserted : records.remove(recordId) != nil else { return }
        guard let data = try? JSONEncoder().encode(records) else { return }
        PlatformSettings.shared.putString(
            key: DownloadSyncPolicy.approvedKey(accountId: account), value: String(decoding: data, as: UTF8.self)
        )
    }

    private func reloadPendingApprovals() {
        let account = currentAccountId
        guard loadedAccount != account else { return }
        loadedAccount = account
        let json = PlatformSettings.shared.getString(
            key: DownloadSyncPolicy.pendingApprovalsKey(accountId: account), default: ""
        )
        pendingApprovals = (try? JSONDecoder().decode([PendingApproval].self, from: Data(json.utf8))) ?? []
    }

    private func savePendingApprovals() {
        guard let account = loadedAccount else { return }
        guard let data = try? JSONEncoder().encode(pendingApprovals),
              let json = String(data: data, encoding: .utf8) else { return }
        PlatformSettings.shared.putString(
            key: DownloadSyncPolicy.pendingApprovalsKey(accountId: account), value: json
        )
    }

    /// Records (or refreshes) an ask-above approval. A dismissal holds until
    /// the number of new songs grows past the dismissed count.
    private func recordPendingApproval(recordId: String, title: String, newCount: Int) {
        reloadPendingApprovals()
        if let i = pendingApprovals.firstIndex(where: { $0.browseId == recordId }) {
            guard newCount > pendingApprovals[i].dismissedCount else { return }
            pendingApprovals[i].newCount = newCount
            pendingApprovals[i].title = title
        } else {
            pendingApprovals.append(PendingApproval(browseId: recordId, title: title, newCount: newCount, dismissedCount: 0))
        }
        savePendingApprovals()
    }

    private func clearPendingApproval(recordId: String) {
        reloadPendingApprovals()
        guard pendingApprovals.contains(where: { $0.browseId == recordId }) else { return }
        pendingApprovals.removeAll { $0.browseId == recordId }
        savePendingApprovals()
    }

    // MARK: - The run

    /// Runs a check and answers whether it stamped a successful full check.
    @discardableResult
    func requestRun(mode: Mode, immediate: Bool, interval: TimeInterval = DownloadSyncPolicy.catchUpInterval) async -> Bool {
        if running {
            if immediate || runTask?.isCancelled == true {
                if pendingMode == nil || mode == .full { pendingMode = mode }
            }
            return false
        }
        reloadPendingApprovals()
        var nextMode = mode
        var nextImmediate = immediate
        var nextInterval = interval
        var stampedAny = false
        while true {
            let account = currentAccountId
            guard nextImmediate || !approvedRecords(account).isEmpty
                    || isDue(accountId: account, interval: nextInterval) else { return stampedAny }
            running = true
            let stamped = await runCheck(mode: nextMode, account: account)
            running = false
            stampedAny = stampedAny || stamped
            if Task.isCancelled {
                // This task is dying (backgrounded). Hand a follow-up queued
                // after the cancellation to a fresh task so it is not lost.
                if let pending = pendingMode {
                    pendingMode = nil
                    runTask = Task { await requestRun(mode: pending, immediate: true) }
                }
                return stampedAny
            }
            guard let pending = pendingMode else { return stampedAny }
            pendingMode = nil
            nextMode = pending
            nextImmediate = true
        }
    }

    private func runCheck(mode: Mode, account: String) async -> Bool {
        defer { scheduleBackgroundTask() }
        await store.waitUntilReady()
        let generation = PageSession.generation()
        let settings = currentSettings
        guard settings.playlists || settings.liked else { return false }
        guard runGatePasses() else { return false }
        let approvedAtStart = approvedRecords(account)
        var complete = true

        if mode == .full && settings.playlists {
            playlistLoop: for owner in store.collections {
                guard continueRun(account: account, generation: generation, setting: \.playlists) else { complete = false; break }
                guard let recordId = owner.browseId,
                      let browseId = DownloadSyncPolicy.browseForm(of: recordId) else { continue }
                // Liked Music has its own pass below while that setting is on.
                if settings.liked && DownloadSyncPolicy.isLikedMusic(recordId) { continue }
                // The record keeps its own id; the VL form only browses.
                switch await syncCollection(recordId: recordId, browseId: browseId, title: owner.title,
                                            newestPageOnly: false, createIfMissing: false, setting: \.playlists,
                                            retryFailed: true, account: account, generation: generation) {
                case .completed, .deferred:
                    break
                case .partial:
                    complete = false
                case .aborted:
                    complete = false
                    break playlistLoop
                }
            }
        }

        if settings.liked {
            if continueRun(account: account, generation: generation, setting: \.liked) {
                // Liked Music may be filed under LM or VLLM; keep the record's
                // own id and browse the VL form.
                let existing = store.collections.first { DownloadSyncPolicy.isLikedMusic($0.browseId) }
                let recordId = existing?.browseId ?? DownloadSyncPolicy.likedMusicBrowseId
                // Only the first fill may create the record, and the decision
                // is made once, here — a record that vanishes mid-run stays gone.
                let createIfMissing = existing == nil
                // Turning the setting on was the ask, however many launches it takes.
                if createIfMissing { setApproved(recordId, true, account: account) }
                let newestOnly = mode == .likedOnly && existing != nil
                let title = existing?.title ?? store.savedTitle(for: recordId) ?? String(localized: "Liked Music")
                switch await syncCollection(recordId: recordId, browseId: DownloadSyncPolicy.likedMusicBrowseId,
                                            title: title, newestPageOnly: newestOnly,
                                            createIfMissing: createIfMissing,
                                            setting: \.liked,
                                            retryFailed: mode == .full,
                                            account: account, generation: generation) {
                case .completed, .deferred:
                    break
                case .partial, .aborted:
                    complete = false
                }
            } else {
                complete = false
            }
        }

        // Only a full check that read every list to its end is stamped, so one
        // that failed partway is due again the next time the app opens.
        if mode == .full && complete {
            // Whatever is left names a collection that is no longer here.
            for recordId in approvedAtStart { setApproved(recordId, false, account: account) }
            PlatformSettings.shared.putLong(
                key: DownloadSyncPolicy.lastSuccessKey(accountId: account),
                value: Int64(Date().timeIntervalSince1970)
            )
            return true
        }
        return false
    }

    /// Reads one collection's online copy — every page unless `newestPageOnly`
    /// — and files what is new under its downloaded record, in batches.
    private func syncCollection(recordId: String, browseId: String, title: String, newestPageOnly: Bool,
                                createIfMissing: Bool, setting: KeyPath<Settings, Bool>, retryFailed: Bool,
                                account: String, generation: Int64) async -> Outcome {
        var payloads: [DetailPageModel.SongPayload] = []
        var seenIDs: Set<String> = []
        var cover: String?
        var complete = true

        do {
            let first = try await InnertubeDetail.shared.browse(browseId: browseId, force: true)
            cover = first.thumbnailUrl
            appendSongs(first.songs, to: &payloads, seen: &seenIDs)
            var continuation = first.continuation
            var seenTokens: Set<String> = []
            while !newestPageOnly, let token = continuation, !token.isEmpty {
                guard continueRun(account: account, generation: generation, setting: setting) else { return .aborted }
                // A repeated token is a broken feed: stop, and do not claim
                // the list was read to its end.
                guard seenTokens.insert(token).inserted else { complete = false; break }
                try? await Task.sleep(for: .milliseconds(Int(DownloadSyncPolicy.pagePause * 1000)))
                let extra: DetailPageModel
                do { extra = try await InnertubeDetail.shared.more(token: token) }
                catch { complete = false; break }
                let before = seenIDs.count
                appendSongs(extra.songs, to: &payloads, seen: &seenIDs)
                // A page with nothing new is a feed that looped back on itself
                // with a token still attached, not one with more to give.
                if seenIDs.count == before { break }
                continuation = extra.continuation
            }
        } catch {
            // Whatever came before the failure is still worth acting on: a
            // check only ever adds. It just is not stamped as successful.
            complete = false
        }
        guard continueRun(account: account, generation: generation, setting: setting) else { return .aborted }

        let entries = payloads.map { $0.asEntry(fallbackArt: cover) }
        let snapshot = store.syncSnapshot(browseId: recordId, entries: entries)
        let candidates = snapshot.candidates.map {
            DownloadSyncPolicy.Candidate(entryKey: $0.entryKey, state: policyState($0.state), requestId: $0.requestId)
        }
        let planned = DownloadSyncPolicy.plan(candidates: candidates,
                                              knownEntryKeys: snapshot.knownEntryKeys,
                                              removedEntryKeys: snapshot.removedEntryKeys,
                                              retryFailed: retryFailed)

        // Upstream's ASK_ABOVE: never fetch more than 50 new songs for one
        // playlist without an approval — except the first Liked Music fill,
        // which was asked for by turning the setting on. Nothing is queued or
        // filed while the approval waits; upstream still stamps the check.
        let fetchable = DownloadSyncPolicy.fetchCount(of: planned)
        if fetchable > DownloadSyncPolicy.askAbove && !approvedRecords(account).contains(recordId) {
            recordPendingApproval(recordId: recordId, title: snapshot.title ?? title, newCount: fetchable)
            return .deferred
        }
        clearPendingApproval(recordId: recordId)

        let actionable = planned.indices.filter { planned[$0].action != .ignore }
        // On a complete read the record takes the online listing's order.
        let listingOrder: [String]? = complete ? snapshot.candidates.map { $0.entryKey } : nil
        var mayCreate = createIfMissing
        for range in DownloadSyncPolicy.batchRanges(count: actionable.count, size: DownloadSyncPolicy.batchSize) {
            guard continueRun(account: account, generation: generation, setting: setting) else { return .aborted }
            var batch: [DownloadStore.SyncPlannedEntry] = []
            for position in range {
                let row = actionable[position]
                let plan = planned[row]
                let action: DownloadStore.SyncAction
                switch plan.action {
                case .joinRecord: action = .joinRecord
                case .enqueue: action = .enqueue
                case .retry: action = .retry
                case .ignore: continue
                }
                batch.append(DownloadStore.SyncPlannedEntry(entry: entries[row], entryKey: plan.entryKey,
                                                             requestId: plan.requestId, action: action))
            }
            let queued = store.applySyncEntries(browseId: recordId, title: snapshot.title ?? title,
                                                planned: batch, createIfMissing: mayCreate,
                                                listingOrder: listingOrder)
            // The create permission is spent after the first batch: a record
            // that vanishes now was deleted mid-run and stays gone.
            mayCreate = false
            guard let queued else { setApproved(recordId, false, account: account); return .completed }
            // Let the batch drain before the next one piles on, so the queue
            // stays modest however long the listing is.
            if !queued.isEmpty {
                guard await waitForBatch(queued, account: account, generation: generation, setting: setting) else { return .aborted }
            }
        }
        // A quick look saw one page, so it cannot say the whole fill is done.
        if complete && !newestPageOnly { setApproved(recordId, false, account: account) }
        return complete ? .completed : .partial
    }

    private func appendSongs(_ songs: [DetailPageModel.SongPayload],
                             to payloads: inout [DetailPageModel.SongPayload], seen: inout Set<String>) {
        for song in songs where seen.insert(song.videoId).inserted { payloads.append(song) }
    }

    /// Waits for a batch's jobs to settle (saved or failed). Returns false
    /// when the run should stop: backgrounded, account changed, network or
    /// disk no longer allowing, settings off.
    private func waitForBatch(_ ids: [String], account: String, generation: Int64, setting: KeyPath<Settings, Bool>) async -> Bool {
        while true {
            guard continueRun(account: account, generation: generation, setting: setting) else { return false }
            let active = ids.contains { id in
                store.jobs.contains { $0.id == id && ($0.status == .queued || $0.status == .running) }
            }
            if !active { return true }
            do { try await Task.sleep(for: .seconds(2)) }
            catch { return false }
        }
    }

    // MARK: - Gates

    private func continueRun(account: String, generation: Int64, setting: KeyPath<Settings, Bool>) -> Bool {
        if Task.isCancelled { return false }
        // An account switch or sign-out mid-run voids the run: the pages read
        // so far belong to the previous account.
        if PageSession.generation() != generation { return false }
        if currentAccountId != account { return false }
        // The switch that started this pass was turned off.
        guard currentSettings[keyPath: setting] else { return false }
        return runGatePasses()
    }

    private func runGatePasses() -> Bool {
        DownloadSyncPolicy.mayRun(
            playlistsEnabled: currentSettings.playlists,
            likedEnabled: currentSettings.liked,
            wifiOnly: PlatformSettings.shared.getBoolean(key: "wifi_only_downloads", default: true),
            metered: NetworkQuality.shared.metered,
            connected: NetworkQuality.shared.connected,
            offlineMode: OfflinePlaybackPolicy.isEnabled,
            lowPowerMode: lowPowerMode,
            freeDiskBytes: freeDiskBytes()
        )
    }

    /// Upstream requires the battery not low; iOS says so with Low Power Mode.
    private var lowPowerMode: Bool {
        #if os(iOS)
        ProcessInfo.processInfo.isLowPowerModeEnabled
        #else
        false
        #endif
    }

    private func freeDiskBytes() -> Int64? {
        (try? FileManager.default.attributesOfFileSystem(forPath: NSHomeDirectory()))?[.systemFreeSize] as? Int64
    }

    private func isDue(accountId: String, interval: TimeInterval) -> Bool {
        let seconds = PlatformSettings.shared.getLong(
            key: DownloadSyncPolicy.lastSuccessKey(accountId: accountId), default: 0
        )
        let last = seconds > 0 ? Date(timeIntervalSince1970: TimeInterval(seconds)) : nil
        return DownloadSyncPolicy.isDue(lastSuccess: last, now: Date(), interval: interval)
    }

    // MARK: - State readers

    private var currentSettings: Settings {
        Settings(
            playlists: PlatformSettings.shared.getBoolean(key: DownloadSyncPolicy.playlistsSettingKey, default: false),
            liked: PlatformSettings.shared.getBoolean(key: DownloadSyncPolicy.likedSongsSettingKey, default: false)
        )
    }

    private var currentAccountId: String {
        accountIdOverride ?? AccountStore.shared.activeAccount()?.accountId ?? "guest"
    }

    private func policyState(_ state: DownloadStore.SyncEntryState) -> DownloadSyncPolicy.EntryState {
        switch state {
        case .saved: return .saved
        case .queued: return .queued
        case .running: return .running
        case .failed: return .failed
        case .none: return .none
        }
    }

    // MARK: - iOS background task

    #if os(iOS)
    private static var backgroundTaskRegistered = false

    /// Called once from the app's init, before launching finishes: the system
    /// only delivers a task whose handler was registered in time.
    static func registerBackgroundTask() {
        guard !backgroundTaskRegistered else { return }
        backgroundTaskRegistered = true
        BGTaskScheduler.shared.register(forTaskWithIdentifier: backgroundTaskIdentifier, using: nil) { task in
            Task { @MainActor in
                DownloadSync.shared.handleBackgroundTask(task)
            }
        }
    }

    private func handleBackgroundTask(_ task: BGTask) {
        let completion = BackgroundTaskCompletion(task: task)
        task.expirationHandler = { [weak self] in
            Task { @MainActor in
                self?.handleBackground()
                completion.complete(success: false)
            }
        }
        let work = Task { [weak self] () -> Bool in
            guard let self else { completion.complete(success: false); return false }
            var outcome = false
            if running, let live = runTask {
                // Wait for the in-flight run instead of completing at once:
                // completing now would let iOS suspend the app mid-run.
                outcome = await live.value
                if Task.isCancelled { completion.complete(success: false); return false }
            }
            guard !Task.isCancelled else { completion.complete(success: false); return false }
            if !outcome {
                outcome = await requestRun(mode: .full, immediate: true,
                                           interval: DownloadSyncPolicy.backgroundPeriod)
            }
            scheduleBackgroundTask()
            completion.complete(success: outcome)
            return outcome
        }
        if running {
            backgroundWorkTask?.cancel()
            backgroundWorkTask = work
        } else {
            runTask?.cancel()
            runTask = work
        }
    }
    #endif

    /// Re-arms the background check on its twelve-hour period. iOS decides
    /// when — and whether — it actually runs, which is what the setting's
    /// description says; the launch and foreground hooks are the reliable half.
    func scheduleBackgroundTask() {
        #if os(iOS)
        guard currentSettings.playlists || currentSettings.liked else {
            cancelBackgroundTask()
            return
        }
        let request = BGProcessingTaskRequest(identifier: Self.backgroundTaskIdentifier)
        request.requiresNetworkConnectivity = true
        request.earliestBeginDate = Date().addingTimeInterval(DownloadSyncPolicy.backgroundPeriod)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskIdentifier)
        do { try BGTaskScheduler.shared.submit(request) }
        catch { PlaybackDebugLog.shared.record("download sync background task not scheduled: \(error)") }
        #endif
    }

    func cancelBackgroundTask() {
        #if os(iOS)
        BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: Self.backgroundTaskIdentifier)
        #endif
    }
}

#if os(iOS)
/// Calls `setTaskCompleted` exactly once, however the task ends — including
/// after expiration, where the system still expects the call — and reports
/// the run's real outcome rather than an unconditional success.
private final class BackgroundTaskCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false
    private let task: BGTask

    init(task: BGTask) { self.task = task }

    func complete(success: Bool) {
        lock.lock()
        if done { lock.unlock(); return }
        done = true
        lock.unlock()
        task.setTaskCompleted(success: success)
    }
}
#endif
