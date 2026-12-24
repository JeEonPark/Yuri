import Foundation
import IOKit.hid
import CryptoKit
import CommonCrypto

// MARK: - HID device

/// One FIDO HID interface (usage page 0xF1D0): 64-byte input/output reports.
@MainActor
final class FIDOHIDDevice {
    let device: IOHIDDevice
    let reportSize: Int
    private let buffer: UnsafeMutablePointer<UInt8>
    private var isOpen = true
    var onReport: ((Data) -> Void)?

    init?(_ device: IOHIDDevice) {
        // Opened before anything is allocated: when init fails after every property is set,
        // Swift still runs deinit, which would free the buffer a second time.
        guard IOHIDDeviceOpen(device, IOOptionBits(kIOHIDOptionsTypeNone)) == kIOReturnSuccess else {
            return nil
        }
        self.device = device
        let size = (IOHIDDeviceGetProperty(device, kIOHIDMaxInputReportSizeKey as CFString) as? Int) ?? 64
        reportSize = size > 0 ? size : 64
        buffer = .allocate(capacity: reportSize)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDDeviceRegisterInputReportCallback(device, buffer, reportSize, { context, result, _, _, _, report, length in
            guard let context, result == kIOReturnSuccess else { return }
            let me = Unmanaged<FIDOHIDDevice>.fromOpaque(context).takeUnretainedValue()
            let data = Data(bytes: report, count: length)
            MainActor.assumeIsolated { me.onReport?(data) }
        }, context)
        IOHIDDeviceScheduleWithRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
    }

    func write(_ packet: Data) -> Bool {
        var report = packet
        if report.count < reportSize { report.append(Data(count: reportSize - report.count)) }
        return report.withUnsafeBytes { raw in
            IOHIDDeviceSetReport(device, kIOHIDReportTypeOutput, 0, raw.bindMemory(to: UInt8.self).baseAddress!, reportSize)
        } == kIOReturnSuccess
    }

