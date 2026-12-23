import Foundation
import Network

#if SMB_DIRECT_TEST
import SMBClient
#endif

// Extended behavioural checks for the SMB direct-connect client, loopback
// server, library builder and source resolver, against a real SMB2 server.
// See check-smb-signin.sh. Compiled with -D SMB_DIRECT_TEST.

setbuf(stdout, nil)

var failures = 0, checks = 0
func check(_ label: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    checks += 1
    if !ok { failures += 1 }
    print(ok ? "  ok   \(label)" : "  FAIL \(label) \(detail())")
}

let args = CommandLine.arguments
guard args.count >= 5 else {
    print("usage: check <port> <share> <username> <password> <share-dir>")
    exit(1)
}
let port = UInt16(args[1])!
let shareName = args[2]
let username = args[3]
let password = args[4]
let shareDir = args[5]

// MARK: - Address parsing

print("\n-- address parsing --")

do {
    let a = SMBClientConfig.parse("nas.local")!
    check("bare server parses", a.host == "nas.local" && a.port == 445 && a.share.isEmpty)
}
do {
    let a = SMBClientConfig.parse("nas.local:1445")!
    check("server:port parses", a.host == "nas.local" && a.port == 1445)
}
do {
    let a = SMBClientConfig.parse("smb://nas.local/Music")!
    check("smb://host/share parses", a.host == "nas.local" && a.share == "Music" && a.folder.isEmpty)
}
do {
    let a = SMBClientConfig.parse("smb://nas.local:1445/Music/Artist/Album")!
    check("smb://host:port/share/folder parses",
          a.host == "nas.local" && a.port == 1445 && a.share == "Music" && a.folder == "Artist/Album")
}
do {
    let a = SMBClientConfig.parse("\\\\NAS\\Music\\Artist")!
    check("UNC path parses", a.host == "nas" && a.share == "Music" && a.folder == "Artist")
}
do {
    let a = SMBClientConfig.parse("smb://[fe80::1]:1445/Music")!
    check("bracketed IPv6 with port parses", a.host == "fe80::1" && a.port == 1445 && a.share == "Music")
}
do {
    let a = SMBClientConfig.parse("smb://[::1]/Music")!
    check("bracketed IPv6 without port parses", a.host == "::1" && a.port == 445)
}
do {
    // Bare IPv6 literal (no brackets) is taken whole as the host.
    let (host, p) = SMBClientConfig.splitHostPort("fe80::1")
    check("bare IPv6 literal kept whole", host == "fe80::1" && p == 445)
}
do {
    let a = SMBClientConfig.parse("smb://nas.local/Music/Artist/Album/song.flac")!
    check("authority prefix includes port when non-default",
          SMBClientConfig.Address(host: "nas.local", port: 1445, share: "Music", folder: "").authorityPrefix
              == "nas.local:1445/Music")
    check("authority prefix omits default port",
          SMBClientConfig.Address(host: "nas.local", port: 445, share: "Music", folder: "").authorityPrefix
              == "nas.local/Music")
}

// MARK: - relativePath with IPv6 and ports

print("\n-- source resolution --")

do {
    let path = SMBClientConfig.relativePath(
        "smb://nas.local/Music/Album/song.mp3",
        host: "nas.local", port: 445, share: "Music"
    )
    check("relativePath strips host and share", path == "Album/song.mp3")
}
do {
    let path = SMBClientConfig.relativePath(
        "smb://nas.local:1445/Music/Album/song.mp3",
        host: "nas.local", port: 1445, share: "Music"
    )
    check("relativePath handles non-default port", path == "Album/song.mp3")
}
do {
    let path = SMBClientConfig.relativePath(
        "smb://nas.local/Music/Album/song.mp3",
        host: "nas.local", port: 1445, share: "Music"
    )
    check("relativePath rejects wrong port", path == nil)
}
do {
    let path = SMBClientConfig.relativePath(
        "smb://[fe80::1]:1445/Music/Album/song.mp3",
        host: "fe80::1", port: 1445, share: "Music"
    )
    check("relativePath handles IPv6", path == "Album/song.mp3")
}
do {
    let path = SMBClientConfig.relativePath(
        "smb://nas/Other/song.mp3",
        host: "nas", port: 445, share: "Music"
    )
    check("relativePath rejects wrong share", path == nil)
}

