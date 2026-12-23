import Foundation
import BitChordShared

enum DiskCache { static func allowLockedPlayback(_ url: URL) {} }
enum AudioDownloadContainer { static func validate(_ path: String) throws {} }
typealias DownloadProgressHandler = @Sendable (Int64, Int64?) -> Void
@MainActor final class DownloadStore {
    static let shared = DownloadStore()
    func waitUntilReady() async {}
    func networkPolicyChanged() {}
}

let server = Process(), output = Pipe(), input = Pipe()
server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
server.arguments = [CommandLine.arguments[1]]
server.standardOutput = output; server.standardInput = input
try server.run()
func line() -> String {
    var data = Data()
    while let b = try? output.fileHandleForReading.read(upToCount: 1), b.first != 10, !b.isEmpty { data += b }
    return String(decoding: data, as: UTF8.self)
}
let ports = line().split(separator: " ").compactMap { Int($0) }
func seen() -> String { input.fileHandleForWriting.write(Data("?\n".utf8)); return line() }

var checks = 0, failures = 0
func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
    checks += 1; if !ok { failures += 1 }
    print(ok ? "  ok   \(name)" : "  FAIL \(name) \(detail())")
}
func use(_ proto: String, _ port: Int, user: String = "", password: String = "") {
    let doc: [String: Any] = ["mode": "proxy", "protocol": proto, "host": "127.0.0.1", "port": port, "username": user, "password": password]
    SourceResolverBridge.shared.route = String(decoding: try! JSONSerialization.data(withJSONObject: doc), as: UTF8.self)
    ProxyTransport.shared.invalidateProxiedSessions()
}
let expected = Data((0..<300_000).map { UInt8($0 * 7 % 251) })
let folder = FileManager.default.temporaryDirectory.appendingPathComponent("proxy-verify-\(UUID().uuidString)")
let downloads = FileDownloadTransport(directory: folder, configuration: .ephemeral)

func fetch() async -> Data? {
    let url = URL(string: "http://media.example.test/song.flac")!
    guard let session = ProxyTransport.shared.session(for: url) else { return nil }
    return try? await session.data(from: url).0
}
func save() async -> Result<Data, Error> {
    do {
        let path = try await downloads.download(id: UUID().uuidString, url: URL(string: "http://files.example.test/song.flac")!,
                                                headers: [:], allowsCellular: true) { _, _ in }
        return .success(try Data(contentsOf: URL(fileURLWithPath: path)))
    } catch { return .failure(error) }
}
func echo() async -> String? {
    let url = URL(string: "ws://party.example.test/room")!
    guard let session = ProxyTransport.shared.webSocketSession(for: url) else { return nil }
    defer { session.invalidateAndCancel() }
    let task = session.webSocketTask(with: url); task.resume()
    do {
        try await task.send(.string("hello"))
        if case .string(let text) = try await task.receive() { return text }
    } catch {}
    return nil
}
func within<T: Sendable>(_ seconds: Double, _ work: @escaping @Sendable () async -> T) async -> T? {
    await withTaskGroup(of: T?.self) { group in
        group.addTask { await work() }
        group.addTask { try? await Task.sleep(for: .seconds(seconds)); return nil }
        let first = await group.next()!; group.cancelAll(); return first
    }
}

let login = ("listener", "s3cret:word")
for (name, proto, port, user) in [("HTTP proxy", "HTTP", ports[0], false), ("HTTP proxy with a login", "HTTP", ports[1], true),
                                  ("SOCKS5 proxy", "SOCKS5", ports[2], false), ("SOCKS5 proxy with a login", "SOCKS5", ports[3], true)] {
    use(proto, port, user: user ? login.0 : "", password: user ? login.1 : "")
    _ = seen()
    let page = await within(10) { await fetch() } ?? nil
    let a = seen(); check("\(name): a request arrives whole", page == expected, a)
    check("\(name): the proxy resolves the name", a.contains("media.example.test"), a)
    let file = await within(10) { await save() }
    let b = seen()
    check("\(name): a download arrives whole", (try? file?.get()) == expected, "\(String(describing: file)) \(b)")
    check("\(name): the download went through the proxy", b.contains("files.example.test"), b)
    let text = await within(10) { await echo() } ?? nil
    let c = seen(); check("\(name): a web socket opens and answers", text == "hello" && c.contains("party.example.test"), c)
}

// A wrong password, a dead proxy or a broken route must fail, never go around.
use("SOCKS5", ports[3], user: "listener", password: "wrong")
check("a wrong SOCKS5 password fails", (await within(5) { await fetch() } ?? nil) != expected)
use("HTTP", ports[1], user: "listener", password: "wrong")
check("a wrong HTTP password does not deliver the file", (await within(5) { await fetch() } ?? nil) != expected)
let bad = await within(10) { await save() }
check("a wrong HTTP password fails a download", (try? bad?.get()) == nil)
SourceResolverBridge.shared.route = #"{"mode":"blocked"}"#
let u = URL(string: "wss://gateway.example.test")!
check("a broken route gives no session", ProxyTransport.shared.session(for: u) == nil && ProxyTransport.shared.webSocketSession(for: u) == nil)
if case .failure = await save() { check("a broken route fails a download", true) } else { check("a broken route fails a download", false) }

server.terminate(); try? FileManager.default.removeItem(at: folder)
print("\n\(checks) checks, \(failures) failures"); exit(failures == 0 ? 0 : 1)
