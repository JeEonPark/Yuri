import Foundation
import CryptoKit

// MARK: - Errors

/// Errors surfaced to the page as DOMExceptions (name + message), as the spec defines them.
struct WebAuthnError: Error {
    let name: String
    let message: String

    static func notAllowed(_ message: String = "The operation either timed out or was not allowed.") -> Self {
        Self(name: "NotAllowedError", message: message)
    }
    static func security(_ message: String) -> Self { Self(name: "SecurityError", message: message) }
    static func invalidState(_ message: String) -> Self { Self(name: "InvalidStateError", message: message) }
    static func notSupported(_ message: String) -> Self { Self(name: "NotSupportedError", message: message) }
    static func abort() -> Self { Self(name: "AbortError", message: "The operation was aborted.") }
    static func type(_ message: String) -> Self { Self(name: "TypeError", message: message) }
}

// MARK: - base64url

enum Base64URL {
    static func encode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func decode(_ string: String) -> Data? {
        var s = string.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        s += String(repeating: "=", count: (4 - s.count % 4) % 4)
        return Data(base64Encoded: s)
    }
}

// MARK: - Options from the page

struct CredentialDescriptor {
    let id: Data
    let transports: [String]

    init?(_ json: Any?) {
        guard let dict = json as? [String: Any], (dict["type"] as? String ?? "public-key") == "public-key",
              let idString = dict["id"] as? String, let id = Base64URL.decode(idString) else { return nil }
        self.id = id
        transports = dict["transports"] as? [String] ?? []
    }

    var cbor: CBOR { .map([(.text("type"), .text("public-key")), (.text("id"), .bytes(id))]) }
}

struct CreateOptions {
    let rpID: String?
    let rpName: String
    let userID: Data
    let userName: String
    let userDisplayName: String
    let challenge: Data
    let algorithms: [Int]
    let timeout: TimeInterval?
    let excludeCredentials: [CredentialDescriptor]
    let residentKey: String          // required | preferred | discouraged
    let userVerification: String     // required | preferred | discouraged
    let attestation: String          // none | indirect | direct | enterprise
    let wantsCredProps: Bool

    init(json: [String: Any]) throws {
        guard let rp = json["rp"] as? [String: Any], let user = json["user"] as? [String: Any],
              let userIDString = user["id"] as? String, let userID = Base64URL.decode(userIDString),
              let challengeString = json["challenge"] as? String, let challenge = Base64URL.decode(challengeString) else {
            throw WebAuthnError.type("Invalid publicKey creation options.")
        }
        guard (1...64).contains(userID.count) else { throw WebAuthnError.type("user.id must be 1 to 64 bytes.") }
        rpID = rp["id"] as? String
        rpName = rp["name"] as? String ?? ""
        self.userID = userID
        userName = user["name"] as? String ?? ""
        userDisplayName = user["displayName"] as? String ?? ""
        self.challenge = challenge
        let params = json["pubKeyCredParams"] as? [[String: Any]] ?? []
        let algorithms = params.filter { ($0["type"] as? String) == "public-key" }.compactMap { $0["alg"] as? Int }
        // An empty list means the defaults: ES256 and RS256.
        self.algorithms = params.isEmpty ? [-7, -257] : algorithms
        guard !self.algorithms.isEmpty else { throw WebAuthnError.notSupported("No supported algorithm requested.") }
        timeout = pageTimeout(json["timeout"])
        excludeCredentials = (json["excludeCredentials"] as? [Any] ?? []).compactMap(CredentialDescriptor.init)
        let selection = json["authenticatorSelection"] as? [String: Any] ?? [:]
        if let resident = selection["residentKey"] as? String {
            residentKey = resident
        } else {
            residentKey = (selection["requireResidentKey"] as? Bool ?? false) ? "required" : "discouraged"
        }
        userVerification = selection["userVerification"] as? String ?? "preferred"
        attestation = json["attestation"] as? String ?? "none"
        wantsCredProps = ((json["extensions"] as? [String: Any])?["credProps"] as? Bool) ?? false
    }
}