// MARK: - Metadata parser (H)

print("\n-- metadata from folder names --")

do {
    let (title, track) = SMBDirectLibrary.splitTrackNumber("01 - Title")
    check("track number stripped: '01 - Title'", title == "Title" && track == 1, "\(title) / \(track)")
}
do {
    let (title, track) = SMBDirectLibrary.splitTrackNumber("01.Title")
    check("track number stripped: '01.Title'", title == "Title" && track == 1, "\(title) / \(track)")
}
do {
    let (title, track) = SMBDirectLibrary.splitTrackNumber("01_Title")
    check("track number stripped: '01_Title'", title == "Title" && track == 1, "\(title) / \(track)")
}
do {
    let (title, track) = SMBDirectLibrary.splitTrackNumber("99 Problems")
    check("'99 Problems' keeps its number", title == "99 Problems" && track == 0, "\(title) / \(track)")
}
do {
    let (title, track) = SMBDirectLibrary.splitTrackNumber("7 rings")
    check("'7 rings' keeps its number", title == "7 rings" && track == 0, "\(title) / \(track)")
}
do {
    let meta = SMBDirectLibrary.metadata(
        for: "Music/Artist/Album/01 - Title.flac",
        libraryRoot: "Music"
    )
    check("album from parent folder", meta.album == "Album", meta.album)
    check("artist from grandparent folder", meta.artist == "Artist", meta.artist)
    check("title stripped of track number", meta.title == "Title", meta.title)
    check("track number parsed", meta.trackNumber == 1, "\(meta.trackNumber)")
}
do {
    let meta = SMBDirectLibrary.metadata(
        for: "Music/01 - Title.flac",
        libraryRoot: "Music"
    )
    check("no artist at library root", meta.artist.isEmpty, meta.artist)
    check("no album at library root", meta.album.isEmpty, meta.album)
}

// MARK: - Album building

print("\n-- album building --")

do {
    let result = SMBDirectLibrary.buildAlbums(
        audioPaths: [
            "Music/Artist/Album/02 - Second.flac",
            "Music/Artist/Album/01 - First.flac",
            "Music/Artist/Other/03 - Third.flac",
        ],
        imagePaths: ["Music/Artist/Album/cover.jpg"],
        libraryRoot: "Music",
        displayName: "My Share"
    )
    check("two albums built", result.albums.count == 2, "\(result.albums.count)")
    check("track count correct", result.trackCount == 3, "\(result.trackCount)")
    let album = result.albums.first { $0.name == "Album" }
    check("album found by name", album != nil)
    check("tracks ordered by track number",
          album?.songs.first?.title == "First" && album?.songs.last?.title == "Second",
          album?.songs.map { $0.title }.joined(separator: ", ") ?? "nil")
    check("cover found", album?.coverPath == "Music/Artist/Album/cover.jpg")
}

// MARK: - Source resolver picks the right record

print("\n-- source resolver --")

do {
    let shares = [
        SMBDirectLibrary.ShareIdentity(
            recordID: "record-A", host: "nas.local", port: 445,
            share: "Music", folder: ""
        ),
        SMBDirectLibrary.ShareIdentity(
            recordID: "record-B", host: "nas.local", port: 445,
            share: "Music", folder: "Artist"
        ),
    ]
    // A source under "Artist/" resolves to record-B (longer folder wins).
    let resolved = SMBDirectLibrary.resolve(
        source: "smb://nas.local/Music/Artist/Album/song.flac",
        shares: shares
    )
    check("longer folder wins", resolved?.recordID == "record-B", resolved?.recordID ?? "nil")
    check("path is share-relative", resolved?.path == "Artist/Album/song.flac", resolved?.path ?? "nil")
}
do {
    let shares = [
        SMBDirectLibrary.ShareIdentity(
            recordID: "record-A", host: "nas.local", port: 445,
            share: "Music", folder: ""
        ),
    ]
    let resolved = SMBDirectLibrary.resolve(
        source: "smb://nas.local/Music/song.flac",
        shares: shares
    )
    check("root folder record resolves", resolved?.recordID == "record-A")
}
do {
    let shares = [
        SMBDirectLibrary.ShareIdentity(
            recordID: "record-A", host: "nas.local", port: 445,
            share: "Music", folder: "Other"
        ),
    ]
    let resolved = SMBDirectLibrary.resolve(
        source: "smb://nas.local/Music/song.flac",
        shares: shares
    )
    check("path outside folder does not resolve", resolved == nil)
}