    func close() {
        onReport = nil
        guard isOpen else { return }
        isOpen = false
        IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    deinit {
        // The report callback points at this object without retaining it: it must not be
        // left registered once the object is gone.
        if isOpen {
            IOHIDDeviceRegisterInputReportCallback(device, buffer, reportSize, nil, nil)
            IOHIDDeviceUnscheduleFromRunLoop(device, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
            IOHIDDeviceClose(device, IOOptionBits(kIOHIDOptionsTypeNone))
        }
        buffer.deallocate()
    }
}

/// Waits for a FIDO security key to be connected.
@MainActor
final class FIDODeviceWatcher {
    private let manager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
    private var waiting: CheckedContinuation<IOHIDDevice, Error>?

    init() {
        IOHIDManagerSetDeviceMatching(manager, [
            kIOHIDDeviceUsagePageKey: 0xF1D0,
            kIOHIDDeviceUsageKey: 0x01,
        ] as CFDictionary)
        let context = Unmanaged.passUnretained(self).toOpaque()
        IOHIDManagerRegisterDeviceMatchingCallback(manager, { context, _, _, device in
            guard let context else { return }
            let me = Unmanaged<FIDODeviceWatcher>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { me.found(device) }
        }, context)
        IOHIDManagerScheduleWithRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerOpen(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }

    func nextDevice() async throws -> IOHIDDevice {
        if let devices = IOHIDManagerCopyDevices(manager) as? Set<IOHIDDevice>, let device = devices.first {
            return device
        }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { waiting = $0 }
        } onCancel: {
            Task { @MainActor in self.cancelWait() }
        }
    }

    private func found(_ device: IOHIDDevice) {
        let continuation = waiting
        waiting = nil
        continuation?.resume(returning: device)
    }

    private func cancelWait() {
        let continuation = waiting
        waiting = nil
        continuation?.resume(throwing: CancellationError())
    }

    func stop() {
        cancelWait()
        IOHIDManagerUnscheduleFromRunLoop(manager, CFRunLoopGetMain(), CFRunLoopMode.defaultMode.rawValue)
        IOHIDManagerClose(manager, IOOptionBits(kIOHIDOptionsTypeNone))
    }
}

// MARK: - CTAPHID

/// CTAPHID framing (FIDO CTAP 2.1 §11.2): channel init, packet split/reassembly, keepalive, cancel.
@MainActor
final class CTAPHIDChannel {
    private enum Cmd {
        static let initialize: UInt8 = 0x86
        static let cbor: UInt8 = 0x90
        static let cancel: UInt8 = 0x91
        static let keepalive: UInt8 = 0xBB
        static let error: UInt8 = 0xBF
    }

    private let device: FIDOHIDDevice
    private var cid: UInt32 = 0xFFFF_FFFF
    private var pending: CheckedContinuation<Data, Error>?
    private var expectedCommand: UInt8 = 0
    private var expectedLength = 0
    private var nextSequence: UInt8 = 0
    private var received = Data()
    /// Called with true when the key is waiting for a touch.
    var onUserPresenceNeeded: ((Bool) -> Void)?
    /// The largest message the key accepts (getInfo's maxMsgSize), once known.
    var maxMessageSize: Int?

    init(device: FIDOHIDDevice) {
        self.device = device
        device.onReport = { [weak self] in self?.handle($0) }
    }

    func open() async throws {
        let nonce = Data((0..<8).map { _ in UInt8.random(in: 0...255) })
        let response = try await transact(Cmd.initialize, nonce)
        guard response.count >= 17, response.prefix(8) == nonce else { throw CTAPError(status: 0x7F) }
        cid = response[8..<12].reduce(0) { $0 << 8 | UInt32($1) }
    }

    /// Sends a CTAP2 command; returns the response status byte and CBOR payload.
    func cbor(_ command: UInt8, _ parameters: CBOR?) async throws -> (UInt8, Data) {
        var payload = Data([command])
        if let parameters { payload.append(parameters.encoded()) }
        if let maxMessageSize, payload.count > maxMessageSize { throw Self.tooLarge }
        let response = try await withTaskCancellationHandler {
            try await transact(Cmd.cbor, payload)
        } onCancel: {
            Task { @MainActor in self.sendCancel() }
        }
        guard let status = response.first else { throw CTAPError(status: 0x7F) }
        return (status, response.dropFirst())
    }

    private static let tooLarge = WebAuthnError.notAllowed("This request is too large for your security key.")

    private func transact(_ command: UInt8, _ data: Data) async throws -> Data {
        guard pending == nil else { throw CTAPError(status: 0x06) }   // CHANNEL_BUSY
        let packets = try frame(command, data)
        expectedCommand = command
        received = Data()
        expectedLength = -1
        // Cancelling (Back, Cancel, the request ending) stops the wait even if the key never
        // answers, so the task lets go of the key.
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                pending = continuation
                for packet in packets where !device.write(packet) {
                    complete(.failure(CTAPError(status: 0x7F)))
                    return
                }
            }
        } onCancel: {
            Task { @MainActor in self.complete(.failure(CancellationError())) }
        }
    }

    /// Splits a message into an init packet and up to 128 continuation packets (sequence
    /// numbers 0…127); a longer message can't be sent over CTAPHID.
    private func frame(_ command: UInt8, _ data: Data) throws -> [Data] {
        let size = device.reportSize
        guard size > 7, data.count <= 0xFFFF, data.count <= (size - 7) + 128 * (size - 5) else {
            throw Self.tooLarge
        }
        let cidBytes = withUnsafeBytes(of: cid.bigEndian) { Data($0) }
        var packets: [Data] = []
        var first = cidBytes + Data([command, UInt8(data.count >> 8), UInt8(data.count & 0xFF)])
        first.append(data.prefix(size - 7))
        packets.append(first)
        var offset = size - 7
        var sequence = 0
        while offset < data.count {
            var packet = cidBytes + Data([UInt8(sequence)])
            packet.append(data[data.startIndex + offset ..< data.startIndex + min(offset + size - 5, data.count)])
            packets.append(packet)
            offset += size - 5
            sequence += 1
        }
        return packets
    }

