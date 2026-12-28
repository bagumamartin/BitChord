import Foundation

/// What Apple Music's artist page shows at the top: a portrait, usually the
/// artist's title logo as a separate transparent image, and for some artists a
/// looping video that stands in for the portrait. Port of upstream
/// `AppleArtistArt`.
struct AppleArtistArt: Codable, Equatable, Sendable {
    struct Picture: Codable, Equatable, Sendable {
        /// Apple's address, with `{w}`, `{h}`, `{c}` and `{f}` still to fill.
        let template: String
        let width: Int
        let height: Int
        /// Apple's own background colour for the picture, as RGB.
        let background: Int?

        var aspect: Double { Double(width) / Double(height) }

        func url(width pixels: Int, format: String) -> String {
            let w = min(pixels, width)
            return template
                .replacingOccurrences(of: "{w}", with: String(w))
                .replacingOccurrences(of: "{h}", with: String(max(1, Int((Double(w) / aspect).rounded()))))
                .replacingOccurrences(of: "{c}", with: "bb")
                .replacingOccurrences(of: "{f}", with: format)
        }
    }

    let hero: Picture
    let logo: Picture?
    /// An HLS playlist, square.
    let video: URL?
    /// The video's own background colour; it is a different picture.
    let videoBackground: Int?
    /// The colour Apple fills the artist's Play button with, as RGB.
    let keyColor: Int?
}