// MARK: - Real SMB server tests

print("\n-- against a real SMB2 server --")

let address = SMBClientConfig.Address(host: "127.0.0.1", port: port, share: shareName, folder: "")
let recordID = "test-record-\(UUID().uuidString)"

// Right password lists folders.
do {
    let client = SMBDirectClient(
        host: "127.0.0.1", port: port, share: shareName,
        username: username, password: password, domain: nil
    )
    let entries = try await client.listDirectory("")
    check("right password lists folders", !entries.isEmpty, "got \(entries.count) entries")
    await client.invalidate()
} catch {
    check("right password lists folders", false, "\(error)")
}

// Wrong password gives the wrong-password message.
do {
    let client = SMBDirectClient(
        host: "127.0.0.1", port: port, share: shareName,
        username: username, password: "wrong-password", domain: nil
    )
    _ = try await client.listDirectory("")
    check("wrong password gives wrong-password message", false, "connected with wrong password")
} catch let error as SMBError {
    check("wrong password gives wrong-password message", error == .wrongPassword, "\(error)")
} catch {
    check("wrong password gives wrong-password message", false, "unexpected: \(error)")
}

// Unreachable host gives the unreachable message.
do {
    let client = SMBDirectClient(
        host: "127.0.0.1", port: 1, share: shareName,
        username: username, password: password, domain: nil
    )
    _ = try await client.listDirectory("")
    check("unreachable host gives unreachable message", false, "connected to port 1")
} catch let error as SMBError {
    check("unreachable host gives unreachable message", error == .unreachable, "\(error)")
} catch {
    check("unreachable host gives unreachable message", false, "unexpected: \(error)")
}

// Listing shares returns disk shares, hides $ shares.
do {
    let client = SMBDirectClient(
        host: "127.0.0.1", port: port, share: "",
        username: username, password: password, domain: nil
    )
    let shares = try await client.listShares()
    check("listShares returns shares", !shares.isEmpty, "got \(shares.count)")
    check("listShares hides $ shares", !shares.contains { $0.hasSuffix("$") }, shares.joined(separator: ", "))
    await client.invalidate()
} catch {
    check("listShares returns shares", false, "\(error)")
}

// MARK: - Library rooted two levels deep

print("\n-- library rooted two levels deep --")

// The fixture share has: test.flac, cover.jpg, Album/track.mp3,
// and Level1/Level2/deep.flac (created by the shell script).
let deepClient = SMBDirectClient(
    host: "127.0.0.1", port: port, share: shareName,
    username: username, password: password, domain: nil
)

do {
    let (audio, images) = try await deepClient.listLibrary(basePath: "Level1/Level2")
    check("deep scan finds audio", !audio.isEmpty, "got \(audio.count)")
    check("deep scan paths are share-relative",
          audio.allSatisfy { $0.path.hasPrefix("Level1/Level2/") },
          audio.first?.path ?? "nil")

    // Build albums from the scan.
    let result = SMBDirectLibrary.buildAlbums(
        audioPaths: audio.map { $0.path },
        imagePaths: images.map { $0.path },
        libraryRoot: "Level1/Level2",
        displayName: "Deep"
    )
    check("deep scan builds albums", !result.albums.isEmpty, "\(result.albums.count) albums")

    // Resolve a source through the resolver.
    if let firstTrack = result.albums.first?.songs.first {
        let source = SMBClientConfig.trackSource(
            host: "127.0.0.1", port: port, share: shareName, path: firstTrack.path
        )
        let identities = [
            SMBDirectLibrary.ShareIdentity(
                recordID: "deep-record", host: "127.0.0.1", port: port,
                share: shareName, folder: "Level1/Level2"
            )
        ]
        let resolved = SMBDirectLibrary.resolve(source: source, shares: identities)
        check("deep source resolves", resolved?.recordID == "deep-record", resolved?.recordID ?? "nil")
        check("deep resolved path is share-relative",
              resolved?.path.hasPrefix("Level1/Level2/") == true,
              resolved?.path ?? "nil")
    }
} catch {
    check("deep scan finds audio", false, "\(error)")
}

