import SwiftUI
import BitChordShared

/// Import a Spotify playlist, matched track by track to YouTube Music.
///
/// The work happens in `SpotifyImportBridge`: this screen pastes a link (or
/// picks one of the account's playlists when its `sp_dc` cookie is set), shows
/// each row as it is decided, and creates the playlist from the rows that
/// matched. Rows that only *might* be right are shown with what was found, so
/// they can be judged rather than silently dropped — the import takes the clear
/// matches and says how many it left out.
struct SpotifyImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(AuthController.self) private var auth
    @Environment(ToastCenter.self) private var toast

    /// When opened from the Spotify library browser, the playlist to load
    /// straight away instead of waiting for a pasted link.
    var initialPlaylistId: String? = nil
    var initialName: String? = nil

    @State private var link = ""
    @State private var playlists: [SpotifyPlaylistsPayload.Item] = []
    @State private var playlist: SpotifyPlaylistPayload?
    @State private var rows: [SpotifyImportRow] = []
    @State private var phase: Phase = .idle
    @State private var error: String?
    @State private var creating = false
    @State private var downloading = false
    /// The language preference for matching, from upstream's IMPORT_LANGUAGES.
    /// "No Preference" and "Multilingual" both mean the search runs unfiltered.
    @State private var selectedLanguage = "No Preference"
    @State private var customLanguage = ""
    /// Identifies the import in progress. A newer load replaces it, and results
    /// from the old one are dropped instead of overwriting the new list.
    @State private var runID = UUID()

    private static let languagePreferences = [
        "Tamil", "Telugu", "Kannada", "Malayalam", "Hindi",
        "English", "Punjabi", "Marathi", "Bengali", "Bhojpuri", "Gujarati",
        "Multilingual", "No Preference", "Manual / Other",
    ]

    /// The stored names are English because the search uses them; this is how
    /// one is shown, in the language the app is running in.
    private static func languageTitle(_ name: String) -> String {
        switch name {
        case "Multilingual": return String(localized: "Multilingual")
        case "No Preference": return String(localized: "No Preference")
        case "Manual / Other": return String(localized: "Other…")
        default:
            let codes = [
                "Tamil": "ta", "Telugu": "te", "Kannada": "kn", "Malayalam": "ml", "Hindi": "hi",
                "English": "en", "Punjabi": "pa", "Marathi": "mr", "Bengali": "bn",
                "Bhojpuri": "bho", "Gujarati": "gu",
            ]
            return codes[name].flatMap { Locale.current.localizedString(forLanguageCode: $0) }?
                .localizedCapitalized ?? name
        }
    }

    private var effectiveLanguage: String? {
        let trimmed: String
        if selectedLanguage == "Manual / Other" {
            trimmed = customLanguage.trimmingCharacters(in: .whitespacesAndNewlines)
        } else {
            trimmed = selectedLanguage
        }
        if trimmed.isEmpty { return nil }
        if trimmed.lowercased() == "no preference" { return nil }
        if trimmed.lowercased() == "multilingual" { return nil }
        return trimmed
    }

    private enum Phase: Equatable {
        case idle
        case loadingPlaylists
        case loadingPlaylist
        case matching
    }

    private var hasCookie: Bool {
        !PlatformSettings.shared.getString(key: "spotify_spdc_token", default: "").isEmpty
    }

    private var matchedRows: [SpotifyImportRow] { rows.filter { $0.status == .matched } }
    private var settledRows: Int { rows.filter { $0.status != .waiting && $0.status != .searching }.count }

    /// Whether a load or a match is in flight: nothing that starts another one
    /// may be used until it finishes.
    private var busy: Bool { phase == .loadingPlaylist || phase == .matching }

    var body: some View {
        NavigationStack {
            content
                .navigationTitle("Import from Spotify")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Cancel") { dismiss() }
                    }
                    ToolbarItem(placement: .confirmationAction) {
                        // Signed in, the import creates the playlist on the
                        // account. Signed out, matching still works and the
                        // save is device-local — upstream's "saved on this
                        // device" (spotify_import_description_local).
                        if auth.signedIn {
                            Button(createTitle) { Task { await create() } }
                                .disabled(matchedRows.isEmpty || creating || phase == .matching)
                        } else {
                            Button(saveTitle) { saveLocally() }
                                .disabled(matchedRows.isEmpty || phase == .matching)
                        }
                    }
                }
        }
        .task {
            await loadPlaylistsIfPossible()
            if let initialPlaylistId {
                await load(input: initialPlaylistId)
            }
        }
        #if os(macOS)
        .frame(minWidth: 560, minHeight: 520)
        #endif
    }

    private var createTitle: String {
        if creating { return String(localized: "Creating…") }
        return String(localized: "Create Playlist (\(matchedRows.count))")
    }

    private var saveTitle: String {
        String(localized: "Save on This Device (\(matchedRows.count))")
    }

    // MARK: - Content

    @ViewBuilder
    private var content: some View {
        List {
            Section {
                TextField("Paste a Spotify playlist link", text: $link)
                    .disabled(busy)
                    #if os(iOS)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                    #endif
                Button("Load Playlist") { Task { await load(input: link) } }
                    .disabled(link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || busy)
            } footer: {
                if hasCookie {
                    Text("Paste the share link, or pick one of your playlists below.")
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("Paste a public share link. Adding the sp_dc cookie in Settings › Spotify Canvas also lists your own playlists and imports private ones.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if hasCookie, phase == .loadingPlaylists {
                Section { ProgressView() }
            } else if !playlists.isEmpty {
                Section("Your Spotify playlists") {
                    ForEach(playlists) { item in
                        Button {
                            Task { await load(input: item.id) }
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name).lineLimit(1)
                                Text(item.trackCount == 1 ? "1 track" : "\(item.trackCount) tracks")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .buttonStyle(.plain)
                    }
                    .disabled(busy)
                }
            }

            // Language preference, from upstream's SpotifyImportAlert. A
            // choice narrows the YouTube Music search and vetoes candidates
            // tagged with a different language; "No Preference" leaves the
            // search exactly as it was.
            Section {
                Picker("Language", selection: $selectedLanguage) {
                    ForEach(Self.languagePreferences, id: \.self) { lang in
                        Text(Self.languageTitle(lang)).tag(lang)
                    }
                }
                .disabled(busy)
                if selectedLanguage == "Manual / Other" {
                    TextField("Language name", text: $customLanguage)
                        .disabled(busy)
                        #if os(iOS)
                        .textInputAutocapitalization(.words)
                        #endif
                }
            } header: {
                Text("Language preference")
            } footer: {
                Text("Used when matching tracks to YouTube Music. Pick the language the playlist is in, or leave it on No Preference.")
                    .fixedSize(horizontal: false, vertical: true)
            }

            if let playlist {
                Section {
                    ForEach(rows) { row in
                        SpotifyImportRowView(row: row)
                    }
                } header: {
                    HStack {
                        Text(playlist.name)
                        Spacer()
                        if phase == .matching {
                            Text("\(settledRows) of \(rows.count)")
                                .monospacedDigit()
                        }
                    }
                } footer: {
                    if phase == .matching {
                        Text("Matching \(rows.count) tracks to YouTube Music…")
                    } else if rows.count > matchedRows.count {
                        Text("\(matchedRows.count) of \(rows.count) tracks will be imported. The rest are shown as a choice or missing and are left out.")
                    }
                }
            }

            if let error {
                Section {
                    Text(error).foregroundStyle(.red)
                }
            }

            // The deliberate local save, next to the account create: upstream's
            // local-fallback as a choice rather than an accident.
            if auth.signedIn, !rows.isEmpty {
                Section {
                    Button {
                        saveLocally()
                    } label: {
                        Label("Save on This Device Instead", systemImage: "internaldrive")
                    }
                    .disabled(matchedRows.isEmpty || phase == .matching)
                } footer: {
                    Text("Kept in this app only — not created on your YouTube Music account.")
                }
            }

            // Download All: every matched row queued for offline, the same
            // action upstream's detail page offers on any playlist.
            if !matchedRows.isEmpty {
                Section {
                    Button {
                        Task { await downloadAll() }
                    } label: {
                        if downloading {
                            HStack {
                                ProgressView().controlSize(.small)
                                Text("Downloading…")
                            }
                        } else {
                            Label(
                                matchedRows.count == 1 ? "Download All (1)" : "Download All (\(matchedRows.count))",
                                systemImage: "arrow.down.circle"
                            )
                        }
                    }
                    .disabled(downloading || phase == .matching)
                } footer: {
                    Text("Queues every matched track for offline listening.")
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.inset)
        #endif
    }

    // MARK: - Work

    private func loadPlaylistsIfPossible() async {
        guard auth.signedIn, hasCookie, playlists.isEmpty else { return }
        phase = .loadingPlaylists
        defer { phase = .idle }
        guard let payload = await fetchPlaylists() else { return }
        playlists = payload
    }

    private func load(input: String) async {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        // A load replaces whatever was in flight: the token changes first, so any
        // older fetch or match that lands afterwards sees it is stale and stops.
        let run = UUID()
        runID = run
        error = nil
        phase = .loadingPlaylist
        guard let loaded = await fetchPlaylist(trimmed) else {
            if runID == run { phase = .idle }
            return
        }
        guard runID == run else { return }
        playlist = loaded
        link = trimmed
        // The row's id is its position in the playlist, not its text: a playlist
        // may list the same song twice, and each occurrence is its own row.
        rows = loaded.tracks.enumerated().map { index, track in
            SpotifyImportRow(
                id: "\(loaded.id)#\(index)",
                title: track.title, artists: track.artists, durationMs: track.durationMs
            )
        }
        await matchAll(run: run)
    }

    /// Matches the rows a few at a time, so the list fills in as it goes instead
    /// of arriving all at once at the end.
    ///
    /// `run` is the import this pass belongs to. Every result and every phase
    /// change is checked against it, so a playlist that replaces this one mid
    /// search neither gains these rows nor has its phase cleared by them.
    private func matchAll(run: UUID) async {
        guard !rows.isEmpty else { return }
        phase = .matching
        let language = effectiveLanguage
        let tracks = rows.map { (id: $0.id, title: $0.title, artists: $0.artists, durationMs: $0.durationMs) }
        await withTaskGroup(of: (String, SpotifyMatchResult).self) { group in
            var next = 0
            let width = 3
            func addTask() {
                guard next < tracks.count else { return }
                let track = tracks[next]
                next += 1
                group.addTask {
                    (track.id, await fetchMatch(track.title, track.artists, track.durationMs, language: language))
                }
            }
            for _ in 0..<min(width, tracks.count) { addTask() }
            for await (id, result) in group {
                guard runID == run else { return }
                apply(result, to: id)
                addTask()
            }
        }
        guard runID == run else { return }
        phase = .idle
    }

    private func apply(_ result: SpotifyMatchResult, to id: String) {
        guard let index = rows.firstIndex(where: { $0.id == id }) else { return }
        switch result {
        case .failure(let message):
            rows[index].status = .missing
            rows[index].detail = message
        case .success(let match):
            switch match.status {
            case "MATCHED":
                rows[index].status = .matched
                rows[index].videoId = match.videoId
                rows[index].matchedTitle = match.title
                rows[index].matchedArtist = match.artist
                rows[index].matchedDurationText = match.durationText
                rows[index].thumbnailUrl = match.thumbnailUrl
                rows[index].detail = nil
            case "AMBIGUOUS":
                rows[index].status = .ambiguous
                rows[index].matchedTitle = match.title
                rows[index].matchedArtist = match.artist
                rows[index].detail = String(localized: "Close, but not certain")
            default:
                rows[index].status = .missing
                rows[index].detail = nil
            }
        }
    }

    private func create() async {
        guard !matchedRows.isEmpty else { return }
        creating = true
        defer { creating = false }
        let name = playlist?.name ?? String(localized: "Spotify import")
        let ids = matchedRows.compactMap(\.videoId)
        let failure = await withCheckedContinuation { (cont: CheckedContinuation<String?, Never>) in
            SpotifyImportBridge.shared.createPlaylist(
                name: name, privacy: "PRIVATE", videoIds: ids,
                callback: BridgeCallback { json, message in
                    if let json,
                       let data = json.data(using: .utf8),
                       let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       object["playlistId"] is String {
                        cont.resume(returning: nil)
                    } else {
                        cont.resume(returning: message ?? String(localized: "The playlist could not be created."))
                    }
                }
            )
        }
        if let failure {
            error = failure
        } else {
            NotificationCenter.default.post(name: .libraryPlaylistsChanged, object: nil)
            toast.show(String(localized: "Imported “\(name)” with \(ids.count) of \(rows.count) tracks"))
            dismiss()
        }
    }

    /// The device-local save, on the same store the file import writes. A
    /// MATCHED row carries its YouTube identity; anything else — ambiguous,
    /// missing — stays the Spotify track it was, named for the song pasted,
    /// not for a guess it may not be.
    private func saveLocally() {
        guard let playlist else { return }
        let tracks = rows.map { row in
            let matched = row.status == .matched
            return ImportedPlaylistTrack(
                id: row.id,
                title: matched ? (row.matchedTitle ?? row.title) : row.title,
                artist: matched ? (row.matchedArtist ?? row.artists) : row.artists,
                sourceTitle: row.title,
                sourceArtist: row.artists,
                album: nil,
                durationText: (matched ? row.matchedDurationText : nil) ?? Self.durationText(row.durationMs),
                videoId: row.videoId,
                thumbnailUrl: row.thumbnailUrl
            )
        }
        do {
            _ = try ImportedPlaylistStore.shared.save(
                title: playlist.name, sourceName: "Spotify", tracks: tracks
            )
            NotificationCenter.default.post(name: .libraryPlaylistsChanged, object: nil)
            toast.show(String(localized: "Saved “\(playlist.name)” on this device with \(matchedRows.count) of \(rows.count) tracks"))
            dismiss()
        } catch {
            self.error = error.localizedDescription
        }
    }

    private static func durationText(_ ms: Int64) -> String? {
        guard ms > 0 else { return nil }
        let totalSeconds = Int(ms / 1000)
        return String(format: "%d:%02d", totalSeconds / 60, totalSeconds % 60)
    }

    /// Queues every matched row for offline download, the same action upstream's
    /// detail page offers on any playlist. Rows that did not match have no
    /// YouTube identity to download, so they are skipped rather than failing.
    private func downloadAll() async {
        guard !matchedRows.isEmpty else { return }
        downloading = true
        defer { downloading = false }
        var started = 0
        var skipped = 0
        for row in matchedRows {
            guard let videoId = row.videoId else { skipped += 1; continue }
            let entry = QueueEntry.youtube(
                videoId: videoId,
                title: row.matchedTitle ?? row.title,
                artist: row.matchedArtist ?? row.artists,
                thumbnailUrl: row.thumbnailUrl,
                durationText: row.matchedDurationText ?? Self.durationText(row.durationMs),
            )
            switch DownloadStore.shared.download(entry) {
            case .started: started += 1
            case .alreadyExists: skipped += 1
            case .blockedByWifiOnly:
                toast.show(String(localized: "Downloads are limited to Wi-Fi. Turn that off in Settings to use mobile data."), kind: .failure)
                return
            case .ignoredLocalTrack: skipped += 1
            }
        }
        if started > 0 {
            toast.show(String(localized: "Downloading \(started) of \(matchedRows.count) tracks"))
        } else {
            toast.show(String(localized: "All \(matchedRows.count) tracks are already downloading or downloaded"), kind: .info)
        }
    }

    // MARK: - Bridge

    private func fetchPlaylists() async -> [SpotifyPlaylistsPayload.Item]? {
        await withCheckedContinuation { (cont: CheckedContinuation<[SpotifyPlaylistsPayload.Item]?, Never>) in
            SpotifyImportBridge.shared.playlists(callback: BridgeCallback { json, message in
                if let json, let payload = SpotifyPlaylistsPayload.decode(json) {
                    cont.resume(returning: payload.playlists)
                } else {
                    cont.resume(returning: nil)
                    _ = message
                }
            })
        }
    }

    private func fetchPlaylist(_ input: String) async -> SpotifyPlaylistPayload? {
        await withCheckedContinuation { (cont: CheckedContinuation<SpotifyPlaylistPayload?, Never>) in
            SpotifyImportBridge.shared.playlist(input: input, callback: BridgeCallback { json, message in
                if let json, let payload = SpotifyPlaylistPayload.decode(json) {
                    cont.resume(returning: payload)
                } else {
                    Task { @MainActor in self.error = message ?? String(localized: "That playlist could not be read.") }
                    cont.resume(returning: nil)
                }
            })
        }
    }

    private func fetchMatch(_ title: String, _ artists: String, _ durationMs: Int64, language: String?) async -> SpotifyMatchResult {
        await withCheckedContinuation { (cont: CheckedContinuation<SpotifyMatchResult, Never>) in
            SpotifyImportBridge.shared.match(
                title: title, artists: artists, durationMs: durationMs, language: language,
                callback: BridgeCallback { json, message in
                    if let json, let payload = SpotifyMatchPayload.decode(json) {
                        cont.resume(returning: .success(payload))
                    } else {
                        cont.resume(returning: .failure(message ?? String(localized: "Search failed.")))
                    }
                }
            )
        }
    }
}

// MARK: - Rows

struct SpotifyImportRow: Identifiable {
    enum Status {
        case waiting
        case searching
        case matched
        case ambiguous
        case missing
    }

    let id: String
    let title: String
    let artists: String
    let durationMs: Int64
    var status: Status = .waiting
    var videoId: String?
    var matchedTitle: String?
    var matchedArtist: String?
    var matchedDurationText: String?
    var thumbnailUrl: String?
    var detail: String?
}

private struct SpotifyImportRowView: View {
    let row: SpotifyImportRow

    var body: some View {
        HStack(spacing: 10) {
            statusGlyph
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 2) {
                Text(row.title).lineLimit(1)
                Text(row.artists).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                if let matched = row.matchedTitle, row.status != .matched {
                    Text(matched + (row.matchedArtist.map { " · \($0)" } ?? ""))
                        .font(.caption2)
                        .foregroundStyle(.orange)
                        .lineLimit(1)
                } else if let detail = row.detail, row.status == .missing {
                    Text(detail).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                }
            }
            Spacer(minLength: 8)
            Text(statusLabel)
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        switch row.status {
        case .waiting:
            Image(systemName: "circle.dotted").foregroundStyle(.tertiary)
        case .searching:
            ProgressView().controlSize(.small)
        case .matched:
            Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
        case .ambiguous:
            Image(systemName: "questionmark.circle.fill").foregroundStyle(.orange)
        case .missing:
            Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
        }
    }

    private var statusLabel: String {
        switch row.status {
        case .waiting: ""
        case .searching: String(localized: "Searching")
        case .matched: String(localized: "Matched")
        case .ambiguous: String(localized: "Maybe")
        case .missing: String(localized: "Not found")
        }
    }
}

// MARK: - Payloads

private struct SpotifyPlaylistsPayload: Decodable {
    struct Item: Decodable, Identifiable {
        let id: String
        let name: String
        let trackCount: Int
    }

    let playlists: [Item]

    static func decode(_ json: String) -> Self? {
        json.data(using: .utf8).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
}

private struct SpotifyPlaylistPayload: Decodable {
    struct Track: Decodable {
        let title: String
        let artists: String
        let durationMs: Int64
        let album: String?
    }

    let id: String
    let name: String
    let tracks: [Track]

    static func decode(_ json: String) -> Self? {
        json.data(using: .utf8).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
}

private struct SpotifyMatchPayload: Decodable {
    let status: String
    let videoId: String?
    let title: String?
    let artist: String?
    let durationText: String?
    let thumbnailUrl: String?
    let confidence: Double

    static func decode(_ json: String) -> Self? {
        json.data(using: .utf8).flatMap { try? JSONDecoder().decode(Self.self, from: $0) }
    }
}

private enum SpotifyMatchResult {
    case success(SpotifyMatchPayload)
    case failure(String)
}

/// The Kotlin bridge calls back off the main thread.
private final class BridgeCallback: SpotifyImportBridgeResultCallback {
    let handler: (String?, String?) -> Void

    init(_ handler: @escaping (String?, String?) -> Void) {
        self.handler = handler
    }

    func onResult(json: String?, message: String?) {
        handler(json, message)
    }
}