    private func handle(_ report: Data) {
        // 8 bytes at least: keepalive and error reports carry their code in byte 7.
        guard pending != nil, report.count >= 8 else { return }
        let bytes = [UInt8](report)
        let packetCID = bytes[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        guard packetCID == cid else { return }

        if bytes[4] & 0x80 != 0 {
            switch bytes[4] {
            case Cmd.keepalive:
                onUserPresenceNeeded?(bytes[7] == 2)   // 2 = waiting for user presence
                return
            case Cmd.error:
                complete(.failure(CTAPError(status: bytes[7])))
                return
            default:
                guard bytes[4] == expectedCommand else { return }
                expectedLength = Int(bytes[5]) << 8 | Int(bytes[6])
                received = Data(bytes[7...].prefix(expectedLength))
                nextSequence = 0
            }
        } else {
            // Continuation sequence numbers are 0…127 (high bit clear), so this stays ≤ 128.
            guard expectedLength >= 0, bytes[4] == nextSequence else { return }
            nextSequence += 1
            received.append(contentsOf: bytes[5...].prefix(expectedLength - received.count))
        }
        if expectedLength >= 0, received.count >= expectedLength {
            complete(.success(received))
        }
    }

    private func complete(_ result: Result<Data, Error>) {
        let continuation = pending
        pending = nil
        continuation?.resume(with: result)
    }

    private func sendCancel() {
        let cidBytes = withUnsafeBytes(of: cid.bigEndian) { Data($0) }
        _ = device.write(cidBytes + Data([Cmd.cancel, 0, 0]))
    }

    func close() {
        complete(.failure(CancellationError()))
        device.close()
    }
}

// MARK: - Security key authenticator

/// A USB security key, speaking CTAP2 with PIN support (PIN/UV auth protocols 1 and 2).
@MainActor
final class USBSecurityKey: CTAPAuthenticator {
    let transports = ["usb"]
    /// PIN/UV is handled inside `send`, so the generic request never adds "uv".
    let performsUserVerification = false

    private let channel: CTAPHIDChannel
    private weak var coordinator: WebAuthnCoordinator?
    private let userVerification: String
    private var info: CBOR?
    private var pinToken: (token: Data, protocol: PINProtocol)?

    /// Waits for a key, opens a channel, and reads its capabilities.
    static func connect(coordinator: WebAuthnCoordinator, userVerification: String) async throws -> USBSecurityKey {
        let watcher = FIDODeviceWatcher()
        defer { watcher.stop() }
        coordinator.showSecurityKey(status: "Insert your security key.")
        let found = try await watcher.nextDevice()
        // A reference of our own: stopping the watcher closes the devices its manager found.
        let service = IOHIDDeviceGetService(found)
        guard let device = IOHIDDeviceCreate(kCFAllocatorDefault, service),
              let hid = FIDOHIDDevice(device) else {
            throw WebAuthnError.notAllowed("Couldn't open the security key.")
        }
        let channel = CTAPHIDChannel(device: hid)
        do {
            try await channel.open()
            let key = USBSecurityKey(channel: channel, coordinator: coordinator, userVerification: userVerification)
            channel.onUserPresenceNeeded = { [weak coordinator] waiting in
                if waiting { coordinator?.showSecurityKey(status: "Touch your security key.") }
            }
            let (status, body) = try await channel.cbor(CTAPCommand.getInfo, nil)
            if status == 0 { key.info = try? CBOR.decode(body) }
            channel.maxMessageSize = key.info?[5]?.intValue.flatMap { $0 > 0 ? $0 : nil }
            coordinator.showSecurityKey(status: "Touch your security key.")
            return key
        } catch {
            channel.close()
            throw error
        }
    }

    private init(channel: CTAPHIDChannel, coordinator: WebAuthnCoordinator, userVerification: String) {
        self.channel = channel
        self.coordinator = coordinator
        self.userVerification = userVerification
    }

    private var options: CBOR? { info?[4] }
    private var hasPIN: Bool { options?["clientPin"]?.boolValue == true }
    private var hasBuiltInUV: Bool { options?["uv"]?.boolValue == true }
    private var supportsTokenPermissions: Bool { options?["pinUvAuthToken"]?.boolValue == true }
    private var pinProtocol: PINProtocol {
        (info?[6]?.arrayValue?.compactMap(\.intValue) ?? [1]).contains(2) ? .two : .one
    }

    func send(_ command: UInt8, _ parameters: CBOR?) async throws -> CBOR? {
        guard command == CTAPCommand.makeCredential || command == CTAPCommand.getAssertion, var params = parameters?.mapValue else {
            return try await raw(command, parameters)
        }
        let isCreate = command == CTAPCommand.makeCredential
        let hashKey = isCreate ? 1 : 2
        guard let clientDataHash = params.first(where: { $0.0 == .int(hashKey) })?.1.dataValue else {
            throw WebAuthnError.notAllowed()
        }
        let rpID = isCreate ? params.first { $0.0 == .int(2) }?.1["id"]?.stringValue : params.first { $0.0 == .int(1) }?.1.stringValue

        // Decide how to verify the user, like Chrome: built-in UV, else PIN, else presence only.
        let wantsUV = userVerification != "discouraged"
        if wantsUV && hasBuiltInUV {
            setOption("uv", true, in: &params, optionsKey: isCreate ? 7 : 5)
        } else if (wantsUV || userVerification == "required") && hasPIN {
            try await addPINAuth(to: &params, clientDataHash: clientDataHash, isCreate: isCreate, rpID: rpID)
        } else if userVerification == "required" {
            throw WebAuthnError.notAllowed("This site requires a PIN. Set a PIN on your security key first.")
        }

        do {
            return try await raw(command, .map(params))
        } catch let error as CTAPError where error.status == 0x36 && pinToken == nil && hasPIN {
            // PIN_REQUIRED: e.g. a discoverable credential on a key that needs a PIN for it.
            try await addPINAuth(to: &params, clientDataHash: clientDataHash, isCreate: isCreate, rpID: rpID)
            return try await raw(command, .map(params))
        }
    }