// MARK: - Special characters in filenames

print("\n-- special characters in filenames --")

do {
    let (audio, _) = try await deepClient.listLibrary(basePath: "Special")
    let names = audio.map { $0.path }
    check("spaces in filename", names.contains { $0.contains("my song.flac") }, names.joined(separator: "; "))
    check("hash in filename", names.contains { $0.contains("track#1.flac") }, names.joined(separator: "; "))
    check("percent in filename", names.contains { $0.contains("100%.flac") }, names.joined(separator: "; "))
    check("accents in filename", names.contains { $0.contains("Björk") }, names.joined(separator: "; "))
    check("Korean in filename", names.contains { $0.contains("노래") }, names.joined(separator: "; "))
} catch {
    check("special characters scan", false, "\(error)")
}

// MARK: - Loopback server: ranged reads

print("\n-- loopback server ranged reads --")

let fixturePath = URL(fileURLWithPath: shareDir).appendingPathComponent("test.flac")
guard let fixtureData = try? Data(contentsOf: fixturePath) else {
    check("fixture file is readable", false, "cannot read \(fixturePath.path)")
    exit(1)
}
check("fixture file is readable", fixtureData.count == 1_000_000, "got \(fixtureData.count) bytes")

let client = SMBDirectClient(
    host: "127.0.0.1", port: port, share: shareName,
    username: username, password: password, domain: nil
)

let server = SMBLoopbackServer()
try await server.start()
check("loopback server starts", server.port > 0, "port=\(server.port)")

server.register(recordID: recordID, client: client)

guard let loopbackURL = await server.url(for: recordID, path: "test.flac"),
      let url = URL(string: loopbackURL) else {
    check("loopback URL is built", false, "nil URL")
    exit(1)
}
check("loopback URL is built", url.host == "127.0.0.1", "\(url)")

// Ranged read at the start.
do {
    var request = URLRequest(url: url)
    request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
    let (data, response) = try await URLSession.shared.data(for: request)
    let http = response as! HTTPURLResponse
    check("range at start returns 206", http.statusCode == 206, "status=\(http.statusCode)")
    check("range at start returns exact bytes", data == fixtureData.prefix(1024), "got \(data.count) bytes")
    let contentRange = http.value(forHTTPHeaderField: "Content-Range") ?? ""
    check("Content-Range is correct", contentRange == "bytes 0-1023/\(fixtureData.count)", contentRange)
}

// Ranged read in the middle.
do {
    var request = URLRequest(url: url)
    request.setValue("bytes=500000-501023", forHTTPHeaderField: "Range")
    let (data, response) = try await URLSession.shared.data(for: request)
    let http = response as! HTTPURLResponse
    let expected = fixtureData.subdata(in: 500000..<501024)
    check("range in middle returns 206", http.statusCode == 206, "status=\(http.statusCode)")
    check("range in middle returns exact bytes", data == expected, "got \(data.count) bytes")
}

// Ranged read at the end.
do {
    let start = fixtureData.count - 1024
    var request = URLRequest(url: url)
    request.setValue("bytes=\(start)-", forHTTPHeaderField: "Range")
    let (data, response) = try await URLSession.shared.data(for: request)
    let http = response as! HTTPURLResponse
    let expected = fixtureData.subdata(in: start..<fixtureData.count)
    check("range at end returns 206", http.statusCode == 206, "status=\(http.statusCode)")
    check("range at end returns exact bytes", data == expected, "got \(data.count) bytes")
}

// Suffix range.
do {
    var request = URLRequest(url: url)
    request.setValue("bytes=-512", forHTTPHeaderField: "Range")
    let (data, response) = try await URLSession.shared.data(for: request)
    let http = response as! HTTPURLResponse
    let expected = fixtureData.suffix(512)
    check("suffix range returns 206", http.statusCode == 206, "status=\(http.statusCode)")
    check("suffix range returns exact bytes", data == Data(expected), "got \(data.count) bytes")
}