/// The page's timeout (milliseconds) in seconds. Only a finite, positive number counts:
/// NaN would slip through the clamping and crash the timer.
private func pageTimeout(_ value: Any?) -> TimeInterval? {
    guard let milliseconds = value as? Double, milliseconds.isFinite, milliseconds > 0 else { return nil }
    return milliseconds / 1000
}

struct GetOptions {
    let rpID: String?
    let challenge: Data
    let timeout: TimeInterval?
    let allowCredentials: [CredentialDescriptor]
    let userVerification: String

    init(json: [String: Any]) throws {
        guard let challengeString = json["challenge"] as? String, let challenge = Base64URL.decode(challengeString) else {
            throw WebAuthnError.type("Invalid publicKey request options.")
        }
        rpID = json["rpId"] as? String
        self.challenge = challenge
        timeout = pageTimeout(json["timeout"])
        allowCredentials = (json["allowCredentials"] as? [Any] ?? []).compactMap(CredentialDescriptor.init)
        userVerification = json["userVerification"] as? String ?? "preferred"
    }
}

// MARK: - A validated request

/// A request whose origin and RP ID have been checked against the calling frame.
struct WebAuthnRequest {
    enum Kind {
        case create(CreateOptions)
        case get(GetOptions)
    }

    let kind: Kind
    let origin: String
    let rpID: String
    let clientDataJSON: Data

    var clientDataHash: Data { Data(SHA256.hash(data: clientDataJSON)) }
    var isCreate: Bool { if case .create = kind { true } else { false } }

    var timeout: TimeInterval {
        let requested: TimeInterval? = switch kind {
        case .create(let o): o.timeout
        case .get(let o): o.timeout
        }
        let seconds = requested.flatMap { $0.isFinite && $0 > 0 ? $0 : nil } ?? 300
        return min(max(seconds, 30), 600)
    }

    var userVerification: String {
        switch kind {
        case .create(let o): o.userVerification
        case .get(let o): o.userVerification
        }
    }

    init(kind: Kind, origin: String, rpID: String) {
        self.kind = kind
        self.origin = origin
        self.rpID = rpID
        let type: String
        let challenge: Data
        switch kind {
        case .create(let o): type = "webauthn.create"; challenge = o.challenge
        case .get(let o): type = "webauthn.get"; challenge = o.challenge
        }
        // Member order matches the spec's serialization (type, challenge, origin, crossOrigin)
        // so relying parties using the "limited verification" algorithm accept it.
        let json = "{\"type\":\"\(type)\",\"challenge\":\"\(Base64URL.encode(challenge))\","
            + "\"origin\":\(Self.jsonString(origin)),\"crossOrigin\":false}"
        clientDataJSON = Data(json.utf8)
    }

    private static func jsonString(_ string: String) -> String {
        let data = (try? JSONSerialization.data(withJSONObject: [string], options: [.withoutEscapingSlashes])) ?? Data("[\"\"]".utf8)
        let array = String(decoding: data, as: UTF8.self)
        return String(array.dropFirst().dropLast())
    }

    // MARK: CTAP2 requests

    /// authenticatorMakeCredential (0x01) parameters.
    func makeCredentialCBOR(userVerification uv: Bool) -> CBOR? {
        guard case .create(let o) = kind else { return nil }
        // Names are cut to 64 bytes, as Chrome does: authenticators may refuse longer ones,
        // and the page decides their length.
        var rp: [(CBOR, CBOR)] = [(.text("id"), .text(rpID))]
        if !o.rpName.isEmpty { rp.append((.text("name"), .text(Self.truncated(o.rpName)))) }
        var user: [(CBOR, CBOR)] = [(.text("id"), .bytes(o.userID))]
        if !o.userName.isEmpty { user.append((.text("name"), .text(Self.truncated(o.userName)))) }
        if !o.userDisplayName.isEmpty { user.append((.text("displayName"), .text(Self.truncated(o.userDisplayName)))) }
        var map: [(CBOR, CBOR)] = [
            (.int(1), .bytes(clientDataHash)),
            (.int(2), .map(rp)),
            (.int(3), .map(user)),
            (.int(4), .array(o.algorithms.map { .map([(.text("alg"), .int($0)), (.text("type"), .text("public-key"))]) })),
        ]
        if !o.excludeCredentials.isEmpty { map.append((.int(5), .array(o.excludeCredentials.map(\.cbor)))) }
        var options: [(CBOR, CBOR)] = []
        if o.residentKey == "required" || o.residentKey == "preferred" { options.append((.text("rk"), .bool(true))) }
        if uv { options.append((.text("uv"), .bool(true))) }
        if !options.isEmpty { map.append((.int(7), .map(options))) }
        return .map(map)
    }