/// Finds [AppleArtistArt] from an artist's name.
///
/// The iTunes search turns the name into an Apple Music artist, and that
/// artist's public page carries its header art in the data embedded for its own
/// use. That is not an interface Apple publishes, so every surprise means "no
/// art", and the YouTube photo is always underneath.
///
/// A name is not an identity, so a same-named Apple artist is taken only when
/// their catalogue shares a song or release title with the YouTube page's own.
/// Answers, misses included, are kept on disk: the page is most of a megabyte.
actor AppleArtistArtRepository {
    static let shared = AppleArtistArtRepository()

    private struct Entry: Codable {
        let art: AppleArtistArt?
        let saved: Date

        /// An artist without a picture today may have one next week.
        var fresh: Bool { saved.timeIntervalSinceNow > -(art == nil ? 3 : 14) * 86_400 }
    }

    private static let limit = 200
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/141.0 Safari/537.36"

    private var entries: [String: Entry]?
    private var flights: [String: Task<AppleArtistArt?, Never>] = [:]

    private static let file = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("apple-artist-art.json")

    /// What is already known for this YouTube artist, without a request.
    func cached(_ browseId: String) -> AppleArtistArt? { load()[browseId]?.art }

    /// The art for the YouTube artist [browseId], billed as [name], proved by
    /// the page's own song and release [titles].
    func art(browseId: String, name: String, titles: [String]) async -> AppleArtistArt? {
        if let entry = load()[browseId], entry.fresh { return entry.art }
        if let flight = flights[browseId] { return await flight.value }
        let key = Self.matchKey(name)
        let titleKeys = Set(titles.compactMap(Self.titleKey))
        guard !key.isEmpty, !titleKeys.isEmpty else { return cached(browseId) }

        let flight = Task<AppleArtistArt?, Never> {
            // A network failure is not an answer, and is not remembered.
            guard let found = try? await Self.lookup(name: name, key: key, titles: titleKeys) else {
                return self.cached(browseId)
            }
            self.store(found.art, for: browseId)
            return found.art
        }
        flights[browseId] = flight
        defer { flights[browseId] = nil }
        return await flight.value
    }

    private func load() -> [String: Entry] {
        if let entries { return entries }
        let saved = (try? Data(contentsOf: Self.file))
            .flatMap { try? JSONDecoder().decode([String: Entry].self, from: $0) } ?? [:]
        entries = saved
        return saved
    }

    private func store(_ art: AppleArtistArt?, for browseId: String) {
        var all = load()
        all[browseId] = Entry(art: art, saved: Date())
        if all.count > Self.limit, let oldest = all.min(by: { $0.value.saved < $1.value.saved })?.key {
            all[oldest] = nil
        }
        entries = all
        try? JSONEncoder().encode(all).write(to: Self.file, options: .atomic)
    }

    // MARK: Lookup

    private struct Found { let art: AppleArtistArt? }

    private struct ITunesReply: Decodable {
        struct Row: Decodable {
            let artistName: String?
            let artistId: Int?
            let artistLinkUrl: String?
            let trackName: String?
            let collectionName: String?
        }
        let results: [Row]
    }

    private static func lookup(name: String, key: String, titles: Set<String>) async throws -> Found {
        let search = try await reply("search", [
            URLQueryItem(name: "term", value: name),
            URLQueryItem(name: "entity", value: "musicArtist"),
            URLQueryItem(name: "limit", value: "5"),
        ])
        // Every same-named candidate is checked: the one Apple ranks highest is
        // often the wrong one of two.
        for row in search.results where matchKey(row.artistName ?? "") == key {
            guard let id = row.artistId, id > 0 else { continue }
            let catalogue = try await reply("lookup", [
                URLQueryItem(name: "id", value: String(id)),
                URLQueryItem(name: "entity", value: "song"),
                URLQueryItem(name: "limit", value: "200"),
            ])
            let proved = catalogue.results.contains { song in
                [song.trackName, song.collectionName].contains { $0.flatMap(titleKey).map(titles.contains) == true }
            }
            guard proved else { continue }
            let link = row.artistLinkUrl.flatMap { $0.split(separator: "?").first.map(String.init) }
            guard let page = URL(string: link ?? "https://music.apple.com/us/artist/\(id)"),
                  page.scheme == "https", page.host == "music.apple.com" else { continue }
            return Found(art: parse(try await fetch(page)))
        }
        return Found(art: nil)
    }

    private static func reply(_ path: String, _ query: [URLQueryItem]) async throws -> ITunesReply {
        var components = URLComponents(string: "https://itunes.apple.com/\(path)")!
        components.queryItems = query
        // A plus is a space to this service, and URLComponents leaves it alone.
        components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        return try JSONDecoder().decode(ITunesReply.self, from: await fetch(components.url!))
    }

    private static func fetch(_ url: URL) async throws -> Data {
        guard let session = ProxyTransport.shared.session(for: url) else { throw URLError(.cannotConnectToHost) }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        return data
    }

    // MARK: Parsing

    static func parse(_ html: Data) -> AppleArtistArt? {
        guard let marker = html.range(of: Data("id=\"serialized-server-data\"".utf8)),
              let open = html.range(of: Data(">".utf8), in: marker.upperBound..<html.endIndex),
              let close = html.range(of: Data("</script>".utf8), in: open.upperBound..<html.endIndex),
              let root = try? JSONSerialization.jsonObject(with: html[open.upperBound..<close.lowerBound]),
              let header = header(in: root),
              let hero = picture(header["artwork"]) ?? picture(header["colorBackdropArtwork"]) else { return nil }

        let clip = dictionary(header["videoArtwork"])?["motionArtistSquare1x1"] as? [String: Any]
        let video = (clip?["video"] as? String).flatMap(URL.init(string:)).flatMap { $0.scheme == "https" ? $0 : nil }
        let frame = clip?["previewFrame"] as? [String: Any]
        return AppleArtistArt(
            hero: hero,
            logo: picture(header["artistLogo"]),
            video: video,
            videoBackground: video == nil ? nil : rgb(frame?["bgColor"]),
            keyColor: rgb(header["keyColor"])
        )
    }

    /// The first object anywhere in the page's data with an `artistLogo` key.
    private static func header(in node: Any) -> [String: Any]? {
        if let object = node as? [String: Any] {
            if object["artistLogo"] != nil { return object }
            for value in object.values { if let found = header(in: value) { return found } }
        } else if let list = node as? [Any] {
            for value in list { if let found = header(in: value) { return found } }
        }
        return nil
    }

    private static func dictionary(_ node: Any?) -> [String: Any]? {
        (node as? [String: Any])?["dictionary"] as? [String: Any]
    }

    private static func picture(_ node: Any?) -> AppleArtistArt.Picture? {
        guard let art = dictionary(node), let template = art["url"] as? String,
              template.hasPrefix("https://"), template.contains("{w}"),
              let width = art["width"] as? Int, let height = art["height"] as? Int,
              width > 0, height > 0 else { return nil }
        return AppleArtistArt.Picture(template: template, width: width, height: height, background: rgb(art["bgColor"]))
    }

    private static func rgb(_ value: Any?) -> Int? {
        guard let hex = value as? String, hex.count == 6 else { return nil }
        return Int(hex, radix: 16)
    }

    // MARK: Matching

    /// Case, accents and punctuation do not make two names different, and a `$`
    /// standing in for an S is read as one.
    static func matchKey(_ name: String) -> String {
        name.lowercased().replacingOccurrences(of: "$", with: "s")
            .decomposedStringWithCanonicalMapping.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) && !CharacterSet.nonBaseCharacters.contains($0) }
            .map(String.init).joined()
    }

    /// A title reduced to what both services agree on. One too short to prove
    /// anything ("War") is dropped.
    static func titleKey(_ title: String) -> String? {
        var text = title
        for bracket in [" (", " ["] {
            if let cut = text.range(of: bracket) { text = String(text[..<cut.lowerBound]) }
        }
        for suffix in [" - Single", " - EP"] where text.hasSuffix(suffix) { text.removeLast(suffix.count) }
        let key = matchKey(text)
        return key.count >= 4 ? key : nil
    }
}
