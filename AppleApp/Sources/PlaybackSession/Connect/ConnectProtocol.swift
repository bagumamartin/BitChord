import Foundation

/// BitChord Connect's wire protocol, field for field with `protocol.ts` in the
/// connect-spec scratch folder (and with the Kotlin half on Android).
///
/// Every message carries a `t` discriminator. Handshake messages (hello, pair,
/// error) travel as plain JSON text frames; once a session is up every message
/// is sealed into a binary frame by `ConnectChannel` and the JSON rides inside
/// it. Field names, optionality and types here must not drift from the shared
/// spec: a phone and a desktop that disagree about one key can never pair.
///
/// Swift type names carry a `Connect` prefix (`ConnectState`, not `State`)
/// because the unprefixed names collide with SwiftUI and app types; the wire
/// keys are unchanged.

// MARK: - Constants

enum ConnectProtocol {
    static let version = 1
    static let service = "_bitchord._tcp"
    static let defaultPort: UInt16 = 47231
    static let path = "/connect"
    static let queueAhead = 150
    static let queueBehind = 20

    /// A YouTube video id: the only kind of track every side can play.
    static func isPortable(_ id: String) -> Bool {
        id.count == 11 && id.allSatisfy {
            $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-")
        }
    }
}

// MARK: - Shared values

enum ConnectRepeat: String, Codable, Sendable {
    case off, all, one
}

struct ConnectTrack: Codable, Sendable, Equatable {
    let id: String
    let title: String
    let artist: String?
    let artistId: String?
    let album: String?
    let albumId: String?
    let durationMs: Int?
    let thumbnail: String?
    let explicit: Bool?
    let video: Bool?
}

// MARK: - Handshake messages (plain JSON text frames)

struct ConnectHello: Codable, Sendable {
    let t: String
    let v: Int
    let id: String
    let name: String
    let platform: String
    let form: String
    let app: String
    /// Base64, 16 bytes.
    let nonce: String
    /// Listener only: it holds a pairing key for the dialler.
    let known: Bool?

    init(id: String, name: String, platform: String, form: String, app: String,
         nonce: String, known: Bool? = nil) {
        self.t = "hello"
        self.v = ConnectProtocol.version
        self.id = id
        self.name = name
        self.platform = platform
        self.form = form
        self.app = app
        self.nonce = nonce
        self.known = known
    }
}

struct ConnectPairOffer: Codable, Sendable {
    let t: String
    /// Base64 X9.62 uncompressed P-256 point, 65 bytes.
    let pub: String

    init(pub: String) {
        self.t = "pair"
        self.pub = pub
    }
}

struct ConnectReady: Codable, Sendable {
    let t: String
    let name: String?

    init(name: String? = nil) {
        self.t = "ready"
        self.name = name
    }
}

struct ConnectError: Codable, Sendable {
    let t: String
    let code: String
    let message: String?

    init(code: String, message: String? = nil) {
        self.t = "error"
        self.code = code
        self.message = message
    }
}

// MARK: - Session messages (sealed binary frames)

struct ConnectPing: Codable, Sendable {
    let t: String
    let at: Int64

    init(at: Int64) {
        self.t = "ping"
        self.at = at
    }
}

struct ConnectPong: Codable, Sendable {
    let t: String
    let at: Int64

    init(at: Int64) {
        self.t = "pong"
        self.at = at
    }
}

struct ConnectState: Codable, Sendable {
    let t: String
    /// Something is loaded and this device is the one playing it.
    let active: Bool
    let playing: Bool
    let buffering: Bool?
    let ended: Bool?
    let track: ConnectTrack?
    /// As of the moment the frame was sent.
    let positionMs: Int
    let durationMs: Int
    /// 0...1.
    let volume: Double
    let repeatMode: ConnectRepeat
    let shuffle: Bool
    /// How fast the track's own clock runs: 1, except while automix tempo-matches.
    let rate: Double?

    enum CodingKeys: String, CodingKey {
        case t, active, playing, buffering, ended, track
        case positionMs, durationMs, volume, shuffle, rate
        case repeatMode = "repeat"
    }

    init(active: Bool, playing: Bool, buffering: Bool? = nil, ended: Bool? = nil,
         track: ConnectTrack? = nil, positionMs: Int, durationMs: Int,
         volume: Double, repeatMode: ConnectRepeat, shuffle: Bool, rate: Double? = nil) {
        self.t = "state"
        self.active = active
        self.playing = playing
        self.buffering = buffering
        self.ended = ended
        self.track = track
        self.positionMs = positionMs
        self.durationMs = durationMs
        self.volume = volume
        self.repeatMode = repeatMode
        self.shuffle = shuffle
        self.rate = rate
    }
}

struct ConnectQueue: Codable, Sendable {
    let t: String
    /// A window of the queue; `index` is the playing track's place in it.
    let tracks: [ConnectTrack]
    let index: Int

    init(tracks: [ConnectTrack], index: Int) {
        self.t = "queue"
        self.tracks = tracks
        self.index = index
    }
}

/// "Play this here": the sender stops being the speaker and becomes the remote.
struct ConnectLoad: Codable, Sendable {
    let t: String
    let tracks: [ConnectTrack]
    let index: Int
    let positionMs: Int
    let playing: Bool
    let repeatMode: ConnectRepeat?
    let shuffle: Bool?

    enum CodingKeys: String, CodingKey {
        case t, tracks, index, positionMs, playing, shuffle
        case repeatMode = "repeat"
    }

    init(tracks: [ConnectTrack], index: Int, positionMs: Int, playing: Bool,
         repeatMode: ConnectRepeat? = nil, shuffle: Bool? = nil) {
        self.t = "load"
        self.tracks = tracks
        self.index = index
        self.positionMs = positionMs
        self.playing = playing
        self.repeatMode = repeatMode
        self.shuffle = shuffle
    }
}

