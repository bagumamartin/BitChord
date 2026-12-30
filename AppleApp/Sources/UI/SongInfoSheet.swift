import SwiftUI
import BitChordShared

/// One row of a song's credits: the role ("Written by") and the names it
/// credits. Port of upstream `SongCredit`.
struct SongCredit: Identifiable, Hashable {
    let role: String
    let names: [String]

    var id: String { role }
    var text: String { names.joined(separator: ", ") }
}

/// What YouTube says about one upload, loaded only when asked for. Port of
/// upstream `SongInfo`: the counts belong to this exact upload, never to a
/// search match, which is why they are fetched here rather than read off a row.
struct SongInfo {
    var album: String?
    var releaseDate: String?
    var views: String?
    var likes: String?
    var comments: String?
    var credits: [SongCredit] = []
    var failed = false
}

/// Raised from song menus, whose content is torn down the moment an item is
/// tapped — the same problem `ToastCenter.trackLogEntry` exists for. The entry
/// rides this presenter and whichever of the app's screens hosts
/// `songInfoSheetHost()` shows the sheet; a host that is not in the hierarchy
/// yet simply presents it when it next appears.
@Observable
final class SongInfoPresenter {
    static let shared = SongInfoPresenter()
    private(set) var entry: QueueEntry?

    private init() {}

    func show(_ entry: QueueEntry) { self.entry = entry }
    func dismiss() { entry = nil }
}

extension View {
    /// Hosts the song-info sheet for menus raised anywhere under this view.
    /// Song menus are ephemeral, so the sheet hangs here rather than off a
    /// menu item — see `SongInfoPresenter`.
    func songInfoSheetHost(active: Bool = true) -> some View {
        sheet(item: Binding(
            get: { active ? SongInfoPresenter.shared.entry : nil },
            set: { if active && $0 == nil { SongInfoPresenter.shared.dismiss() } }
        )) { entry in
            SongInfoSheet(entry: entry).toastHost()
        }
    }
}

/// The "Song Info" sheet: the upload's own counts and its credits — who
/// performed, wrote and produced it. Port of upstream `SongInfoDialog`, which
/// draws the same UIAlertController-shaped card; here it is a plain sheet,
/// the idiom every other info panel in the app already uses (`TrackLogSheet`).
struct SongInfoSheet: View {
    let entry: QueueEntry
    @Environment(\.dismiss) private var dismiss
    @State private var info: SongInfo?
    @State private var loading = true
    @State private var attempt = 0