// Request without the token is refused.
do {
    guard let goodURL = await server.url(for: recordID, path: "test.flac") else {
        check("request without token is refused", false, "no URL")
        exit(1)
    }
    let token = goodURL.split(separator: "/")[3]
    let badURL = URL(string: goodURL.replacingOccurrences(of: "/\(token)/", with: "/wrong-token/"))!
    let (_, response) = try await URLSession.shared.data(from: badURL)
    let http = response as! HTTPURLResponse
    check("request without token is refused", http.statusCode == 404, "status=\(http.statusCode)")
}

// Small range does not read the whole file.
do {
    var request = URLRequest(url: url)
    request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
    let (data, _) = try await URLSession.shared.data(for: request)
    check("small range does not read whole file", data.count == 1024 && fixtureData.count == 1_000_000,
          "got \(data.count) of \(fixtureData.count)")
}

// Unsatisfiable range returns 416.
do {
    var request = URLRequest(url: url)
    request.setValue("bytes=\(fixtureData.count + 1000)-", forHTTPHeaderField: "Range")
    let (_, response) = try await URLSession.shared.data(for: request)
    let http = response as! HTTPURLResponse
    check("unsatisfiable range returns 416", http.statusCode == 416, "status=\(http.statusCode)")
}

// MARK: - 8 concurrent range requests

print("\n-- 8 concurrent range requests --")

do {
    async let r1: (Data, HTTPURLResponse) = {
        var req = URLRequest(url: url)
        req.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, r as! HTTPURLResponse)
    }()
    async let r2: (Data, HTTPURLResponse) = {
        var req = URLRequest(url: url)
        req.setValue("bytes=100000-101023", forHTTPHeaderField: "Range")
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, r as! HTTPURLResponse)
    }()
    async let r3: (Data, HTTPURLResponse) = {
        var req = URLRequest(url: url)
        req.setValue("bytes=200000-201023", forHTTPHeaderField: "Range")
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, r as! HTTPURLResponse)
    }()
    async let r4: (Data, HTTPURLResponse) = {
        var req = URLRequest(url: url)
        req.setValue("bytes=300000-301023", forHTTPHeaderField: "Range")
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, r as! HTTPURLResponse)
    }()
    async let r5: (Data, HTTPURLResponse) = {
        var req = URLRequest(url: url)
        req.setValue("bytes=400000-401023", forHTTPHeaderField: "Range")
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, r as! HTTPURLResponse)
    }()
    async let r6: (Data, HTTPURLResponse) = {
        var req = URLRequest(url: url)
        req.setValue("bytes=500000-501023", forHTTPHeaderField: "Range")
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, r as! HTTPURLResponse)
    }()
    async let r7: (Data, HTTPURLResponse) = {
        var req = URLRequest(url: url)
        req.setValue("bytes=600000-601023", forHTTPHeaderField: "Range")
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, r as! HTTPURLResponse)
    }()
    async let r8: (Data, HTTPURLResponse) = {
        var req = URLRequest(url: url)
        req.setValue("bytes=700000-701023", forHTTPHeaderField: "Range")
        let (d, r) = try await URLSession.shared.data(for: req)
        return (d, r as! HTTPURLResponse)
    }()

    let results = try await [r1, r2, r3, r4, r5, r6, r7, r8]
    let allOK = results.allSatisfy { $0.1.statusCode == 206 && $0.0.count == 1024 }
    check("8 concurrent ranges all return 206 with 1024 bytes", allOK,
          results.map { "\($0.1.statusCode):\($0.0.count)" }.joined(separator: ", "))

    // Verify byte-exactness for each.
    let offsets = [0, 100000, 200000, 300000, 400000, 500000, 600000, 700000]
    var allExact = true
    for (i, result) in results.enumerated() {
        let expected = fixtureData.subdata(in: offsets[i]..<(offsets[i] + 1024))
        if result.0 != expected { allExact = false }
    }
    check("8 concurrent ranges are byte-exact", allExact)
} catch {
    check("8 concurrent ranges", false, "\(error)")
}

