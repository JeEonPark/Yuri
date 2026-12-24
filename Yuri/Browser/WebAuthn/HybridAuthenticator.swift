import Foundation
import CoreBluetooth
import CryptoKit

/// Scans for the phone's caBLE advert (proof that the phone is physically nearby).
@MainActor
final class CableAdvertScanner: NSObject, CBCentralManagerDelegate {
    private static let serviceUUIDs = [CBUUID(string: "FDE2"), CBUUID(string: "FFF9")]
    private let eidKey: Data
    private var central: CBCentralManager?
    private var seen = Set<Data>()
    private var continuation: CheckedContinuation<Hybrid.Advert, Error>?

    init(eidKey: Data) {
        self.eidKey = eidKey
    }

    func waitForAdvert() async throws -> Hybrid.Advert {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                self.continuation = continuation
                central = CBCentralManager(delegate: self, queue: .main)
            }
        } onCancel: {
            Task { @MainActor in self.finish(.failure(CancellationError())) }
        }
    }

    private func finish(_ result: Result<Hybrid.Advert, Error>) {
        if central?.isScanning == true { central?.stopScan() }
        central?.delegate = nil
        central = nil
        let continuation = self.continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }

    nonisolated func centralManagerDidUpdateState(_ central: CBCentralManager) {
        MainActor.assumeIsolated {
            switch central.state {
            case .poweredOn:
                central.scanForPeripherals(withServices: nil, options: [CBCentralManagerScanOptionAllowDuplicatesKey: true])
            case .poweredOff:
                finish(.failure(HybridError.bluetoothUnavailable("Turn on Bluetooth on this Mac to use your phone.")))
            case .unauthorized:
                finish(.failure(HybridError.bluetoothUnavailable(
                    "Yuri needs Bluetooth access. Allow it in System Settings → Privacy & Security → Bluetooth.")))
            case .unsupported:
                finish(.failure(HybridError.bluetoothUnavailable("This Mac doesn't support Bluetooth Low Energy.")))
            default:
                break
            }
        }
    }

    nonisolated func centralManager(
        _ central: CBCentralManager, didDiscover peripheral: CBPeripheral,
        advertisementData: [String: Any], rssi RSSI: NSNumber
    ) {
        guard let serviceData = advertisementData[CBAdvertisementDataServiceDataKey] as? [CBUUID: Data] else { return }
        MainActor.assumeIsolated {
            for uuid in Self.serviceUUIDs {
                guard let data = serviceData[uuid], data.count == 20, !seen.contains(data) else { continue }
                seen.insert(data)
                if let advert = Hybrid.decryptAdvert(data, eidKey: eidKey) {
                    finish(.success(advert))
                    return
                }
            }
        }
    }
}

/// The WebSocket to the tunnel server (one protocol message per binary WebSocket message).
@MainActor
final class CableTunnel {
    private let task: URLSessionWebSocketTask

    init(url: URL, origin: String) {
        var request = URLRequest(url: url)
        request.setValue("fido.cable", forHTTPHeaderField: "Sec-WebSocket-Protocol")
        request.setValue(origin, forHTTPHeaderField: "Origin")
        task = URLSession.shared.webSocketTask(with: request)
        task.maximumMessageSize = 1 << 20
        task.resume()
    }

    func send(_ data: Data) async throws {
        try await cancellable { try await self.task.send(.data(data)) }
    }

    func receive() async throws -> Data {
        let message = try await cancellable { try await self.task.receive() }
        guard case .data(let data) = message else { throw HybridError.protocolViolation }
        return data
    }

    private func cancellable<T>(_ operation: @escaping () async throws -> T) async throws -> T {
        try await withTaskCancellationHandler {
            do {
                return try await operation()
            } catch {
                throw Task.isCancelled ? CancellationError() : HybridError.connectionFailed(error.localizedDescription)
            }
        } onCancel: {
            Task { @MainActor in self.close() }
        }
    }

    func close() {
        task.cancel(with: .normalClosure, reason: nil)
    }
}

