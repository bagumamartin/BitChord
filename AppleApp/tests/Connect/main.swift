import Foundation

// BitChord Connect crypto vectors, from the app's own sources.
//
// The same vector as crypto.test.ts in the connect-spec scratch folder (and
// the phone's ConnectCryptoTest). A difference between the two is a phone and
// a Mac that can never pair: change both or neither. This file compiles
// standalone with ConnectCrypto.swift and ConnectProtocol.swift; see
// scripts/check-connect-crypto.sh.

var failures = 0
var checks = 0

func check(_ label: String, _ ok: Bool, _ detail: String = "") {
    checks += 1
    if ok {
        print("  ok   \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    } else {
        failures += 1
        print("  FAIL \(label)\(detail.isEmpty ? "" : " — \(detail)")")
    }
}

func hex(_ string: String) -> Data {
    var data = Data()
    var index = string.startIndex
    while index < string.endIndex {
        let next = string.index(index, offsetBy: 2)
        data.append(UInt8(string[index..<next], radix: 16)!)
        index = next
    }
    return data
}

func hexString(_ data: Data) -> String {
    data.map { String(format: "%02x", $0) }.joined()
}

print("connect crypto: byte-for-byte with the shared vector")

// ---- the shared vector ----------------------------------------------------

let client = try ConnectCrypto.generatePrivateKey(raw: hex(String(repeating: "11", count: 32)))
let server = try ConnectCrypto.generatePrivateKey(raw: hex(String(repeating: "22", count: 32)))
let clientNonce = hex("000102030405060708090a0b0c0d0e0f")
let serverNonce = hex("101112131415161718191a1b1c1d1e1f")

let clientPub = ConnectCrypto.publicKeyBytes(client)
let serverPub = ConnectCrypto.publicKeyBytes(server)

check("the public key is a 65-byte uncompressed point", clientPub.count == 65 && clientPub.first == 0x04)
check(
    "client public key matches",
    hexString(clientPub) == "040217e617f0b6443928278f96999e69a23a4f2c152bdf6d6cdf66e5b80282d4ed194a7debcb97712d2dda3ca85aa8765a56f45fc758599652f2897c65306e5794"
)

let shared = try ConnectCrypto.agree(privateKey: client, peerPublicBytes: serverPub)
let sharedBack = try ConnectCrypto.agree(privateKey: server, peerPublicBytes: clientPub)
check("both sides agree on the same secret", shared == sharedBack)
check(
    "the shared secret matches",
    hexString(shared) == "ccfc261f58193c98ca4ad4a53bbac6f0ee29bc4d48438090446908622ca79af6"
)

let script = ConnectCrypto.transcript(
    clientId: "pc-1", serverId: "phone-1",
    clientNonce: clientNonce, serverNonce: serverNonce,
    clientPub: clientPub, serverPub: serverPub
)
check(
    "the transcript matches",
    hexString(script) == "917f3df64a233368e3e6fd15c9a0299a88097a7e5f5c85373af37c212eb2cecd"
)
check("the pairing code matches", ConnectCrypto.pairingCode(shared: shared, script: script) == "015679")

let key = ConnectCrypto.pairingKey(shared: shared, script: script)
check(
    "the pairing key matches",
    hexString(key) == "4395c41fe2edb50476682d294cc441beb83c3721cb756b86afe3a516db84d6bb"
)

let (c2s, s2c) = ConnectCrypto.sessionKeys(key: key, clientNonce: clientNonce, serverNonce: serverNonce)
check(
    "the dialler's sending key matches",
    hexString(c2s) == "5a1cc364da8fec0cff7e5e1e14bab99412c950ea5b07f52ebad3144feed8c4cd"
)
check(
    "the listener's sending key matches",
    hexString(s2c) == "5e0773202f352971f0ee9669dadf26d312e69dcb487e563f048af3bf45471565"
)

// ---- the frame ------------------------------------------------------------

let channel = ConnectChannel(sendKey: c2s, receiveKey: s2c)
let frame = channel.seal(Data("{\"t\":\"ready\"}".utf8))
check(
    "the sealed frame matches",
    hexString(frame) == "0000000000000001127adc3851297a36a8a24bdb9988b8f379cba30a0503bff86b86cd81b0"
)

let phone = ConnectChannel(sendKey: s2c, receiveKey: c2s)
check(
    "the other side opens the frame",
    phone.open(frame).map { String(data: $0, encoding: .utf8) } == "{\"t\":\"ready\"}"
)
check("a replayed frame is rejected", phone.open(frame) == nil)

// A second seal rises the counter, and the other side follows it.
let second = channel.seal(Data("{\"t\":\"ping\",\"at\":1}".utf8))
check("the counter rises", hexString(second.prefix(8)) == "0000000000000002")
check(
    "the other side opens the second frame",
    phone.open(second).map { String(data: $0, encoding: .utf8) } == "{\"t\":\"ping\",\"at\":1}"
)

// A frame whose tag was damaged after sealing must not open.
var forged = second
forged[forged.count - 1] = forged[forged.count - 1] ^ 0xff
check("a forged frame is rejected", phone.open(forged) == nil)

// ---- the wire format ------------------------------------------------------

print("connect protocol: field-for-field with the shared spec")

func wireKeys(_ message: ConnectEncodable) -> [String] {
    guard let data = ConnectWire.encodeData(message),
          let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
    return object.keys.sorted()
}

check(
    "hello carries exactly the spec's fields",
    wireKeys(ConnectHello(id: "i", name: "n", platform: "p", form: "f", app: "a",
                          nonce: "AA==", known: true))
        == ["app", "form", "id", "known", "name", "nonce", "platform", "t", "v"]
)
check(
    "hello omits `known` when it is nil",
    wireKeys(ConnectHello(id: "i", name: "n", platform: "p", form: "f", app: "a", nonce: "AA=="))
        == ["app", "form", "id", "name", "nonce", "platform", "t", "v"]
)
check("pair carries pub", wireKeys(ConnectPairOffer(pub: "AA==")) == ["pub", "t"])
check("ready carries name", wireKeys(ConnectReady(name: "n")) == ["name", "t"])
check("error carries code", wireKeys(ConnectError(code: "declined")) == ["code", "t"])
check(
    "state spells repeat as `repeat`",
    wireKeys(ConnectState(active: true, playing: true, positionMs: 0, durationMs: 1,
                          volume: 1, repeatMode: .off, shuffle: false))
        == ["active", "durationMs", "playing", "positionMs", "repeat", "shuffle", "t", "volume"]
)
check(
    "control spells repeat as `repeat`",
    wireKeys(ConnectControl(action: .repeatMode, repeatMode: .all))
        == ["action", "repeat", "t"]
)
check(
    "load spells repeat as `repeat`",
    wireKeys(ConnectLoad(tracks: [], index: 0, positionMs: 0, playing: true, repeatMode: .one))
        == ["index", "playing", "positionMs", "repeat", "t", "tracks"]
)
check(
    "a track carries the spec's fields",
    wireKeys(ConnectTrack(id: "dQw4w9WgXcQ", title: "T", artist: "A", artistId: nil,
                          album: nil, albumId: nil, durationMs: 1000, thumbnail: nil,
                          explicit: nil, video: nil))
        == ["artist", "durationMs", "id", "title"]
)

// Round-trip through the discriminator.
let stateJSON = ConnectWire.encodeData(ConnectState(
    active: true, playing: true, track: ConnectTrack(
        id: "dQw4w9WgXcQ", title: "T", artist: "A", artistId: nil, album: nil,
        albumId: nil, durationMs: 1000, thumbnail: nil, explicit: nil, video: nil
    ),
    positionMs: 90_500, durationMs: 200_000, volume: 0.9, repeatMode: .all, shuffle: true, rate: 1
))!
if case let .state(decoded)? = ConnectMessage.decode(from: stateJSON) {
    check("a state round-trips through the discriminator",
          decoded.playing && decoded.positionMs == 90_500 && decoded.repeatMode == .all
              && decoded.track?.id == "dQw4w9WgXcQ")
} else {
    check("a state round-trips through the discriminator", false)
}

let helloJSON = ConnectWire.encode(ConnectHello(
    id: "abc", name: "Phone", platform: "iOS", form: "phone", app: "bitchord-apple",
    nonce: clientNonce.base64EncodedString(), known: false
))!
if case let .hello(decoded)? = ConnectMessage.decode(from: Data(helloJSON.utf8)) {
    check("a hello round-trips through the discriminator",
          decoded.v == 1 && decoded.id == "abc" && decoded.known == false
              && decoded.nonce == clientNonce.base64EncodedString())
} else {
    check("a hello round-trips through the discriminator", false)
}

check("a YouTube id is portable", ConnectProtocol.isPortable("dQw4w9WgXcQ"))
check("a local path is not portable", !ConnectProtocol.isPortable("/tmp/song.mp3"))

// The device holding the remote: what it shows between asking and being told.
do {
    func report(_ id: String, at seconds: Double, playing: Bool = true, active: Bool = true, ended: Bool? = nil) -> ConnectState {
        ConnectState(active: active, playing: playing, ended: ended, track: ConnectTrack(
            id: id, title: "T", artist: nil, artistId: nil, album: nil, albumId: nil,
            durationMs: nil, thumbnail: nil, explicit: nil, video: nil
        ), positionMs: Int(seconds * 1000), durationMs: 200_000, volume: 1, repeatMode: .off, shuffle: false)
    }
    var remote = ConnectRemote()
    remote.asked(for: "new", at: 0, play: true, now: 100)
    check("a song asked for is loading", remote.phase == .loading)
    check("a report about the song before is not believed", !remote.heard(report("old", at: 90), now: 101) && remote.phase == .loading)
    check("the song's own report is", remote.heard(report("new", at: 1), now: 102) && remote.phase == .playing)
    check("the clock runs between reports", abs(remote.position(now: 105) - 4) < 0.01)
    check("and stops at the end", remote.position(now: 900) == 200)

    remote.askedToSeek(to: 60, now: 110)
    _ = remote.heard(report("new", at: 9), now: 110.2)
    check("a seek is not undone by a report on its way", remote.position(now: 110.3) == 60)
    _ = remote.heard(report("new", at: 60.5), now: 110.8)
    check("and is followed once it lands", abs(remote.position(now: 111.8) - 61.5) < 0.01)

    remote.askedToPlay(false, now: 112)
    let stopped = remote.position(now: 112)
    check("a pause shows at once", remote.phase == .paused && abs(stopped - 61.7) < 0.01)
    _ = remote.heard(report("new", at: 62), now: 112.1)
    check("and a report on its way does not undo it", remote.phase == .paused && !remote.wantsPlay)
    check("or start its clock", remote.position(now: 113) == 62)
    _ = remote.heard(report("new", at: 62, playing: false), now: 112.5)
    check("nor does the clock run", remote.position(now: 120) == 62)

    remote.askedToPlay(true, now: 121)
    _ = remote.heard(report("new", at: 62, playing: false), now: 121.1)
    check("Play is not undone by a report on its way either", remote.wantsPlay && remote.phase == .loading)
    _ = remote.heard(report("new", at: 70), now: 130)
    check("Play pressed on the other device shows here", remote.phase == .playing && remote.wantsPlay)
    _ = remote.heard(report("new", at: 200, playing: false, ended: true), now: 131)
    check("a track that ended says so", remote.phase == .ended)

    remote.asked(for: "never", at: 0, play: true, now: 200)
    check("one that never starts is given up on", remote.heard(report("other", at: 3), now: 213) && remote.phase == .playing)
    _ = remote.heard(report("other", at: 4, playing: false, active: false), now: 214)
    check("the other device letting go is a pause", remote.phase == .paused)

    let ours = ["a", "b", "c"]
    check("a shorter window is the same queue", !ConnectRemote.upcomingChanged(theirs: ["a", "b"], ours: ours))
    check("tracks added at its end are not", ConnectRemote.upcomingChanged(theirs: ours + ["d"], ours: ours))
    check("another order is not", ConnectRemote.upcomingChanged(theirs: ["a", "c", "b"], ours: ours))
}

print("")
if failures == 0 {
    print("connect: all \(checks) checks passed")
} else {
    print("connect: \(failures) of \(checks) checks FAILED")
}
exit(failures == 0 ? 0 : 1)