// MARK: - Reconnect after a drop

print("\n-- reconnect after a drop --")

await client.invalidate()
do {
    let file = try await client.open("test.flac")
    let data = try await client.read(file, offset: 0, length: 1024)
    await client.close(file)
    check("reconnect after drop reads correctly", data == fixtureData.prefix(1024), "got \(data.count) bytes")
} catch {
    check("reconnect after drop reads correctly", false, "\(error)")
}

// MARK: - Loopback still works after reconnect

do {
    var request = URLRequest(url: url)
    request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
    let (data, response) = try await URLSession.shared.data(for: request)
    let http = response as! HTTPURLResponse
    check("loopback still works after reconnect",
          http.statusCode == 206 && data == fixtureData.prefix(1024),
          "status=\(http.statusCode) bytes=\(data.count)")
} catch {
    check("loopback still works after reconnect", false, "\(error)")
}

// MARK: - Unreadable subfolder is skipped

print("\n-- unreadable subfolder --")

do {
    // The fixture has a "NoAccess" folder that the server refuses to list.
    // listLibrary should skip it and still return the readable files.
    let (audio, _) = try await client.listLibrary(basePath: "")
    check("scan survives unreadable subfolder", !audio.isEmpty, "got \(audio.count) audio files")
    check("unreadable subfolder contents not in scan",
          !audio.contains { $0.path.hasPrefix("NoAccess/") },
          audio.map { $0.path }.joined(separator: "; "))
} catch {
    check("scan survives unreadable subfolder", false, "\(error)")
}

// MARK: - Names that look like web addresses

print("\n-- names with URL characters, end to end --")

func ranged(_ url: URL, _ range: String) async -> (Int, Data) {
    var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60)
    request.setValue("bytes=\(range)", forHTTPHeaderField: "Range")
    guard let (data, response) = try? await URLSession.shared.data(for: request) else { return (0, Data()) }
    return ((response as! HTTPURLResponse).statusCode, data)
}

let root = [SMBDirectLibrary.ShareIdentity(recordID: recordID, host: "127.0.0.1", port: port, share: shareName, folder: "")]
for name in ["track#1.flac", "why? me.flac", "100%.flac", "a%20b.flac", "Björk - Jóga.flac", "노래.flac"] {
    let source = SMBClientConfig.trackSource(host: "127.0.0.1", port: port, share: shareName, path: "Special/\(name)")
    let resolved = SMBDirectLibrary.resolve(source: source, shares: root)
    let address = await server.url(for: recordID, path: resolved?.path ?? "").flatMap(URL.init(string:))
    let (status, data) = await ranged(address!, "0-9999")
    check("'\(name)' plays from its saved source", status == 206 && data == fixtureData.prefix(10_000),
          "status=\(status) bytes=\(data.count) path=\(resolved?.path ?? "nil")")
}

// MARK: - One connection

print("\n-- one connection, one operation at a time --")

func fresh(share: String = shareName, port: UInt16 = port) -> SMBDirectClient {
    SMBDirectClient(host: "127.0.0.1", port: port, share: share, username: username, password: password, domain: nil)
}

do {
    let shared = fresh()
    let good = await withTaskGroup(of: Bool.self) { group in
        for i in 0..<12 {
            group.addTask {
                guard let file = try? await shared.open("test.flac") else { return false }
                let from = i * 70_000
                let data = try? await shared.read(file, offset: UInt64(from), length: 65_536)
                await shared.close(file)
                return data == fixtureData.subdata(in: from..<from + 65_536)
            }
        }
        return await group.reduce(0) { $0 + ($1 ? 1 : 0) }
    }
    let made = await shared.connectionsMade
    check("12 first calls at once are all exact", good == 12, "\(good)")
    check("and sign in once", made == 1, "\(made)")
    await shared.invalidate()
}

do {
    let client = fresh()
    let before = await client.filesOpened
    server.register(recordID: "whole", client: client)
    let address = URL(string: await server.url(for: "whole", path: "test.flac")!)!
    let data = try await URLSession.shared.data(from: address).0
    let opened = await client.filesOpened - before
    check("a whole file is opened once and exact", opened == 1 && data == fixtureData, "opened \(opened), \(data.count) bytes")
    await client.invalidate()
}

