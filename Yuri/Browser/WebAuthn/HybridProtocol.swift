import Foundation
import CryptoKit
import CommonCrypto

/// FIDO "hybrid" (caBLE v2) — the protocol core for the desktop side, ported from Chromium's
/// device/fido/cable (v2_handshake.cc, noise.cc, fido_tunnel_device.cc). No I/O here:
/// QR code contents, key derivation, BLE advert decryption, tunnel URLs, the Noise KNpsk0
/// handshake and record encryption. Byte orders follow Chromium exactly (see comments).
enum Hybrid {
    // MARK: Key derivation

    enum DerivedValue: UInt32 {
        case eidKey = 1
        case tunnelID = 2
        case psk = 3
    }

    /// HKDF-SHA256(IKM = secret, salt = nonce, info = type as 4-byte little-endian).
    static func derive(_ secret: Data, salt: Data, _ type: DerivedValue, length: Int) -> Data {
        let info = withUnsafeBytes(of: type.rawValue.littleEndian) { Data($0) }
        let key = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: secret), salt: salt, info: info,
                                         outputByteCount: length)
        return key.withUnsafeBytes { Data($0) }
    }

    // MARK: QR code

    /// "FIDO:/" + digit-encoded canonical CBOR: {0: compressed identity key, 1: secret,
    /// 2: number of known tunnel domains (2), 3: unix time, 4: linking offered (false), 5: "mc"/"ga"}.
    static func qrString(identity: P256.KeyAgreement.PublicKey, secret: Data, isCreate: Bool, time: Date = .now) -> String {
        let cbor = CBOR.map([
            (.int(0), .bytes(identity.compressedRepresentation)),
            (.int(1), .bytes(secret)),
            (.int(2), .int(2)),
            (.int(3), .unsigned(UInt64(time.timeIntervalSince1970))),
            (.int(4), .bool(false)),
            (.int(5), .text(isCreate ? "mc" : "ga")),
        ])
        return "FIDO:/" + bytesToDigits(cbor.encoded())
    }

    /// 7-byte little-endian chunks become zero-padded decimal numbers (17 digits per full chunk).
    static func bytesToDigits(_ data: Data) -> String {
        let widths = [0, 3, 5, 8, 10, 13, 15, 17]
        let bytes = [UInt8](data)
        var out = ""
        var index = 0
        while index < bytes.count {
            let chunk = bytes[index ..< min(index + 7, bytes.count)]
            var value: UInt64 = 0
            for (shift, byte) in chunk.enumerated() { value |= UInt64(byte) << (8 * UInt64(shift)) }
            let digits = String(value)
            out += String(repeating: "0", count: widths[chunk.count] - digits.count) + digits
            index += 7
        }
        return out
    }

    // MARK: BLE advert

    struct Advert {
        /// The 16-byte decrypted EID (used as the PSK salt).
        let plaintext: Data
        let routingID: Data
        let domainID: UInt16
    }

    /// Authenticates (truncated HMAC over the ciphertext) then decrypts a 20-byte advert.
    static func decryptAdvert(_ advert: Data, eidKey: Data) -> Advert? {
        guard advert.count == 20, eidKey.count == 64 else { return nil }
        let ciphertext = advert.prefix(16)
        let tag = Data(HMAC<SHA256>.authenticationCode(for: ciphertext, using: SymmetricKey(data: eidKey.suffix(32))))
        guard constantTimeEqual(tag.prefix(4), advert.suffix(4)),
              let plaintext = aesECBDecryptBlock(ciphertext, key: eidKey.prefix(32)),
              plaintext.first == 0 else { return nil }
        let bytes = [UInt8](plaintext)
        let domain = UInt16(bytes[14]) | UInt16(bytes[15]) << 8   // little-endian
        guard domainName(domain) != nil else { return nil }
        return Advert(plaintext: plaintext, routingID: Data(bytes[11..<14]), domainID: domain)
    }

    // MARK: Tunnel servers

    /// 0 = Google, 1 = Apple, 2…255 reserved (rejected), 256+ derived by hashing.
    static func domainName(_ id: UInt16) -> String? {
        switch id {
        case 0: return "cable.ua5v.com"
        case 1: return "cable.auth.com"
        case 2..<256: return nil
        default:
            var template = Data("caBLEv2 tunnel server domain".utf8)
            template.append(UInt8(id & 0xFF))
            template.append(UInt8(id >> 8))
            template.append(0)
            let digest = [UInt8](SHA256.hash(data: template))
            var value: UInt64 = 0
            for i in 0..<8 { value |= UInt64(digest[i]) << (8 * UInt64(i)) }   // little-endian
            let tlds = ["com", "org", "net", "info"]
            let tld = tlds[Int(value & 3)]
            value >>= 2
            let alphabet = Array("abcdefghijklmnopqrstuvwxyz234567")
            var host = "cable."
            while value != 0 {
                host.append(alphabet[Int(value & 31)])
                value >>= 5
            }
            return host + "." + tld
        }
    }

    static func connectURL(domain: String, routingID: Data, tunnelID: Data) -> URL? {
        URL(string: "wss://\(domain)/cable/connect/\(hexUpper(routingID))/\(hexUpper(tunnelID))")
    }

    // MARK: Noise KNpsk0 (desktop = initiator)

    struct HandshakeResult {
        let writeKey: Data
        let readKey: Data
        let handshakeHash: Data
    }

    /// Noise_KNpsk0_P256_AESGCM_SHA256 with prologue 0x01, as Chromium's HandshakeInitiator.
    struct NoiseInitiator {
        private var ck = Data()
        private var h = Data()
        private var k = Data()
        private let identity: P256.KeyAgreement.PrivateKey
        private let ephemeral: P256.KeyAgreement.PrivateKey

        init(identity: P256.KeyAgreement.PrivateKey, ephemeral: P256.KeyAgreement.PrivateKey = .init()) {
            self.identity = identity
            self.ephemeral = ephemeral
        }

        /// Message 1: ephemeral public key (65) || tag of an empty payload (16).
        mutating func initialMessage(psk: Data) throws -> Data {
            let name = Data("Noise_KNpsk0_P256_AESGCM_SHA256".utf8)
            ck = name + Data(count: 32 - name.count)
            h = ck
            mixHash(Data([0x01]))
            mixHash(identity.publicKey.x963Representation)
            mixKeyAndHash(psk)
            let e = ephemeral.publicKey.x963Representation
            mixHash(e)
            mixKey(e)
            let tag = try encryptAndHash(Data())
            return e + tag
        }

        /// Processes message 2 (81 bytes) and returns the traffic keys.
        mutating func processResponse(_ message: Data) throws -> HandshakeResult {
            guard message.count == 81 else { throw HybridError.handshake }
            let re = Data(message.prefix(65))
            let peer = try P256.KeyAgreement.PublicKey(x963Representation: re)
            let ee = try ephemeral.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
            mixHash(re)
            mixKey(re)
            mixKey(ee)
            let se = try identity.sharedSecretFromKeyAgreement(with: peer).withUnsafeBytes { Data($0) }
            mixKey(se)
            let plaintext = try decryptAndHash(Data(message.suffix(16)))
            guard plaintext.isEmpty else { throw HybridError.handshake }
            let keys = hkdf(Data(), salt: ck, length: 64)
            return HandshakeResult(writeKey: keys.prefix(32), readKey: keys.suffix(32), handshakeHash: h)
        }

        private mutating func mixHash(_ data: Data) {
            h = Data(SHA256.hash(data: h + data))
        }

        private mutating func mixKey(_ ikm: Data) {
            let out = hkdf(ikm, salt: ck, length: 64)
            ck = out.prefix(32)
            k = out.suffix(32)
        }

        private mutating func mixKeyAndHash(_ ikm: Data) {
            let out = [UInt8](hkdf(ikm, salt: ck, length: 96))
            ck = Data(out[0..<32])
            mixHash(Data(out[32..<64]))
            k = Data(out[64..<96])
        }

        /// Every handshake key is used once, so the nonce (BE32 counter in bytes 0…3) is all zeros.
        private mutating func encryptAndHash(_ plaintext: Data) throws -> Data {
            let sealed = try AES.GCM.seal(plaintext, using: SymmetricKey(data: k),
                                          nonce: AES.GCM.Nonce(data: Data(count: 12)), authenticating: h)
            let ciphertext = sealed.ciphertext + sealed.tag
            mixHash(ciphertext)
            return ciphertext
        }

        private mutating func decryptAndHash(_ ciphertext: Data) throws -> Data {
            guard ciphertext.count >= 16 else { throw HybridError.handshake }
            let box = try AES.GCM.SealedBox(nonce: AES.GCM.Nonce(data: Data(count: 12)),
                                            ciphertext: ciphertext.dropLast(16), tag: ciphertext.suffix(16))
            let plaintext = try AES.GCM.open(box, using: SymmetricKey(data: k), authenticating: h)
            mixHash(ciphertext)
            return plaintext
        }

        private func hkdf(_ ikm: Data, salt: Data, length: Int) -> Data {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: ikm), salt: salt, info: Data(),
                                   outputByteCount: length).withUnsafeBytes { Data($0) }
        }
    }

    // MARK: Records

    /// AES-256-GCM records: nonce = 8 zero bytes || BE32(sequence), no AD, padded to 32-byte multiples.
    struct Crypter {
        private let readKey: SymmetricKey
        private let writeKey: SymmetricKey
        private var readSequence: UInt32 = 0
        private var writeSequence: UInt32 = 0

        init(readKey: Data, writeKey: Data) {
            self.readKey = SymmetricKey(data: readKey)
            self.writeKey = SymmetricKey(data: writeKey)
        }

        private static func nonce(_ sequence: UInt32) throws -> AES.GCM.Nonce {
            try AES.GCM.Nonce(data: Data(count: 8) + withUnsafeBytes(of: sequence.bigEndian) { Data($0) })
        }

        mutating func encrypt(_ message: Data) throws -> Data {
            guard writeSequence <= 0xFF_FFFF else { throw HybridError.protocolViolation }
            let paddedSize = (message.count + 1 + 31) / 32 * 32
            let padding = paddedSize - message.count - 1
            var plaintext = message
            plaintext.append(Data(count: padding))
            plaintext.append(UInt8(padding))
            let sealed = try AES.GCM.seal(plaintext, using: writeKey, nonce: Self.nonce(writeSequence))
            writeSequence += 1
            return sealed.ciphertext + sealed.tag
        }

        mutating func decrypt(_ record: Data) throws -> Data {
            guard record.count >= 16, readSequence <= 0xFF_FFFF else { throw HybridError.protocolViolation }
            let box = try AES.GCM.SealedBox(nonce: Self.nonce(readSequence), ciphertext: record.dropLast(16), tag: record.suffix(16))
            let plaintext = try AES.GCM.open(box, using: readKey)
            readSequence += 1
            guard let padding = plaintext.last, Int(padding) + 1 <= plaintext.count else { throw HybridError.protocolViolation }
            return plaintext.prefix(plaintext.count - Int(padding) - 1)
        }
    }

    // MARK: Post-handshake message

    struct PostHandshake {
        let revision: Int
        let getInfo: CBOR?
    }

    /// The phone's first record: one CBOR map (revision 1), or a padded map (revision 0).
    static func parsePostHandshake(_ message: Data) throws -> PostHandshake {
        if let map = try? CBOR.decode(message), map.mapValue != nil {
            return PostHandshake(revision: 1, getInfo: map[1]?.dataValue.flatMap { try? CBOR.decode($0) })
        }
        // Revision 0: trailing padding with a 2-byte little-endian length, or the older 1-byte length.
        let bytes = [UInt8](message)
        if bytes.count >= 2 {
            let padding = Int(bytes[bytes.count - 2]) | Int(bytes[bytes.count - 1]) << 8
            if padding + 2 <= bytes.count, let map = try? CBOR.decode(Data(bytes[0 ..< bytes.count - padding - 2])),
               map.mapValue != nil {
                return PostHandshake(revision: 0, getInfo: map[1]?.dataValue.flatMap { try? CBOR.decode($0) })
            }
        }
        if let last = bytes.last, Int(last) + 1 <= bytes.count,
           let map = try? CBOR.decode(Data(bytes[0 ..< bytes.count - Int(last) - 1])), map.mapValue != nil {
            return PostHandshake(revision: 0, getInfo: map[1]?.dataValue.flatMap { try? CBOR.decode($0) })
        }
        throw HybridError.protocolViolation
    }

    // MARK: Helpers

    static func hexUpper(_ data: Data) -> String {
        data.map { String(format: "%02X", $0) }.joined()
    }

    static func constantTimeEqual(_ a: Data, _ b: Data) -> Bool {
        guard a.count == b.count else { return false }
        return zip(a, b).reduce(UInt8(0)) { $0 | ($1.0 ^ $1.1) } == 0
    }

    static func aesECBDecryptBlock(_ block: Data, key: Data) -> Data? {
        guard block.count == 16, key.count == 32 else { return nil }
        var output = Data(count: 32)
        let outputCapacity = output.count
        var produced = 0
        let status = output.withUnsafeMutableBytes { out in
            block.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    CCCrypt(CCOperation(kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), CCOptions(kCCOptionECBMode),
                            keyBytes.baseAddress, key.count, nil, input.baseAddress, 16,
                            out.baseAddress, outputCapacity, &produced)
                }
            }
        }
        return status == kCCSuccess && produced == 16 ? output.prefix(16) : nil
    }
}

enum HybridError: LocalizedError {
    case handshake
    case protocolViolation
    case bluetoothUnavailable(String)
    case connectionFailed(String)

    var errorDescription: String? {
        switch self {
        case .handshake: "Couldn't establish a secure connection with your phone."
        case .protocolViolation: "Your phone sent an unexpected response."
        case .bluetoothUnavailable(let reason): reason
        case .connectionFailed(let reason): "Couldn't connect to your phone: \(reason)"
        }
    }
}