    var body: some View {
        NavigationStack {
            Group {
                if loading {
                    VStack(spacing: 12) {
                        ProgressView()
                        Text("Loading song info…")
                            .font(.callout)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let info {
                    content(info)
                } else {
                    ContentUnavailableView(
                        "Couldn't load song info",
                        systemImage: "info.circle",
                        description: Text("YouTube did not answer for this track.")
                    )
                }
            }
            .navigationTitle("Song Info")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Close") { dismiss() }
                        .accessibilityLabel("Close song info")
                }
                if !loading, info?.failed == true || info == nil {
                    ToolbarItem(placement: .primaryAction) {
                        Button("Retry") { attempt &+= 1 }
                            .accessibilityLabel("Retry loading song info")
                    }
                }
            }
        }
        .task(id: attempt) { await load() }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 380)
        #endif
    }

    @ViewBuilder
    private func content(_ info: SongInfo) -> some View {
        List {
            Section {
                LabeledContent("Title") { Text(entry.title) }
                if !entry.artist.isEmpty {
                    LabeledContent("Artist") { Text(entry.artist) }
                }
            }
            Section("Release") {
                LabeledContent("Album") { Text(info.album ?? entry.albumName ?? "—") }
                if let date = info.releaseDate {
                    LabeledContent("Released") { Text(date) }
                }
            }
            if info.views != nil || info.likes != nil || info.comments != nil {
                Section("This upload") {
                    if let views = info.views {
                        LabeledContent("Views") { Text(views) }
                    }
                    if let likes = info.likes {
                        LabeledContent("Likes") { Text(likes) }
                    }
                    if let comments = info.comments {
                        LabeledContent("Comments") { Text(comments) }
                    }
                }
            }
            if !info.credits.isEmpty {
                Section("Credits") {
                    ForEach(info.credits) { credit in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(credit.role)
                                .font(.subheadline.weight(.semibold))
                            Text(credit.text)
                                .font(.callout)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        }
                        .padding(.vertical, 2)
                        .accessibilityElement(children: .combine)
                        .accessibilityLabel("\(credit.role): \(credit.text)")
                    }
                }
            }
            if info.failed {
                Section {
                    Text("Some of this information could not be loaded.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            }
        }
        #if os(iOS)
        .listStyle(.insetGrouped)
        #endif
    }

    private func load() async {
        loading = true
        info = nil
        defer { loading = false }
        info = await SongInfoLoader.load(entry: entry)
    }
}

/// Fetches and parses the watch page for one track. Port of upstream
/// `SongInfoRepository.load` + `SongInfoParser.parse`.
///
/// The watch page needs no account: a plain GET with a desktop user agent and
/// the `SOCS=CAI` cookie (which answers the EU consent redirect and opts into
/// nothing) returns the page whose script tags carry `ytInitialPlayerResponse`
/// and `ytInitialData`. The credits live in the description's music section;
/// the counts in the player response and the primary info renderer.
enum SongInfoLoader {
    private static let videoIDPattern = #"^[A-Za-z0-9_-]{11}$"#

    /// Whether the watch page can say anything about this entry: a catalogue
    /// track's eleven-character id, not a device file or a source module's
    /// packed key — `next` and the watch page have never heard of those.
    static func supports(_ entry: QueueEntry) -> Bool {
        guard !entry.isLocal, let videoId = entry.videoId else { return false }
        return videoId.range(of: videoIDPattern, options: .regularExpression) != nil
    }

    @MainActor
    static func load(entry: QueueEntry) async -> SongInfo {
        guard let videoId = entry.videoId,
              !entry.isLocal,
              videoId.range(of: videoIDPattern, options: .regularExpression) != nil else {
            return SongInfo(album: entry.albumName)
        }

        async let watch = fetchWatchPage(videoId: videoId)
        async let album = fetchAlbumInfo(entry: entry)

        var info = await watch
        let albumInfo = await album
        if info.album == nil { info.album = albumInfo.album ?? entry.albumName }
        if info.releaseDate == nil { info.releaseDate = albumInfo.year }
        return info
    }

    /// The album's name and release year off its own page header, when the
    /// track links one — upstream reads the same header for the year.
    @MainActor
    private static func fetchAlbumInfo(entry: QueueEntry) async -> (album: String?, year: String?) {
        guard let albumId = entry.albumId else { return (entry.albumName, nil) }
        guard let page = try? await InnertubeDetail.shared.browse(browseId: albumId, force: false) else {
            return (entry.albumName, nil)
        }
        let year = page.subtitle
            .split(whereSeparator: { $0 == "•" || $0 == "·" })
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .first { $0.count == 4 && $0.allSatisfy(\.isNumber) }
        let title = page.title.isEmpty ? entry.albumName : page.title
        return (title, year)
    }

    private static func fetchWatchPage(videoId: String) async -> SongInfo {
        guard let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)") else {
            return SongInfo(failed: true)
        }
        var request = URLRequest(url: url)
        // Without a consent answer an EU request is redirected to
        // consent.youtube.com, whose page has no player response. SOCS=CAI is
        // "reject all": it answers the question and opts into nothing.
        request.setValue("Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36", forHTTPHeaderField: "User-Agent")
        request.setValue("SOCS=CAI", forHTTPHeaderField: "Cookie")
        request.timeoutInterval = 15

        let html: String
        do {
            guard let endpoint = request.url,
                  let session = ProxyTransport.shared.session(for: endpoint)
            else { return SongInfo(failed: true) }
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  let text = String(data: data, encoding: .utf8) else {
                return SongInfo(failed: true)
            }
            html = text
        } catch {
            return SongInfo(failed: true)
        }
        return parse(html: html, videoId: videoId)
    }

    // MARK: - Parsing

    private static func parse(html: String, videoId: String) -> SongInfo {
        guard let player = extract(from: html, name: "ytInitialPlayerResponse"),
              let playerObject = player as? [String: Any],
              let details = playerObject["videoDetails"] as? [String: Any],
              (details["videoId"] as? String) == videoId else {
            // Metadata belonging to another track — or a bot-check page — is
            // no answer at all.
            return SongInfo(failed: true)
        }
        let data = extract(from: html, name: "ytInitialData").flatMap { $0 as? [String: Any] }

        let description = details["shortDescription"] as? String
        let views = (details["viewCount"] as? String).flatMap { raw -> String? in
            guard let count = Int64(raw), count >= 0 else { return nil }
            return raw
        }

        var likes: String?
        var comments: String?
        var credits: [SongCredit] = []
        if let data {
            // Only the current video's primary renderer: recommendations also
            // carry counts.
            if let primary = find(in: data, named: "videoPrimaryInfoRenderer").first {
                let oldLike = find(in: primary, named: "toggleButtonRenderer").first { row in
                    ((row["defaultIcon"] as? [String: Any])?["iconType"] as? String) == "LIKE"
                }.flatMap { text(of: $0["defaultText"]) }
                let newLike = find(in: primary, named: "likeButtonViewModel").first
                    .flatMap { find(in: $0, named: "buttonViewModel").first }
                    .flatMap { $0["title"] as? String }
                likes = (newLike ?? oldLike).flatMap { withCount($0) }
            }
            comments = find(in: data, named: "commentsHeaderRenderer").first
                .flatMap { text(of: $0["countText"]) }.flatMap { withCount($0) }
                ?? find(in: data, named: "commentsEntryPointHeaderRenderer").first
                    .flatMap { text(of: $0["commentCount"]) }.flatMap { withCount($0) }
                ?? find(in: data, named: "engagementPanelSectionListRenderer").first { panel in
                    let target = panel["targetId"] as? String
                    let identifier = panel["panelIdentifier"] as? String
                    return target == "engagement-panel-comments-section"
                        || identifier == "engagement-panel-comments-section"
                }.flatMap { find(in: $0, named: "engagementPanelTitleHeaderRenderer").first }
                    .flatMap { text(of: $0["contextualInfo"]) }.flatMap { withCount($0) }
            credits = parseMusicSectionCredits(data)
        }

        return SongInfo(
            releaseDate: releaseDate(from: description),
            views: views,
            likes: likes,
            comments: comments,
            credits: credits,
            failed: data == nil
        )
    }

    /// The credits in the description's music section: "Performed by",
    /// "Written by", "Produced by" and the rest, as the upload states them.
    private static func parseMusicSectionCredits(_ data: [String: Any]) -> [SongCredit] {
        let sections = find(in: data, named: "videoDescriptionMusicSectionRenderer")
        guard !sections.isEmpty else { return [] }
        var credits: [SongCredit] = []
        for section in sections {
            let rows = find(in: section, named: "infoRowRenderer")
                + find(in: section, named: "metadataRowRenderer")
                + find(in: section, named: "premiumMetadataRowRenderer")
            for row in rows {
                guard let role = text(of: row["title"]), !role.isEmpty else { continue }
                let values = [
                    text(of: row["defaultMetadata"]),
                    text(of: row["expandedMetadata"]),
                    text(of: row["contents"]),
                    text(of: row["content"]),
                ].compactMap { $0 }.joined(separator: "")
                    .replacingOccurrences(of: "\n", with: " ")
                    .trimmingCharacters(in: .whitespaces)
                let names = splitNames(values)
                if !names.isEmpty { credits.append(SongCredit(role: role, names: names)) }
            }
            if credits.isEmpty {
                for lockup in find(in: section, named: "carouselLockupRenderer") {
                    for row in find(in: lockup, named: "infoRowRenderer") {
                        guard let role = text(of: row["title"]), !role.isEmpty else { continue }
                        let values = [
                            text(of: row["defaultMetadata"]),
                            text(of: row["expandedMetadata"]),
                        ].compactMap { $0 }.joined(separator: "")
                            .trimmingCharacters(in: .whitespaces)
                        if !values.isEmpty {
                            credits.append(SongCredit(role: role, names: [values]))
                        }
                    }
                }
            }
        }
        var seen = Set<String>()
        return credits.filter { credit in
            seen.insert("\(credit.role.lowercased())\u{0}\(credit.text.lowercased())").inserted
        }
    }

    /// Names in one credit value, split on the marks YouTube joins them with.
    private static func splitNames(_ joined: String) -> [String] {
        guard !joined.trimmingCharacters(in: .whitespaces).isEmpty else { return [] }
        // A comma only splits before a capital or a quote — "Bass, Jeff" is one
        // name, "Jeff Bass, Luis Resto" is two.
        let pattern = #"\s*[•·]\s*|\s*,\s*(?=[\p{Lu}"'])"#
        let parts = joined.split(regularExpression: pattern)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: ",•· ")) }
            .filter { !$0.isEmpty }
        return parts.isEmpty ? [joined.trimmingCharacters(in: .whitespaces)] : parts
    }

    /// Catalogue uploads state the release date in the description; upload and
    /// publish dates describe the video and must never substitute for a
    /// recording's release date.
    private static func releaseDate(from description: String?) -> String? {
        guard let description else { return nil }
        for line in description.split(separator: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            guard trimmed.lowercased().hasPrefix("released on:") else { continue }
            let date = trimmed.dropFirst("released on:".count)
                .trimmingCharacters(in: .whitespaces)
            let parts = date.split(separator: "-", omittingEmptySubsequences: false)
            if parts.count == 3,
               parts[0].count == 4, parts[1].count == 2, parts[2].count == 2,
               parts.allSatisfy({ $0.allSatisfy(\.isNumber) }) {
                return String(date)
            }
        }
        return nil
    }

    /// A count string is only worth showing when it carries a digit — upstream's
    /// `withCount`.
    private static func withCount(_ text: String) -> String? {
        text.contains(where: \.isNumber) ? text : nil
    }

    /// Balanced-brace extraction of a `name = {...}` assignment from the page's
    /// script, tolerating braces inside strings and trailing statements.
    private static func extract(from html: String, name: String) -> Any? {
        guard let assignment = html.range(of: "(?:var\\s+)?\(name)\\s*=\\s*", options: .regularExpression) else {
            return nil
        }
        let start = assignment.upperBound
        guard start < html.endIndex, html[start] == "{" else { return nil }

        var depth = 0
        var quoted = false
        var escaped = false
        var index = start
        while index < html.endIndex {
            let character = html[index]
            if quoted {
                if escaped { escaped = false }
                else if character == "\\" { escaped = true }
                else if character == "\"" { quoted = false }
            } else {
                switch character {
                case "\"": quoted = true
                case "{": depth += 1
                case "}":
                    depth -= 1
                    if depth == 0 {
                        let json = String(html[start...index])
                        return try? JSONSerialization.jsonObject(with: Data(json.utf8))
                    }
                default: break
                }
            }
            index = html.index(after: index)
        }
        return nil
    }

    /// Every object under `root` filed under `name`, deepest-first document
    /// order — upstream's `find`.
    private static func find(in root: Any, named name: String) -> [[String: Any]] {
        var out: [[String: Any]] = []
        func walk(_ node: Any) {
            if let object = node as? [String: Any] {
                for (key, value) in object {
                    if key == name, let match = value as? [String: Any] {
                        out.append(match)
                    }
                    walk(value)
                }
            } else if let array = node as? [Any] {
                for value in array { walk(value) }
            }
        }
        walk(root)
        return out
    }

    /// The visible text of a renderer's text object: `simpleText`, `runs`, or
    /// the accessibility label — upstream's `text()`.
    private static func text(of node: Any?) -> String? {
        guard let node else { return nil }
        if let string = node as? String { return string }
        guard let object = node as? [String: Any] else { return nil }
        if let simple = object["simpleText"] as? String { return simple }
        if let runs = object["runs"] as? [Any] {
            let joined = runs.compactMap { run in
                (run as? [String: Any])?["text"] as? String
            }.joined()
            if !joined.isEmpty { return joined }
        }
        if let accessibility = object["accessibility"] as? [String: Any],
           let label = accessibility["accessibilityData"] as? [String: Any],
           let text = label["label"] as? String {
            return text
        }
        if let nested = object["text"] { return text(of: nested) }
        return nil
    }
}

private extension String {
    /// Splits on a regular expression, keeping the pieces.
    func split(regularExpression pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [self] }
        let range = NSRange(startIndex..., in: self)
        var pieces: [String] = []
        var location = startIndex
        for match in regex.matches(in: self, range: range) {
            guard let matchRange = Range(match.range, in: self) else { continue }
            pieces.append(String(self[location..<matchRange.lowerBound]))
            location = matchRange.upperBound
        }
        pieces.append(String(self[location...]))
        return pieces
    }
}
