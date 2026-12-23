import Foundation

/// The CASTV2 wire protocol, spoken directly to a Cast receiver.
///
/// A frame is a 4-byte big-endian length followed by a `CastMessage` protobuf.
/// The protobuf carries an envelope — source, destination, namespace, payload
/// type — and the payload itself is a JSON string (or opaque binary) whose
/// shape depends on the namespace. This file is the encoder/decoder and the
/// payload types; it has no network or UI dependencies so the session logic
/// and the tests can drive it without sockets.

// MARK: - Protobuf wire format

/// Minimal protobuf encoding: varints, tags, length-delimited fields. Only
/// what `CastMessage` needs — no nested messages, no fixed32/64, no groups.
enum CastProto {
    static let wireVarint = 0
    static let wireLengthDelimited = 2

    static func encodeVarint(_ value: UInt64) -> Data {
        var data = Data()
        var v = value
        while v >= 0x80 {
            data.append(UInt8((v & 0x7F) | 0x80))
            v >>= 7
        }
        data.append(UInt8(v & 0x7F))
        return data
    }

    /// Reads a varint at `offset`, advancing it past the bytes consumed.
    /// Returns nil on a truncated or over-long (malformed) varint.
    static func decodeVarint(_ data: Data, at offset: inout Int) -> UInt64? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        while offset < data.count && shift < 64 {
            let byte = data[offset]
            offset += 1
            result |= UInt64(byte & 0x7F) << shift
            if byte < 0x80 { return result }
            shift += 7
        }
        return nil
    }

    static func encodeTag(field: Int, wireType: Int) -> Data {
        encodeVarint(UInt64((field << 3) | wireType))
    }

    static func encodeIntField(field: Int, _ value: Int64) -> Data {
        var data = encodeTag(field: field, wireType: wireVarint)
        data.append(encodeVarint(UInt64(bitPattern: value)))
        return data
    }

    static func encodeStringField(field: Int, _ value: String) -> Data {
        encodeBytesField(field: field, Data(value.utf8))
    }

    static func encodeBytesField(field: Int, _ value: Data) -> Data {
        var data = encodeTag(field: field, wireType: wireLengthDelimited)
        data.append(encodeVarint(UInt64(value.count)))
        data.append(value)
        return data
    }

    /// One decoded field. `varint` is set for wire type 0, `bytes` for wire
    /// type 2; the other is nil. Fixed-width and group fields are rejected.
    struct Field {
        let number: Int
        let wireType: Int
        let varint: UInt64?
        let bytes: Data?
    }

    /// Decodes every field in `data`. Returns nil when any field is malformed
    /// (bad varint, truncated length, unknown wire type) so a corrupt frame
    /// drops cleanly instead of crashing the read loop.
    static func decodeFields(_ data: Data) -> [Field]? {
        var fields: [Field] = []
        var offset = 0
        while offset < data.count {
            guard let tag = decodeVarint(data, at: &offset) else { return nil }
            let number = Int(tag >> 3)
            let wireType = Int(tag & 0x07)
            guard number > 0 else { return nil }
            switch wireType {
            case wireVarint:
                guard let value = decodeVarint(data, at: &offset) else { return nil }
                fields.append(Field(number: number, wireType: wireType, varint: value, bytes: nil))
            case wireLengthDelimited:
                guard let length = decodeVarint(data, at: &offset),
                      length <= UInt64(data.count - offset) else { return nil }
                let end = offset + Int(length)
                fields.append(Field(
                    number: number, wireType: wireType, varint: nil,
                    bytes: data.subdata(in: offset..<end)
                ))
                offset = end
            default:
                // Fixed32/64 and groups are not used by CastMessage; refuse
                // rather than guess at their length.
                return nil
            }
        }
        return fields
    }
}

// MARK: - CastMessage

/// The protobuf envelope every CASTV2 frame carries.
struct CastMessage: Equatable, Sendable {
    enum PayloadType: Int64, Sendable {
        case string = 0
        case binary = 1
    }

    /// Field 1. Always 0 (CASTV2_1_0) in practice; kept as the raw varint.
    var protocolVersion: Int64 = 0
    /// Field 2. The sender's id, e.g. "sender-0".
    var sourceId: String
    /// Field 3. The destination, e.g. "receiver-0" or a transport id.
    var destinationId: String
    /// Field 4. e.g. "urn:x-cast:com.google.cast.tp.connection".
    var namespace: String
    /// Field 5.
    var payloadType: PayloadType
    /// Field 6, when payloadType is .string.
    var payloadUtf8: String?
    /// Field 7, when payloadType is .binary.
    var payloadBinary: Data?

