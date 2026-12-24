import Foundation
import WebKit

/// Chrome-compatible native messaging: lets extensions talk to companion apps
/// (e.g. 1Password's desktop app) through the host programs those apps register for Chrome.
///
/// Protocol (same as Chrome): the host is launched with the caller's origin as its argument;
/// each message is a 32-bit native-endian length followed by that many bytes of UTF-8 JSON.
enum NativeMessaging {
    struct HostManifest: Decodable {
        let name: String
        let path: String
        let type: String
        let allowedOrigins: [String]?

        enum CodingKeys: String, CodingKey {
            case name, path, type
            case allowedOrigins = "allowed_origins"
        }
    }

    enum NativeError: LocalizedError {
        case hostNotFound(String)
        case forbidden(String)
        case launchFailed(String)

        var errorDescription: String? {
            switch self {
            case .hostNotFound(let name): "Native messaging host \(name) is not installed."
            case .forbidden(let name): "This extension is not allowed to use \(name)."
            case .launchFailed(let reason): "Could not start the native host: \(reason)"
            }
        }
    }

    /// Where hosts are registered: Yuri's own folder first, then Chrome's (where apps such as
    /// 1Password already install theirs).
    static var searchDirectories: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [
            AppPaths.support.appending(path: "NativeMessagingHosts"),
            home.appending(path: "Library/Application Support/Google/Chrome/NativeMessagingHosts"),
            URL(fileURLWithPath: "/Library/Google/Chrome/NativeMessagingHosts"),
        ]
    }

    /// The origin Chrome would report for this extension.
    static func origin(for context: WKWebExtensionContext) -> String {
        "chrome-extension://\(context.uniqueIdentifier)/"
    }

    /// Finds the host manifest and checks that the extension is on its allow list.
    static func manifest(named name: String, origin: String) throws -> HostManifest {
        // Chrome's rule for host names; anything else (a "../" path) is refused.
        guard name.range(of: #"^[a-z0-9_]+(\.[a-z0-9_]+)*$"#, options: .regularExpression) != nil else {
            throw NativeError.hostNotFound(name)
        }
        for directory in searchDirectories {
            let file = directory.appending(path: "\(name).json")
            guard let data = try? Data(contentsOf: file),
                  let manifest = try? JSONDecoder().decode(HostManifest.self, from: data),
                  manifest.type == "stdio" else { continue }
            guard manifest.allowedOrigins?.contains(origin) == true else { throw NativeError.forbidden(name) }
            return manifest
        }
        throw NativeError.hostNotFound(name)
    }

    // MARK: - Framing

    static func frame(_ message: Any?) -> Data? {
        guard let json = try? JSONSerialization.data(withJSONObject: message ?? NSNull(), options: [.fragmentsAllowed]) else {
            return nil
        }
        var length = UInt32(json.count).littleEndian
        var data = Data(bytes: &length, count: 4)
        data.append(json)
        return data
    }

    /// Pulls complete messages off the front of `buffer`.
    static func drainMessages(from buffer: inout Data) -> [Any] {
        var messages: [Any] = []
        while buffer.count >= 4 {
            let length = buffer.prefix(4).enumerated().reduce(0) { $0 | Int($1.element) << (8 * $1.offset) }
            guard buffer.count >= 4 + length else { break }
            let body = buffer.subdata(in: buffer.startIndex + 4 ..< buffer.startIndex + 4 + length)
            buffer.removeFirst(4 + length)
            if let message = try? JSONSerialization.jsonObject(with: body, options: [.fragmentsAllowed]) {
                messages.append(message)
            }
        }
        return messages
    }
}

/// A running host process connected to an extension.
@MainActor
final class NativeMessagingHost {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private var buffer = Data()
    private var onMessage: ((Any) -> Void)?
    private var onExit: (() -> Void)?
    private var isStopped = false
    /// Writes happen here: a host that stops reading must not freeze the app.
    private let writer = DispatchQueue(label: "Yuri.NativeMessaging.write")
    /// What the host wrote, in order, also after it exits (see `exited`).
    private let reader = DispatchQueue(label: "Yuri.NativeMessaging.read")

    init(manifest: NativeMessaging.HostManifest, origin: String) throws {
        process.executableURL = URL(fileURLWithPath: manifest.path)
        process.arguments = [origin]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        // A host that has quit makes a write fail with an error instead of killing Yuri.
        _ = fcntl(input.fileHandleForWriting.fileDescriptor, F_SETNOSIGPIPE, 1)
        do {
            try process.run()
        } catch {
            throw NativeMessaging.NativeError.launchFailed(error.localizedDescription)
        }
    }

    func start(onMessage: @escaping (Any) -> Void, onExit: @escaping () -> Void) {
        self.onMessage = onMessage
        self.onExit = onExit
        let reader = reader
        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            // One queue for output and exit, so the last reply arrives before "exited".
            reader.async { Task { @MainActor in self?.received(chunk) } }
        }
        process.terminationHandler = { [weak self] _ in
            reader.async { Task { @MainActor in self?.exited() } }
        }
    }

    private func received(_ chunk: Data) {
        guard !chunk.isEmpty, !isStopped else { return }
        buffer.append(chunk)
        for message in NativeMessaging.drainMessages(from: &buffer) {
            onMessage?(message)
        }
    }

    private func exited() {
        output.fileHandleForReading.readabilityHandler = nil
        // Whatever the host wrote just before quitting.
        if let rest = try? output.fileHandleForReading.readToEnd() { received(rest) }
        let handler = onExit
        finish()
        handler?()
    }

    func send(_ message: Any?) {
        guard !isStopped, process.isRunning, let data = NativeMessaging.frame(message) else { return }
        let handle = input.fileHandleForWriting
        writer.async { try? handle.write(contentsOf: data) }
    }

    func stop() {
        guard !isStopped else { return }
        output.fileHandleForReading.readabilityHandler = nil
        if process.isRunning { process.terminate() }
        finish()
    }

    /// Lets go of the callbacks (they may hold the extension's port) and the pipes.
    private func finish() {
        isStopped = true
        onMessage = nil
        onExit = nil
        process.terminationHandler = nil
        let input = input.fileHandleForWriting
        writer.async { try? input.close() }
        try? output.fileHandleForReading.close()
    }
}