do {
    let wrong = SMBDirectClient(host: "127.0.0.1", port: port, share: shareName, username: username, password: "no", domain: nil)
    _ = try? await wrong.listDirectory("")
    let made = await wrong.connectionsMade
    check("a refused password is not tried again", made == 1, "\(made)")
}

do {
    let client = fresh()
    do {
        _ = try await client.open("missing.flac")
        check("a missing file says so", false)
    } catch { check("a missing file says so", error as? SMBError == .noSuchFile, "\(error)") }
    let made = await client.connectionsMade
    check("and keeps the connection", made == 1, "\(made)")
    await client.invalidate()
}

// MARK: - Two folders of one share

print("\n-- two folders of one share --")

do {
    let one = fresh(), two = fresh()
    server.register(recordID: "one", client: one)
    server.register(recordID: "two", client: two)
    let records = [
        SMBDirectLibrary.ShareIdentity(recordID: "one", host: "127.0.0.1", port: port, share: shareName, folder: "Album"),
        SMBDirectLibrary.ShareIdentity(recordID: "two", host: "127.0.0.1", port: port, share: shareName, folder: "Level1/Level2"),
    ]
    for (path, record, length) in [("Album/track.mp3", "one", 500_000), ("Level1/Level2/deep.flac", "two", 100_000)] {
        let source = SMBClientConfig.trackSource(host: "127.0.0.1", port: port, share: shareName, path: path)
        let resolved = SMBDirectLibrary.resolve(source: source, shares: records)
        let address = URL(string: await server.url(for: resolved?.recordID ?? "", path: resolved?.path ?? "")!)!
        let (status, data) = await ranged(address, "0-")
        check("\(path) comes through its own record",
              resolved?.recordID == record && status == 206 && data == fixtureData.prefix(length), "\(status) \(data.count)")
    }
    await one.invalidate(); await two.invalidate()
}

// MARK: - The loopback socket is taken away

print("\n-- the listener loses its socket --")

do {
    let port = server.port
    server.loseSocket()
    try await Task.sleep(for: .milliseconds(300))
    let gone = await ranged(url, "0-1023").0
    check("nobody answers", gone == 0, "\(gone)")
    async let a: Void = server.ensureAlive()
    async let b: Void = server.ensureAlive()
    async let c: Void = server.ensureAlive()
    _ = await (a, b, c)
    let (status, data) = await ranged(url, "0-1023")
    check("the same address works again", server.port == port && status == 206 && data == fixtureData.prefix(1024),
          "port \(port) → \(server.port), status \(status)")
}

// MARK: - The SMB server goes away and stalls

print("\n-- the server restarts, then stalls --")

/// The wrapper script does it and says when it has.
func ask(_ what: String) async {
    let control = ProcessInfo.processInfo.environment["CONTROL"]!
    try! Data().write(to: URL(fileURLWithPath: "\(control)/\(what)"))
    while FileManager.default.fileExists(atPath: "\(control)/\(what)") { try? await Task.sleep(for: .milliseconds(50)) }
}

do {
    let before = await client.connectionsMade
    await ask("restart")
    let (status, data) = await ranged(url, "2000-2999")
    let made = await client.connectionsMade - before
    check("a restarted server is reached again", status == 206 && data == fixtureData.subdata(in: 2000..<3000), "status \(status)")
    check("with one new sign-in", made == 1, "\(made)")
}
do {
    await ask("stall")
    let clock = ContinuousClock()
    let started = clock.now
    var failure: SMBError?
    do { _ = try await client.listDirectory("") } catch { failure = error as? SMBError }
    let took = clock.now - started
    check("a server that stops answering times out", failure == .timedOut && took < .seconds(40), "\(String(describing: failure)) after \(took)")
    await ask("resume")
    let (status, _) = await ranged(url, "0-1023")
    check("and is usable once it answers again", status == 206, "\(status)")
}

// MARK: - Cleanup

server.stop()
await client.invalidate()
await deepClient.invalidate()

print("\n\(checks - failures)/\(checks) checks passed")
exit(failures > 0 ? 1 : 0)