    func encode() -> Data {
        var data = Data()
        data.append(CastProto.encodeIntField(field: 1, protocolVersion))
        data.append(CastProto.encodeStringField(field: 2, sourceId))
        data.append(CastProto.encodeStringField(field: 3, destinationId))
        data.append(CastProto.encodeStringField(field: 4, namespace))
        data.append(CastProto.encodeIntField(field: 5, payloadType.rawValue))
        if let payloadUtf8 {
            data.append(CastProto.encodeStringField(field: 6, payloadUtf8))
        }
        if let payloadBinary {
            data.append(CastProto.encodeBytesField(field: 7, payloadBinary))
        }
        return data
    }

    static func decode(_ data: Data) -> CastMessage? {
        guard let fields = CastProto.decodeFields(data) else { return nil }
        var message = CastMessage(
            sourceId: "", destinationId: "", namespace: "",
            payloadType: .string, payloadUtf8: nil, payloadBinary: nil
        )
        for field in fields {
            switch field.number {
            case 1:
                guard let v = field.varint else { return nil }
                message.protocolVersion = Int64(bitPattern: v)
            case 2:
                guard let b = field.bytes, let s = String(data: b, encoding: .utf8) else { return nil }
                message.sourceId = s
            case 3:
                guard let b = field.bytes, let s = String(data: b, encoding: .utf8) else { return nil }
                message.destinationId = s
            case 4:
                guard let b = field.bytes, let s = String(data: b, encoding: .utf8) else { return nil }
                message.namespace = s
            case 5:
                guard let v = field.varint,
                      let type = PayloadType(rawValue: Int64(bitPattern: v)) else { return nil }
                message.payloadType = type
            case 6:
                guard let b = field.bytes, let s = String(data: b, encoding: .utf8) else { return nil }
                message.payloadUtf8 = s
            case 7:
                message.payloadBinary = field.bytes
            default:
                break
            }
        }
        guard !message.sourceId.isEmpty, !message.destinationId.isEmpty,
              !message.namespace.isEmpty else { return nil }
        return message
    }
}

// MARK: - Framing

enum CastFrame {
    /// Frames over this size are rejected; a receiver never sends one and a
    /// corrupt length prefix must not make us allocate without bound.
    static let maxFrameSize = 64 * 1024

    /// The 4-byte big-endian length prefix plus the protobuf body.
    static func encode(_ message: CastMessage) -> Data {
        let body = message.encode()
        var frame = Data(capacity: 4 + body.count)
        let length = UInt32(body.count)
        frame.append(UInt8((length >> 24) & 0xFF))
        frame.append(UInt8((length >> 16) & 0xFF))
        frame.append(UInt8((length >> 8) & 0xFF))
        frame.append(UInt8(length & 0xFF))
        frame.append(body)
        return frame
    }

    /// Incremental decoder: bytes arrive in arbitrary chunks, so the decoder
    /// holds a partial buffer and emits each complete frame as it finishes.
    /// Oversized length prefixes and malformed protobufs are dropped (the
    /// connection is expected to close after a protocol error; the decoder
    /// itself never crashes).
    final class Decoder {
        private var buffer = Data()
        /// Set when a frame was dropped for being oversized or malformed; the
        /// owner should treat the connection as broken.
        private(set) var failed = false

        func append(_ data: Data) -> [CastMessage] {
            guard !failed else { return [] }
            buffer.append(data)
            var messages: [CastMessage] = []
            while true {
                guard buffer.count >= 4 else { break }
                // Read the big-endian length byte-by-byte; bindMemory would
                // require alignment the buffer does not guarantee. Indices
                // are startIndex-based because removeFirst shifts them.
                let start = buffer.startIndex
                let length = UInt32(buffer[start]) << 24
                    | UInt32(buffer[buffer.index(after: start)]) << 16
                    | UInt32(buffer[buffer.index(start, offsetBy: 2)]) << 8
                    | UInt32(buffer[buffer.index(start, offsetBy: 3)])
                guard length <= maxFrameSize else { failed = true; buffer.removeAll(); return [] }
                guard buffer.count >= 4 + Int(length) else { break }
                let body = buffer.subdata(in: (start + 4)..<(start + 4 + Int(length)))
                buffer.removeFirst(4 + Int(length))
                guard let message = CastMessage.decode(body) else {
                    failed = true
                    buffer.removeAll()
                    return messages
                }
                messages.append(message)
            }
            return messages
        }
    }
}

// MARK: - Namespaces

enum CastNamespace {
    static let connection = "urn:x-cast:com.google.cast.tp.connection"
    static let heartbeat = "urn:x-cast:com.google.cast.tp.heartbeat"
    static let receiver = "urn:x-cast:com.google.cast.receiver"
    static let media = "urn:x-cast:com.google.cast.media"
}