    /// At most `limit` UTF-8 bytes, cut between whole characters.
    static func truncated(_ text: String, toBytes limit: Int = 64) -> String {
        guard text.utf8.count > limit else { return text }
        var result = ""
        var count = 0
        for character in text {
            let size = String(character).utf8.count
            guard count + size <= limit else { break }
            result.append(character)
            count += size
        }
        return result
    }

    /// authenticatorGetAssertion (0x02) parameters.
    func getAssertionCBOR(userVerification uv: Bool) -> CBOR? {
        guard case .get(let o) = kind else { return nil }
        var map: [(CBOR, CBOR)] = [(.int(1), .text(rpID)), (.int(2), .bytes(clientDataHash))]
        if !o.allowCredentials.isEmpty { map.append((.int(3), .array(o.allowCredentials.map(\.cbor)))) }
        if uv { map.append((.int(5), .map([(.text("uv"), .bool(true))]))) }
        return .map(map)
    }
}

// MARK: - Authenticator data

/// Parses authenticatorData: rpIdHash(32) flags(1) signCount(4) [attestedCredentialData] [extensions].
struct AuthenticatorData {
    let raw: Data
    let rpIDHash: Data
    let flags: UInt8
    let credentialID: Data?
    let publicKey: CBOR?

    var userPresent: Bool { flags & 0x01 != 0 }
    var userVerified: Bool { flags & 0x04 != 0 }

    init(_ data: Data) throws {
        let bytes = [UInt8](data)
        guard bytes.count >= 37 else { throw WebAuthnError.notAllowed("Malformed authenticator data.") }
        raw = data
        rpIDHash = Data(bytes[0..<32])
        flags = bytes[32]
        if flags & 0x40 != 0 {   // AT: attested credential data present
            guard bytes.count >= 37 + 18 else { throw WebAuthnError.notAllowed("Malformed credential data.") }
            let length = Int(bytes[53]) << 8 | Int(bytes[54])
            let idStart = 55
            guard bytes.count >= idStart + length else { throw WebAuthnError.notAllowed("Malformed credential ID.") }
            credentialID = Data(bytes[idStart ..< idStart + length])
            let (key, _) = try CBOR.decodePrefix(Data(bytes[(idStart + length)...]))
            publicKey = key
        } else {
            credentialID = nil
            publicKey = nil
        }
    }

    /// The credential public key as SubjectPublicKeyInfo DER, for getPublicKey().
    /// Supported: EC2 P-256 (ES256) and OKP Ed25519 (EdDSA); others return nil, as the spec allows.
    var publicKeySPKI: Data? {
        guard let key = publicKey, let kty = key[1]?.intValue else { return nil }
        if kty == 2, key[-1]?.intValue == 1, let x = key[-2]?.dataValue, let y = key[-3]?.dataValue,
           x.count == 32, y.count == 32 {
            let prefix: [UInt8] = [0x30, 0x59, 0x30, 0x13, 0x06, 0x07, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x02, 0x01,
                                   0x06, 0x08, 0x2A, 0x86, 0x48, 0xCE, 0x3D, 0x03, 0x01, 0x07, 0x03, 0x42, 0x00, 0x04]
            return Data(prefix) + x + y
        }
        if kty == 1, key[-1]?.intValue == 6, let x = key[-2]?.dataValue, x.count == 32 {
            let prefix: [UInt8] = [0x30, 0x2A, 0x30, 0x05, 0x06, 0x03, 0x2B, 0x65, 0x70, 0x03, 0x21, 0x00]
            return Data(prefix) + x
        }
        return nil
    }