    private func raw(_ command: UInt8, _ parameters: CBOR?) async throws -> CBOR? {
        let (status, body) = try await channel.cbor(command, parameters)
        guard status == 0 else { throw CTAPError(status: status) }
        return body.isEmpty ? nil : try CBOR.decode(body)
    }

    private func setOption(_ name: String, _ value: Bool, in params: inout [(CBOR, CBOR)], optionsKey: Int) {
        var options = params.first { $0.0 == .int(optionsKey) }?.1.mapValue ?? []
        options.removeAll { $0.0 == .text(name) }
        options.append((.text(name), .bool(value)))
        params.removeAll { $0.0 == .int(optionsKey) }
        params.append((.int(optionsKey), .map(options)))
    }

    // MARK: PIN

    private func addPINAuth(to params: inout [(CBOR, CBOR)], clientDataHash: Data, isCreate: Bool, rpID: String?) async throws {
        let token = try await obtainPINToken(isCreate: isCreate, rpID: rpID)
        let authParam = token.protocol.authenticate(key: token.token, message: clientDataHash)
        // makeCredential: 8 = pinUvAuthParam, 9 = protocol; getAssertion: 6, 7. Drop any "uv" option.
        let (paramKey, protocolKey, optionsKey) = isCreate ? (8, 9, 7) : (6, 7, 5)
        params.removeAll { $0.0 == .int(paramKey) || $0.0 == .int(protocolKey) }
        params.append((.int(paramKey), .bytes(authParam)))
        params.append((.int(protocolKey), .int(token.protocol.rawValue)))
        if var options = params.first(where: { $0.0 == .int(optionsKey) })?.1.mapValue {
            options.removeAll { $0.0 == .text("uv") }
            params.removeAll { $0.0 == .int(optionsKey) }
            if !options.isEmpty { params.append((.int(optionsKey), .map(options))) }
        }
    }

    private func obtainPINToken(isCreate: Bool, rpID: String?) async throws -> (token: Data, protocol: PINProtocol) {
        if let pinToken { return pinToken }
        let proto = pinProtocol
        var retriesText = ""
        if let retries = try? await raw(CTAPCommand.clientPIN, .map([(.int(1), .int(proto.rawValue)), (.int(2), .int(1))]))?[3]?.intValue {
            retriesText = retries <= 3 ? " (\(retries) tries left)" : ""
        }
        guard let pin = await coordinator?.requestPIN(message: "Enter your security key PIN\(retriesText).") else {
            throw WebAuthnError.notAllowed()
        }
        coordinator?.showSecurityKey(status: "Touch your security key.")

        // Key agreement with the authenticator.
        guard let agreement = try await raw(CTAPCommand.clientPIN, .map([(.int(1), .int(proto.rawValue)), (.int(2), .int(2))]))?[1],
              let x = agreement[-2]?.dataValue, let y = agreement[-3]?.dataValue,
              let peer = try? P256.KeyAgreement.PublicKey(rawRepresentation: x + y) else {
            throw WebAuthnError.notAllowed("The security key's PIN exchange failed.")
        }
        let ephemeral = P256.KeyAgreement.PrivateKey()
        let shared = try proto.sharedSecret(ephemeral.sharedSecretFromKeyAgreement(with: peer))
        let raw = ephemeral.publicKey.rawRepresentation
        let platformKey = CBOR.map([(.int(1), .int(2)), (.int(3), .int(-25)), (.int(-1), .int(1)),
                                    (.int(-2), .bytes(raw.prefix(32))), (.int(-3), .bytes(raw.suffix(32)))])
        let pinHash = Data(SHA256.hash(data: Data(pin.utf8))).prefix(16)
        let pinHashEnc = try proto.encrypt(shared: shared, plaintext: Data(pinHash))

        var request: [(CBOR, CBOR)] = [(.int(1), .int(proto.rawValue)), (.int(3), platformKey), (.int(6), .bytes(pinHashEnc))]
        if supportsTokenPermissions {
            request.append((.int(2), .int(9)))   // getPinUvAuthTokenUsingPinWithPermissions
            request.append((.int(9), .int(isCreate ? 0x01 : 0x02)))
            if let rpID { request.append((.int(0x0A), .text(rpID))) }
        } else {
            request.append((.int(2), .int(5)))   // getPinToken (CTAP 2.0)
        }
        guard let encryptedToken = try await self.raw(CTAPCommand.clientPIN, .map(request))?[2]?.dataValue else {
            throw WebAuthnError.notAllowed("The security key did not return a PIN token.")
        }
        let token = try proto.decrypt(shared: shared, ciphertext: encryptedToken)
        pinToken = (token, proto)
        return (token, proto)
    }