/// The well-known destination ids. "receiver-0" is the receiver itself; a
/// launched app gets its own transport id back in RECEIVER_STATUS.
enum CastDestination {
    static let receiver = "receiver-0"
    static let sender = "sender-0"
}

/// The Default Media Receiver's app id. It plays audio given a URL; no custom
/// receiver is registered, so this is the only app id used.
let castDefaultMediaReceiverAppId = "CC1AD845"

// MARK: - Payload types

/// `tp.connection` payload: `{"type":"CONNECT"}` / `{"type":"CLOSE"}`.
struct CastConnectionPayload: Codable, Equatable, Sendable {
    let type: String
    /// Set on CLOSE from the receiver side.
    let reason: String?
}

/// `tp.heartbeat` payload: `{"type":"PING"}` / `{"type":"PONG"}`.
struct CastHeartbeatPayload: Codable, Equatable, Sendable {
    let type: String
}

/// `receiver` namespace payloads. The same struct covers requests (LAUNCH,
/// GET_STATUS, SET_VOLUME, STOP) and the receiver's answers (RECEIVER_STATUS,
/// LAUNCH_STATUS) — the `type` field says which.
struct CastReceiverPayload: Codable, Sendable {
    let type: String
    let requestId: Int?
    let appId: String?
    let volume: CastVolume?
    let status: CastReceiverStatus?
    /// The running app a STOP names.
    var sessionId: String? = nil

    enum CodingKeys: String, CodingKey {
        case type, requestId, appId, volume, status, sessionId
    }
}

struct CastVolume: Codable, Equatable, Sendable {
    var level: Float?
    var muted: Bool?
}

struct CastReceiverStatus: Codable, Sendable {
    let applications: [CastApplication]?
    let volume: CastVolume?
}

struct CastApplication: Codable, Sendable {
    let appId: String?
    let appType: String?
    let displayName: String?
    let sessionId: String?
    /// The transport id to address media-namespace messages to.
    let transportId: String?
    let statusText: String?
}

/// `media` namespace payloads. Covers LOAD, PLAY, PAUSE, SEEK, STOP,
/// GET_STATUS requests and the MEDIA_STATUS answer.
struct CastMediaPayload: Codable, Sendable {
    let type: String
    let requestId: Int?
    let mediaSessionId: Int?
    let media: CastMediaInfo?
    let autoplay: Bool?
    let currentTime: Double?
    let status: [CastMediaStatus]?
    let volume: CastVolume?
    /// The running app a LOAD is for.
    var sessionId: String? = nil

    enum CodingKeys: String, CodingKey {
        case type, requestId, mediaSessionId, media, autoplay,
             currentTime, status, volume, sessionId
    }
}

/// The `media` object inside a LOAD request or a MEDIA_STATUS answer. The
/// receiver's MEDIA_STATUS may carry only a subset of these fields, so all
/// but `contentId` are optional.
struct CastMediaInfo: Codable, Sendable {
    let contentId: String?
    let contentType: String?
    let streamType: String?
    let metadata: CastMediaMetadata?
    let duration: Double?

    enum CodingKeys: String, CodingKey {
        case contentId, contentType, streamType, metadata, duration
    }
}

struct CastMediaMetadata: Codable, Sendable {
    /// 0 = generic, 1 = movie, 2 = TV, 3 = music track.
    let metadataType: Int?
    let title: String?
    let artist: String?
    let albumName: String?
    let images: [CastImage]?

    enum CodingKeys: String, CodingKey {
        case metadataType, title, artist, albumName, images
    }
}

struct CastImage: Codable, Sendable {
    let url: String
}

/// One entry of a MEDIA_STATUS `status` array.
struct CastMediaStatus: Codable, Sendable {
    let mediaSessionId: Int?
    let playerState: String?
    let idleReason: String?
    let currentTime: Double?
    let volume: CastVolume?
    let media: CastMediaInfo?
    let currentItemId: Int?
    let playbackRate: Double?
}

// MARK: - Player / idle state strings

enum CastPlayerState {
    static let idle = "IDLE"
    static let buffering = "BUFFERING"
    static let paused = "PAUSED"
    static let playing = "PLAYING"
}

enum CastIdleReason {
    static let cancelled = "CANCELLED"
    static let interrupted = "INTERRUPTED"
    static let finished = "FINISHED"
    static let error = "ERROR"
}

// MARK: - JSON helpers

enum CastJSON {
    static func encode<T: Encodable>(_ value: T) -> String? {
        let encoder = JSONEncoder()
        // Cast receivers expect standard JSON; escaped slashes (\/ ) are valid
        // but unusual and make debugging harder.
        encoder.outputFormatting = [.withoutEscapingSlashes]
        guard let data = try? encoder.encode(value) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    static func decode<T: Decodable>(_ type: T.Type, from string: String?) -> T? {
        guard let string, let data = string.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }
}