enum ConnectControlAction: String, Sendable {
    case play, pause, seek, next, previous, jump, volume
    case repeatMode = "repeat"
    case shuffle, autoplay, stop
    /// Change nothing, only report State and Queue now.
    case sync
}

struct ConnectControl: Codable, Sendable {
    let t: String
    let action: String
    let positionMs: Int?
    /// jump: the track's id, as the last Queue listed it.
    let id: String?
    /// jump: its place in that Queue.
    let index: Int?
    /// volume: 0...1.
    let volume: Double?
    let repeatMode: ConnectRepeat?
    /// shuffle: on or off.
    let shuffle: Bool?
    /// autoplay: a setting both devices share, sent whenever either changes it.
    let autoplay: Bool?

    enum CodingKeys: String, CodingKey {
        case t, action, positionMs, id, index, volume, shuffle, autoplay
        case repeatMode = "repeat"
    }

    init(action: ConnectControlAction, positionMs: Int? = nil, id: String? = nil,
         index: Int? = nil, volume: Double? = nil, repeatMode: ConnectRepeat? = nil,
         shuffle: Bool? = nil, autoplay: Bool? = nil) {
        self.t = "control"
        self.action = action.rawValue
        self.positionMs = positionMs
        self.id = id
        self.index = index
        self.volume = volume
        self.repeatMode = repeatMode
        self.shuffle = shuffle
        self.autoplay = autoplay
    }
}

/// The sender has taken the music back; the receiver stops being the speaker.
struct ConnectRelease: Codable, Sendable {
    let t: String
    let stop: Bool?

    init(stop: Bool? = nil) {
        self.t = "release"
        self.stop = stop
    }
}

struct ConnectDeviceInfo: Codable, Sendable {
    let t: String
    let name: String

    init(name: String) {
        self.t = "device"
        self.name = name
    }
}

// MARK: - Discriminated decoding

/// Any message the wire can carry, decoded by its `t` discriminator.
enum ConnectMessage: Sendable {
    case hello(ConnectHello)
    case pairOffer(ConnectPairOffer)
    case ready(ConnectReady)
    case error(ConnectError)
    case ping(ConnectPing)
    case pong(ConnectPong)
    case state(ConnectState)
    case queue(ConnectQueue)
    case load(ConnectLoad)
    case control(ConnectControl)
    case release(ConnectRelease)
    case deviceInfo(ConnectDeviceInfo)

    static func decode(from data: Data) -> ConnectMessage? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["t"] as? String else { return nil }
        let decoder = JSONDecoder()
        switch type {
        case "hello":
            return (try? decoder.decode(ConnectHello.self, from: data)).map(ConnectMessage.hello)
        case "pair":
            return (try? decoder.decode(ConnectPairOffer.self, from: data)).map(ConnectMessage.pairOffer)
        case "ready":
            return (try? decoder.decode(ConnectReady.self, from: data)).map(ConnectMessage.ready)
        case "error":
            return (try? decoder.decode(ConnectError.self, from: data)).map(ConnectMessage.error)
        case "ping":
            return (try? decoder.decode(ConnectPing.self, from: data)).map(ConnectMessage.ping)
        case "pong":
            return (try? decoder.decode(ConnectPong.self, from: data)).map(ConnectMessage.pong)
        case "state":
            return (try? decoder.decode(ConnectState.self, from: data)).map(ConnectMessage.state)
        case "queue":
            return (try? decoder.decode(ConnectQueue.self, from: data)).map(ConnectMessage.queue)
        case "load":
            return (try? decoder.decode(ConnectLoad.self, from: data)).map(ConnectMessage.load)
        case "control":
            return (try? decoder.decode(ConnectControl.self, from: data)).map(ConnectMessage.control)
        case "release":
            return (try? decoder.decode(ConnectRelease.self, from: data)).map(ConnectMessage.release)
        case "device":
            return (try? decoder.decode(ConnectDeviceInfo.self, from: data)).map(ConnectMessage.deviceInfo)
        default:
            return nil
        }
    }
}

// MARK: - Encoding

protocol ConnectEncodable: Encodable {}

extension ConnectHello: ConnectEncodable {}
extension ConnectTrack: ConnectEncodable {}
extension ConnectPairOffer: ConnectEncodable {}
extension ConnectReady: ConnectEncodable {}
extension ConnectError: ConnectEncodable {}
extension ConnectPing: ConnectEncodable {}
extension ConnectPong: ConnectEncodable {}
extension ConnectState: ConnectEncodable {}
extension ConnectQueue: ConnectEncodable {}
extension ConnectLoad: ConnectEncodable {}
extension ConnectControl: ConnectEncodable {}
extension ConnectRelease: ConnectEncodable {}
extension ConnectDeviceInfo: ConnectEncodable {}

enum ConnectWire {
    // A fresh encoder per call: JSONEncoder is not documented as safe for
    // concurrent use, and session frames are sealed from more than one queue.
    private static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }

    /// The JSON text of a handshake message, as a text frame carries it.
    static func encode(_ message: ConnectEncodable) -> String? {
        guard let data = try? makeEncoder().encode(message) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    /// The JSON body of a session message, before it is sealed into a frame.
    static func encodeData(_ message: ConnectEncodable) -> Data? {
        try? makeEncoder().encode(message)
    }
}

/// Milliseconds since the epoch, the clock `ping`/`pong` and `State` speak.
func connectNowMs() -> Int64 {
    Int64(Date().timeIntervalSince1970 * 1000)
}