    func close() {
        channel.close()
    }
}

// MARK: - PIN/UV auth protocols (CTAP 2.1 §6.5.6, §6.5.7)

enum PINProtocol: Int {
    case one = 1
    case two = 2

    func sharedSecret(_ secret: SharedSecret) throws -> Data {
        let z = secret.withUnsafeBytes { Data($0) }
        switch self {
        case .one:
            return Data(SHA256.hash(data: z))
        case .two:
            let salt = Data(count: 32)
            let hmacKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: z), salt: salt,
                                                 info: Data("CTAP2 HMAC key".utf8), outputByteCount: 32)
            let aesKey = HKDF<SHA256>.deriveKey(inputKeyMaterial: SymmetricKey(data: z), salt: salt,
                                                info: Data("CTAP2 AES key".utf8), outputByteCount: 32)
            return hmacKey.withUnsafeBytes { Data($0) } + aesKey.withUnsafeBytes { Data($0) }
        }
    }

    private func aesKey(_ shared: Data) -> Data { self == .one ? shared : shared.suffix(32) }
    private func hmacKey(_ shared: Data) -> Data { self == .one ? shared : shared.prefix(32) }

    func encrypt(shared: Data, plaintext: Data) throws -> Data {
        switch self {
        case .one:
            return try AESCBC.crypt(encrypt: true, key: aesKey(shared), iv: Data(count: 16), data: plaintext)
        case .two:
            let iv = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
            return iv + (try AESCBC.crypt(encrypt: true, key: aesKey(shared), iv: iv, data: plaintext))
        }
    }

    func decrypt(shared: Data, ciphertext: Data) throws -> Data {
        switch self {
        case .one:
            return try AESCBC.crypt(encrypt: false, key: aesKey(shared), iv: Data(count: 16), data: ciphertext)
        case .two:
            guard ciphertext.count > 16 else { throw WebAuthnError.notAllowed() }
            return try AESCBC.crypt(encrypt: false, key: aesKey(shared), iv: ciphertext.prefix(16), data: ciphertext.dropFirst(16))
        }
    }

    /// pinUvAuthParam: HMAC-SHA-256, truncated to 16 bytes for protocol 1.
    func authenticate(key: Data, message: Data) -> Data {
        let mac = Data(HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: key)))
        return self == .one ? mac.prefix(16) : mac
    }
}

/// AES-256-CBC without padding (CTAP PIN payloads are block-aligned).
enum AESCBC {
    static func crypt(encrypt: Bool, key: Data, iv: Data, data: Data) throws -> Data {
        guard data.count % kCCBlockSizeAES128 == 0 else { throw WebAuthnError.notAllowed() }
        var output = Data(count: data.count + kCCBlockSizeAES128)
        let outputCapacity = output.count
        var produced = 0
        let status = output.withUnsafeMutableBytes { out in
            data.withUnsafeBytes { input in
                key.withUnsafeBytes { keyBytes in
                    iv.withUnsafeBytes { ivBytes in
                        CCCrypt(CCOperation(encrypt ? kCCEncrypt : kCCDecrypt), CCAlgorithm(kCCAlgorithmAES), 0,
                                keyBytes.baseAddress, key.count, ivBytes.baseAddress,
                                input.baseAddress, data.count, out.baseAddress, outputCapacity, &produced)
                    }
                }
            }
        }
        guard status == kCCSuccess else { throw WebAuthnError.notAllowed() }
        return output.prefix(produced)
    }
}