    var publicKeyAlgorithm: Int? { publicKey?[3]?.intValue }
}

// MARK: - Building the page's response

enum WebAuthnResponseBuilder {
    /// Converts an authenticatorMakeCredential response into the JSON the page script expects.
    static func registration(
        from response: CBOR, request: WebAuthnRequest, options: CreateOptions, transports: [String]
    ) throws -> [String: Any] {
        guard let fmt = response[1]?.stringValue, let authDataBytes = response[2]?.dataValue else {
            throw WebAuthnError.notAllowed("The authenticator returned an invalid response.")
        }
        let authData = try AuthenticatorData(authDataBytes)
        guard authData.rpIDHash == Data(SHA256.hash(data: Data(request.rpID.utf8))),
              let credentialID = authData.credentialID else {
            throw WebAuthnError.notAllowed("The authenticator returned data for a different site.")
        }
        // "none" (the default) strips the attestation statement, as browsers do.
        let keepAttestation = options.attestation == "direct" || options.attestation == "enterprise"
            || options.attestation == "indirect"
        let attestationObject = CBOR.map([
            (.text("fmt"), .text(keepAttestation ? fmt : "none")),
            (.text("attStmt"), keepAttestation ? (response[3] ?? .map([])) : .map([])),
            (.text("authData"), .bytes(authDataBytes)),
        ])
        var extensions: [String: Any] = [:]
        if options.wantsCredProps {
            extensions["credProps"] = ["rk": options.residentKey != "discouraged"]
        }
        var result: [String: Any] = [
            "kind": "create",
            "id": Base64URL.encode(credentialID),
            "clientDataJSON": Base64URL.encode(request.clientDataJSON),
            "attestationObject": Base64URL.encode(attestationObject.encoded()),
            "authenticatorData": Base64URL.encode(authDataBytes),
            "transports": transports,
            "clientExtensionResults": extensions,
        ]
        if let spki = authData.publicKeySPKI { result["publicKey"] = Base64URL.encode(spki) }
        if let algorithm = authData.publicKeyAlgorithm { result["publicKeyAlgorithm"] = algorithm }
        return result
    }

    /// Converts an authenticatorGetAssertion response into the JSON the page script expects.
    static func assertion(from response: CBOR, request: WebAuthnRequest, options: GetOptions) throws -> [String: Any] {
        guard let authDataBytes = response[2]?.dataValue, let signature = response[3]?.dataValue else {
            throw WebAuthnError.notAllowed("The authenticator returned an invalid response.")
        }
        let authData = try AuthenticatorData(authDataBytes)
        guard authData.rpIDHash == Data(SHA256.hash(data: Data(request.rpID.utf8))) else {
            throw WebAuthnError.notAllowed("The authenticator returned data for a different site.")
        }
        // The credential may be omitted when the allow list had exactly one entry.
        let credentialID = response[1]?["id"]?.dataValue
            ?? (options.allowCredentials.count == 1 ? options.allowCredentials[0].id : nil)
        guard let credentialID else { throw WebAuthnError.notAllowed("The authenticator did not identify the credential.") }
        var result: [String: Any] = [
            "kind": "get",
            "id": Base64URL.encode(credentialID),
            "clientDataJSON": Base64URL.encode(request.clientDataJSON),
            "authenticatorData": Base64URL.encode(authDataBytes),
            "signature": Base64URL.encode(signature),
            "clientExtensionResults": [String: Any](),
        ]
        if let userHandle = response[4]?["id"]?.dataValue { result["userHandle"] = Base64URL.encode(userHandle) }
        return result
    }
}
