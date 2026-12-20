import Foundation
import CryptoKit

/// BitChord Connect's cryptography, byte for byte with `crypto.ts` in the
/// connect-spec scratch folder (and with the Kotlin half on Android). Change
/// one and the others together, and keep the shared vector in
/// `AppleApp/tests/Connect/main.swift` passing.
///
/// Pairing is an ephemeral P-256 ECDH whose six-digit code both screens show;
/// the pairing key comes out of the same secret. Each connection derives one
/// AES-256-GCM key per direction from it and both hellos' nonces; a frame is an
/// 8-byte big-endian counter, then the sealed JSON and its 16-byte tag.
enum ConnectCrypto {
    static let pairContext = "bitchord-connect/v1 pair"
    static let keyInfo = "bitchord-connect/v1 key"
    static let sessionInfo = "bitchord-connect/v1 session"
    static let nonceBytes = 16
    static let tagBytes = 16

    enum CryptoError: Error {
        case invalidPublicKey
        case invalidPrivateKey
    }

    static func nonce() -> Data {
        randomBytes(count: nonceBytes)
    }

    /// 12 random bytes as 24 hex characters: a device or peer id.
    static func randomId() -> String {
        randomBytes(count: 12).map { String(format: "%02x", $0) }.joined()
    }

    private static func randomBytes(count: Int) -> Data {
        var generator = SystemRandomNumberGenerator()
        return Data((0..<count).map { _ in UInt8.random(in: .min ... .max, using: &generator) })
    }

    /// An ephemeral P-256 key pair. `raw` is the 32-byte private scalar when a
    /// specific key is needed (the test vectors); nil generates a fresh one.
    static func generatePrivateKey(raw: Data? = nil) throws -> P256.KeyAgreement.PrivateKey {
        if let raw {
            guard raw.count == 32 else { throw CryptoError.invalidPrivateKey }
            return try P256.KeyAgreement.PrivateKey(rawRepresentation: raw)
        }
        return P256.KeyAgreement.PrivateKey()
    }

    /// The public half as X9.62 uncompressed, 65 bytes (`0x04 || x || y`).
    static func publicKeyBytes(_ privateKey: P256.KeyAgreement.PrivateKey) -> Data {
        privateKey.publicKey.x963Representation
    }

    /// The shared X coordinate, 32 bytes.
    static func agree(privateKey: P256.KeyAgreement.PrivateKey, peerPublicBytes: Data) throws -> Data {
        guard peerPublicBytes.count == 65, peerPublicBytes.first == 0x04 else {
            throw CryptoError.invalidPublicKey
        }
        let peerKey = try P256.KeyAgreement.PublicKey(x963Representation: peerPublicBytes)
        let secret = try privateKey.sharedSecretFromKeyAgreement(with: peerKey)
        // The raw bytes of a P-256 shared secret are the x coordinate, which
        // is what the other platforms' ECDH computeSecret returns.
        return secret.withUnsafeBytes { Data($0) }
    }

    static func transcript(clientId: String, serverId: String,
                           clientNonce: Data, serverNonce: Data,
                           clientPub: Data, serverPub: Data) -> Data {
        var data = Data()
        data.append(contentsOf: pairContext.utf8)
        data.append(0)
        data.append(contentsOf: clientId.utf8)
        data.append(0)
        data.append(contentsOf: serverId.utf8)
        data.append(0)
        data.append(clientNonce)
        data.append(serverNonce)
        data.append(clientPub)
        data.append(serverPub)
        return Data(SHA256.hash(data: data))
    }

    /// The six-digit code both screens show during pairing.
    static func pairingCode(shared: Data, script: Data) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: script, using: SymmetricKey(data: shared))
        let bytes = Data(mac)
        let n = bytes.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } & 0x7fffffff
        return String(format: "%06d", n % 1_000_000)
    }

    static func pairingKey(shared: Data, script: Data) -> Data {
        hkdf(ikm: shared, salt: script, info: keyInfo, length: 32)
    }

    /// The dialler's sending key and the listener's, in that order.
    static func sessionKeys(key: Data, clientNonce: Data, serverNonce: Data) -> (c2s: Data, s2c: Data) {
        var salt = Data()
        salt.append(clientNonce)
        salt.append(serverNonce)
        let okm = hkdf(ikm: key, salt: salt, info: sessionInfo, length: 64)
        return (okm.prefix(32), okm.suffix(32))
    }

    /// RFC 5869 HKDF-SHA256, matching `hkdfSync('sha256', ...)` exactly.
    static func hkdf(ikm: Data, salt: Data, info: String, length: Int) -> Data {
        let key = HKDF<SHA256>.deriveKey(
            inputKeyMaterial: SymmetricKey(data: ikm),
            salt: salt,
            info: Data(info.utf8),
            outputByteCount: length
        )
        return key.withUnsafeBytes { Data($0) }
    }
}

/// One session's two directions: seals with a rising counter, opens only
/// frames above the last. A frame is an 8-byte big-endian counter, then the
/// ciphertext, then the 16-byte GCM tag; the IV is four zero bytes followed by
/// the same counter.
///
/// The counter is lock-protected because seals happen on the main actor while
/// opens happen on the socket's read loop.
final class ConnectChannel: @unchecked Sendable {
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let lock = NSLock()
    private var sent: UInt64 = 0
    private var received: UInt64 = 0

    init(sendKey: Data, receiveKey: Data) {
        self.sendKey = SymmetricKey(data: sendKey)
        self.receiveKey = SymmetricKey(data: receiveKey)
    }

    func seal(_ plain: Data) -> Data {
        lock.lock()
        sent += 1
        let counter = sent
        lock.unlock()

        let box = try! AES.GCM.seal(plain, using: sendKey, nonce: nonce(for: counter))
        var frame = Data(capacity: 8 + box.ciphertext.count + ConnectCrypto.tagBytes)
        frame.append(bigEndian(counter))
        frame.append(box.ciphertext)
        frame.append(box.tag)
        return frame
    }

    /// Nil for anything forged, damaged or replayed.
    func open(_ frame: Data) -> Data? {
        guard frame.count >= 8 + ConnectCrypto.tagBytes else { return nil }
        let counter = frame.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }

        lock.lock()
        defer { lock.unlock() }
        guard counter > received else { return nil }

        do {
            let ciphertext = frame.subdata(in: 8..<(frame.count - ConnectCrypto.tagBytes))
            let tag = frame.suffix(ConnectCrypto.tagBytes)
            let box = try AES.GCM.SealedBox(nonce: nonce(for: counter), ciphertext: ciphertext, tag: tag)
            let plain = try AES.GCM.open(box, using: receiveKey)
            received = counter
            return plain
        } catch {
            return nil
        }
    }

    /// Twelve bytes: four zeros, then the counter big-endian.
    private func nonce(for counter: UInt64) -> AES.GCM.Nonce {
        var iv = Data(repeating: 0, count: 4)
        iv.append(bigEndian(counter))
        // The IV is built here at exactly 12 bytes, so this never fails.
        return try! AES.GCM.Nonce(data: iv)
    }

    private func bigEndian(_ value: UInt64) -> Data {
        var data = Data(capacity: 8)
        for shift in stride(from: 56, through: 0, by: -8) {
            data.append(UInt8(truncatingIfNeeded: value >> UInt64(shift)))
        }
        return data
    }
}
