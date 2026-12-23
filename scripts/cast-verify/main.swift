import AVFoundation
import Foundation
import Network

// The Cast client from the app's own source, over real TLS and HTTP, against
// receiver.py. See check-cast.sh.

var failures = 0, checks = 0
func check(_ label: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    checks += 1
    if !ok { failures += 1 }
    print(ok ? "  ok   \(label)" : "  FAIL \(label) \(detail())")
}

/// What the receiver has printed so far.
let logPath = CommandLine.arguments[2]
func seen() -> [String] { ((try? String(contentsOfFile: logPath, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }

@MainActor func until(_ seconds: Double = 6, _ met: () -> Bool) async -> Bool {
    let end = Date().addingTimeInterval(seconds)
    while Date() < end { if met() { return true }; try? await Task.sleep(for: .milliseconds(20)) }
    return met()
}

let folder = FileManager.default.temporaryDirectory.appendingPathComponent("cast-verify-\(getpid())")
try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
let noise = Data((0..<3_000_000).map { _ in UInt8.random(in: 0...255) })
func file(_ name: String, _ data: Data) -> String {
    let path = folder.appendingPathComponent(name).path
    FileManager.default.createFile(atPath: path, contents: data)
    return path
}

@MainActor func sessionChecks(port: UInt16) async throws {
    print("\n-- a session, end to end --")
    let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: .init(rawValue: port)!)
    let connection = CastConnection(to: endpoint, sourceId: "sender-check")
    let session = CastSession(sourceId: "sender-check")
    var ready = 0, finished = 0, failed = 0, closed = 0
    session.onEvent = { event in
        dispatchPrecondition(condition: .onQueue(.main))
        switch event {
        case .ready: ready += 1
        case .finished: finished += 1
        case .trackFailed: failed += 1
        case .closed: closed += 1
        case .status: break
        }
    }
    connection.start()
    session.open(over: connection)
    check("the receiver's app is launched and joined", await until { session.isReady }, seen().joined(separator: " | "))
    check("once", ready == 1 && closed == 0)
    check("the receiver's volume is read", abs(session.volume - 0.4) < 0.001)
    check("this device's address is known", connection.localAddress == "127.0.0.1", "\(connection.localAddress ?? "nil")")

    let server = CastHTTPServer(session: { _ in .shared })
    let httpPort = try await server.start()
    func load(_ path: String, _ title: String, seconds: Double, at: Double = 0, autoplay: Bool = true) {
        let address = server.serve(.init(source: .file(path), contentType: "audio/flac"))
        session.load(url: "http://127.0.0.1:\(httpPort)\(address)", contentType: "audio/flac", live: false, title: title,
                     artist: nil, album: nil, artwork: nil, duration: seconds, at: at, autoplay: autoplay)
    }
    load(file("a b/c".replacingOccurrences(of: "/", with: "-"), noise), "One", seconds: 100, at: 30)
    check("a track on its way is loading", session.playState == .loading)
    check("it plays", await until { session.playState == .playing }, seen().joined(separator: " | "))
    check("from where it was handed over", session.position >= 30 && session.position < 32, "\(session.position)")
    check("the receiver got every byte", seen().contains("fetched 206 audio/flac \(noise.count) audio/flac"))
    check("the load names the app's session", seen().contains { $0.hasPrefix("load app-1 True 30") })
    check("the duration is read", session.durationSeconds == 100)
    check("the media volume is not mistaken for the device's", abs(session.volume - 0.4) < 0.001)
    let before = session.position
    try await Task.sleep(for: .milliseconds(500))
    check("the clock runs between reports", session.position - before > 0.4 && session.position - before < 0.8)

    session.seek(to: 80)
    try await Task.sleep(for: .milliseconds(60))
    check("a seek does not spring back", session.position >= 80, "\(session.position)")
    _ = await until { seen().contains("seek") }
    try await Task.sleep(for: .milliseconds(150))
    check("and lands", session.position >= 80 && session.position < 81, "\(session.position)")
    session.pause()
    check("pause", await until { session.playState == .paused })
    let held = session.position
    try await Task.sleep(for: .milliseconds(300))
    check("holds the clock", session.position == held)
    session.play()
    check("play", await until { session.playState == .playing })
    session.setVolume(0.7)
    session.refresh()
    try await Task.sleep(for: .milliseconds(200))
    check("volume", abs(session.volume - 0.7) < 0.001)

    session.seek(to: 99.5)
    check("a track's end is reported", await until { finished > 0 })
    session.refresh()
    try await Task.sleep(for: .milliseconds(400))
    check("once, however often the receiver repeats it", finished == 1, "\(finished)")

    load(file("two", noise), "Two", seconds: 50)
    check("the next track plays", await until { session.playState == .playing })
    check("from its start", session.position < 1.5, "\(session.position)")
    load(file("three", noise), "Three", seconds: 50, autoplay: false)
    check("one loaded over another, paused", await until { session.playState == .paused })
    check("the interrupted one ends nothing", finished == 1 && failed == 0)

    let gone = server.serve(.init(source: .file("/nowhere"), contentType: "audio/flac"))
    session.load(url: "http://127.0.0.1:\(httpPort)\(gone)", contentType: "audio/flac", live: false, title: "Gone",
                 artist: nil, album: nil, artwork: nil, duration: 10, at: 0, autoplay: true)
    check("a track the receiver cannot open is reported", await until { failed == 1 })
    load(file("four", noise), "Four", seconds: 50)
    check("and the session goes on", await until { session.playState == .playing })

    check("the heartbeat is answered", await until(8) { seen().contains("ping") }, seen().suffix(5).joined(separator: " | "))
    check("nothing was sent from a name the receiver had not met", !seen().contains { $0.hasPrefix("ignored") },
          seen().filter { $0.hasPrefix("ignored") }.joined(separator: " | "))
    session.close()
    check("closing stops the receiver's app", await until { seen().contains("stopped app-1") })
    check("and hangs up", await until { seen().last == "gone" || seen().contains("gone") })
    check("the caller who closed it is told nothing", closed == 0)
    server.stop()

    print("\n-- endings nobody here chose --")
    let second = CastConnection(to: endpoint, sourceId: "sender-2")
    let other = CastSession(sourceId: "sender-2")
    var ended = 0
    other.onEvent = { if case .closed = $0 { ended += 1 } }
    second.start(); other.open(over: second)
    _ = await until { other.isReady }
    second.onMessage?(CastMessage(sourceId: "receiver-0", destinationId: "*", namespace: CastNamespace.receiver, payloadType: .string,
        payloadUtf8: #"{"type":"RECEIVER_STATUS","requestId":0,"status":{"applications":[{"appId":"YouTube","transportId":"y"}]}}"#))
    check("another app taking the receiver over ends the session, once", ended == 1 && !other.isReady)
    let nobody = CastConnection(to: .hostPort(host: "127.0.0.1", port: 1), sourceId: "s")
    var refused = false
    nobody.onClose = { _ in refused = true }
    nobody.start()
    try await Task.sleep(for: .milliseconds(300))
    // Network holds a refused dial for a retry; the manager's own limit ends it.
    check("a refused dial is not mistaken for a connection", nobody.localAddress == nil || refused)
    nobody.close()
}

func httpChecks() async throws {
    print("\n-- serving --")
    let server = CastHTTPServer(session: { _ in .shared })
    let port = try await server.start()
    let config = URLSessionConfiguration.ephemeral
    let client = URLSession(configuration: config)
    func get(_ path: String, range: String? = nil, method: String = "GET") async throws -> (HTTPURLResponse, Data) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        if let range { request.setValue(range, forHTTPHeaderField: "Range") }
        let (data, response) = try await client.data(for: request)
        return (response as! HTTPURLResponse, data)
    }
    let path = server.serve(.init(source: .file(file("song", noise)), contentType: "audio/flac"))
    var (response, data) = try await get(path)
    check("whole file", response.statusCode == 200 && data == noise)
    check("readable by a web player", response.value(forHTTPHeaderField: "Access-Control-Allow-Origin") == "*")
    (response, data) = try await get(path, range: "bytes=1000000-")
    check("from the middle to the end", response.statusCode == 206 && data == noise[1_000_000...])
    check("states the range", response.value(forHTTPHeaderField: "Content-Range") == "bytes 1000000-2999999/3000000")
    (response, data) = try await get(path, range: "bytes=10-19")
    check("ten bytes", data == noise[10...19])
    (response, data) = try await get(path, range: "bytes=-5")
    check("the last five", data == noise.suffix(5))
    (response, _) = try await get(path, range: "bytes=3000000-")
    check("past the end", response.statusCode == 416)
    (response, data) = try await get(path, method: "HEAD")
    check("HEAD", response.statusCode == 200 && data.isEmpty && response.expectedContentLength == 3_000_000)
    for wrong in ["/x/y", "/" + server.token, path + "x", path + "/../../etc/passwd"] {
        check("refuses \(wrong.count > 40 ? "a bent path" : wrong)", try await get(wrong).0.statusCode == 404)
    }

    // The app's stream, played from its first range while the rest arrives.
    let growing = file("growing", noise.prefix(100_000))
    _ = file("growing.grow", Data())
    _ = file("growing.len", Data("3000000".utf8))
    let growingPath = server.serve(.init(source: .file(growing), contentType: "audio/webm"))
    _ = Task.detached {
        let handle = FileHandle(forWritingAtPath: growing)!
        for start in stride(from: 100_000, to: 3_000_000, by: 290_000) {
            try await Task.sleep(for: .milliseconds(60))
            try handle.seekToEnd()
            handle.write(noise[start..<min(start + 290_000, 3_000_000)])
        }
        FileManager.default.createFile(atPath: growing + ".complete", contents: nil)
    }
    (response, data) = try await get(growingPath)
    check("a song still downloading is served whole", data == noise, "\(data.count)")
    let stuck = file("stuck", noise.prefix(1000))
    _ = file("stuck.grow", Data()); _ = file("stuck.len", Data("5000".utf8)); _ = file("stuck.failed", Data())
    let stuckPath = server.serve(.init(source: .file(stuck), contentType: "audio/webm"))
    let cut = try? await get(stuckPath)
    check("one that gave up is an error, not a short song", cut == nil || cut!.1.count < 5000 && cut!.0.expectedContentLength == 5000)
    check("the track before last is no longer served", try await get(path).0.statusCode == 404)

    // A stream that wants the app's headers, itself served by this server.
    let origin = CastHTTPServer(session: { _ in .shared })
    let originPort = try await origin.start()
    let far = origin.serve(.init(source: .file(file("far", noise)), contentType: "audio/mp4"))
    let near = server.serve(.init(source: .remote(URL(string: "http://127.0.0.1:\(originPort)\(far)")!, headers: ["X-Key": "1"]),
                                  contentType: "audio/mp4"))
    (response, data) = try await get(near, range: "bytes=5-")
    check("a remote stream is passed on in pieces", response.statusCode == 206 && data == noise[5...], "\(response.statusCode) \(data.count)")
    let closed = CastHTTPServer(session: { _ in nil })
    let closedPort = try await closed.start()
    let blocked = closed.serve(.init(source: .remote(URL(string: "http://127.0.0.1:1/")!, headers: [:]), contentType: "audio/mp4"))
    let (_, answer) = try await client.data(from: URL(string: "http://127.0.0.1:\(closedPort)\(blocked)")!)
    check("a proxy that refuses is never gone around", (answer as! HTTPURLResponse).statusCode == 502)
}

func formatChecks() throws {
    print("\n-- what a receiver is told --")
    func type(_ url: String, _ codec: String? = nil) -> String? { CastMediaFormat.contentType(ofStream: URL(string: url)!, codec: codec) }
    check("YouTube names its own type", type("https://r1.googlevideo.com/videoplayback?mime=audio%2Fwebm&itag=251", "Opus") == "audio/webm")
    check("a broadcast", type("https://m.googlevideo.com/x/index.m3u8", "Live HLS") == "application/x-mpegURL")
    check("FLAC", type("https://cdn/x", "FLAC") == "audio/flac")
    check("Dolby is refused", type("https://cdn/x.mp4", "EAC3-JOC") == nil)
    check("DSD is refused", type("https://cdn/x.dsf") == nil)

    let format = AVAudioFormat(standardFormatWithSampleRate: 44_100, channels: 2)!
    let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 88_200)!
    buffer.frameLength = 88_200
    for channel in 0..<2 { for i in 0..<88_200 { buffer.floatChannelData![channel][i] = Float(Int16(12_000 * sin(Double(i) * 0.03))) / 32_768 } }
    func write(_ name: String, _ codec: AudioFormatID) throws -> String {
        let url = folder.appendingPathComponent(name)
        var settings: [String: Any] = [AVFormatIDKey: codec, AVSampleRateKey: 44_100, AVNumberOfChannelsKey: 2]
        if codec == kAudioFormatAppleLossless { settings[AVEncoderBitDepthHintKey] = 16 }
        try AVAudioFile(forWriting: url, settings: settings).write(from: buffer)
        return url.path
    }
    let aac = try write("aac.m4a", kAudioFormatMPEG4AAC), alac = try write("alac.m4a", kAudioFormatAppleLossless)
    check("AAC in an .m4a", CastMediaFormat.contentType(ofFile: aac) == "audio/mp4")
    check("Apple Lossless in an .m4a is not passed off as AAC", CastMediaFormat.contentType(ofFile: alac) == nil)
    check("Opus in WebM named .m4a", CastMediaFormat.contentType(ofFile: file("cached.m4a", Data([0x1A, 0x45, 0xDF, 0xA3] + [UInt8](repeating: 0, count: 20)))) == "audio/webm")
    let copy = try CastMediaFormat.flacCopy(of: alac)
    check("Apple Lossless becomes FLAC", copy.flatMap { CastMediaFormat.contentType(ofFile: $0.path) } == "audio/flac")
    if let copy {
        let read = try AVAudioFile(forReading: copy)
        let back = AVAudioPCMBuffer(pcmFormat: read.processingFormat, frameCapacity: 88_200)!
        try read.read(into: back)
        let worst = (0..<Int(back.frameLength)).map { abs(back.floatChannelData![0][$0] - buffer.floatChannelData![0][$0]) }.max() ?? 1
        check("sample for sample", back.frameLength == 88_200 && worst == 0, "\(back.frameLength) \(worst)")
    }
    CastMediaFormat.removeCopies()
    check("copies are cleaned up", copy.map { !FileManager.default.fileExists(atPath: $0.path) } ?? false)
    check("DSD has no copy", try CastMediaFormat.flacCopy(of: file("x.dsf", Data("DSD ".utf8) + Data(count: 100))) == nil)
}

func protocolChecks() {
    print("\n-- frames --")
    let message = CastMessage(sourceId: "a", destinationId: "b", namespace: "c", payloadType: .string, payloadUtf8: String(repeating: "é", count: 300))
    let frame = CastFrame.encode(message)
    let decoder = CastFrame.Decoder()
    var out: [CastMessage] = []
    for byte in frame + frame { out += decoder.append(Data([byte])) }
    check("two frames, a byte at a time", out == [message, message])
    let bad = CastFrame.Decoder()
    _ = bad.append(Data([0x7F, 0xFF, 0xFF, 0xFF]))
    check("an absurd length is refused", bad.failed)
}

Task { @MainActor in
    do {
        protocolChecks()
        try formatChecks()
        try await httpChecks()
        try await sessionChecks(port: UInt16(CommandLine.arguments[1])!)
    } catch { check("ran to the end", false, "\(error)") }
    try? FileManager.default.removeItem(at: folder)
    print(failures == 0 ? "\nall \(checks) checks passed" : "\n\(failures) of \(checks) checks FAILED")
    exit(failures == 0 ? 0 : 1)
}
RunLoop.main.run()