/// A phone reached over the hybrid transport: QR code → BLE advert → tunnel → Noise → CTAP2.
@MainActor
final class HybridAuthenticator: CTAPAuthenticator {
    let transports = ["hybrid", "internal"]
    let performsUserVerification = true

    private let tunnel: CableTunnel
    private var crypter: Hybrid.Crypter
    private let revision: Int
    private let getInfo: CBOR?
    private var isClosed = false

    static func connect(coordinator: WebAuthnCoordinator, isCreate: Bool) async throws -> HybridAuthenticator {
        // A fresh identity key and secret per request; only the public key and secret go in the QR code.
        let identity = P256.KeyAgreement.PrivateKey()
        let secret = Data((0..<16).map { _ in UInt8.random(in: 0...255) })
        coordinator.showPhone(
            qr: Hybrid.qrString(identity: identity.publicKey, secret: secret, isCreate: isCreate),
            status: "Scan this QR code with your phone's camera."
        )

        let scanner = CableAdvertScanner(eidKey: Hybrid.derive(secret, salt: Data(), .eidKey, length: 64))
        let advert = try await scanner.waitForAdvert()
        coordinator.showPhone(qr: "", status: "Connecting to your phone…")

        guard let domain = Hybrid.domainName(advert.domainID),
              let url = Hybrid.connectURL(domain: domain, routingID: advert.routingID,
                                          tunnelID: Hybrid.derive(secret, salt: Data(), .tunnelID, length: 16)) else {
            throw HybridError.protocolViolation
        }
        let psk = Hybrid.derive(secret, salt: advert.plaintext, .psk, length: 32)
        let tunnel = CableTunnel(url: url, origin: "wss://\(domain)")
        do {
            var noise = Hybrid.NoiseInitiator(identity: identity)
            try await tunnel.send(noise.initialMessage(psk: psk))
            let keys = try noise.processResponse(await tunnel.receive())
            var crypter = Hybrid.Crypter(readKey: keys.readKey, writeKey: keys.writeKey)
            let post = try Hybrid.parsePostHandshake(crypter.decrypt(await tunnel.receive()))
            coordinator.showPhone(qr: "", status: "Continue on your phone.")
            return HybridAuthenticator(tunnel: tunnel, crypter: crypter, post: post)
        } catch {
            tunnel.close()
            throw error
        }
    }

    private init(tunnel: CableTunnel, crypter: Hybrid.Crypter, post: Hybrid.PostHandshake) {
        self.tunnel = tunnel
        self.crypter = crypter
        revision = post.revision
        getInfo = post.getInfo
    }

    func send(_ command: UInt8, _ parameters: CBOR?) async throws -> CBOR? {
        // getInfo came with the post-handshake message; it is never sent over the tunnel.
        if command == CTAPCommand.getInfo { return getInfo }

        var message = Data([command])
        if let parameters { message.append(parameters.encoded()) }
        if revision >= 1 { message.insert(0x01, at: 0) }   // message type: CTAP
        try await tunnel.send(crypter.encrypt(message))

        while true {
            var body = try crypter.decrypt(await tunnel.receive())
            if revision >= 1 {
                guard let type = body.first else { throw HybridError.protocolViolation }
                body = body.dropFirst()
                if type == 2 { continue }                  // update (e.g. linking info) — not a reply
                guard type == 1 else { throw HybridError.protocolViolation }
            }
            guard let status = body.first else { throw HybridError.protocolViolation }
            guard status == 0 else { throw CTAPError(status: status) }
            return body.count > 1 ? try CBOR.decode(body.dropFirst()) : nil
        }
    }

    func close() {
        guard !isClosed else { return }
        isClosed = true
        // Revision 1+: tell the phone the transaction is over, then let the tunnel close.
        guard revision >= 1, let shutdown = try? crypter.encrypt(Data([0x00])) else { return tunnel.close() }
        let tunnel = self.tunnel
        Task { @MainActor in
            try? await tunnel.send(shutdown)
            try? await Task.sleep(for: .seconds(2))
            tunnel.close()
        }
    }
}
