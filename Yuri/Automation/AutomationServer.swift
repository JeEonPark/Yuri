import Foundation
import os

/// Yuri's end of the MCP bridge: listens on a Unix socket in Yuri's folder (owner-only, never
/// the network) and runs each tool call it receives on the main actor. One connection per
/// Claude session; calls on a connection may overlap.
final class AutomationServer: @unchecked Sendable {
    static let shared = AutomationServer()
    static let log = Logger(subsystem: "app.yuri.Yuri", category: "automation")

    private var listener: Int32 = -1
    private let queue = DispatchQueue(label: "app.yuri.automation")
    private var acceptSource: DispatchSourceRead?
    /// Connected Claude sessions (used on `queue`).
    private let connections = NSHashTable<AutomationConnection>.weakObjects()

    /// Starts listening (once). A socket left by a Yuri that crashed is replaced.
    func start() {
        queue.async { [self] in
            guard listener < 0 else { return }
            let path = AutomationCatalog.socketPath
            try? FileManager.default.createDirectory(
                at: URL(fileURLWithPath: path).deletingLastPathComponent(), withIntermediateDirectories: true
            )
            unlink(path)
            let fd = socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return Self.log.error("socket failed: \(errno)") }
            var address = sockaddr_un()
            address.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(path.utf8)
            guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else {
                close(fd)
                return Self.log.error("socket path too long")
            }
            withUnsafeMutableBytes(of: &address.sun_path) { buffer in
                buffer.copyBytes(from: bytes)
                buffer[bytes.count] = 0
            }
            // Owner-only from the start: no moment where another user could connect.
            let oldMask = umask(0o077)
            let bound = withUnsafePointer(to: &address) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            umask(oldMask)
            guard bound == 0, listen(fd, 8) == 0 else {
                close(fd)
                return Self.log.error("bind/listen failed: \(errno)")
            }
            chmod(path, 0o600)
            listener = fd
            let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
            source.setEventHandler { [weak self] in self?.acceptConnection() }
            source.resume()
            acceptSource = source
            Self.log.notice("listening")
        }
    }

    /// Stops listening, hangs up on connected sessions and removes the socket (turned off, or
    /// on quit), so the bridge knows Yuri is gone.
    func stop() {
        queue.sync {
            acceptSource?.cancel()
            acceptSource = nil
            if listener >= 0 { close(listener) }
            listener = -1
            unlink(AutomationCatalog.socketPath)
            for connection in connections.allObjects { connection.hangUp() }
        }
    }

    private func acceptConnection() {
        let fd = accept(listener, nil, nil)
        guard fd >= 0 else { return }
        // Only this user's own processes.
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard getpeereid(fd, &uid, &gid) == 0, uid == getuid() else {
            close(fd)
            return Self.log.error("refused a connection from another user")
        }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        let connection = AutomationConnection(fd: fd)
        connections.add(connection)
        Thread.detachNewThread { connection.run() }
    }
}

/// One Claude session's connection: reads calls line by line and writes each answer when its
/// tool finishes.
final class AutomationConnection: @unchecked Sendable {
    private let fd: Int32
    private let writeLock = NSLock()
    private let closeLock = NSLock()
    private var isClosed = false
    private let tasksLock = NSLock()
    private var tasks: [String: Task<Void, Never>] = [:]
    /// What Yuri remembers about this Claude session.
    private let session = AutomationSession()

    init(fd: Int32) { self.fd = fd }

    /// Ends the connection: `run` stops reading, cancels what is running and closes it.
    func hangUp() {
        closeLock.lock()
        defer { closeLock.unlock() }
        if !isClosed { shutdown(fd, SHUT_RDWR) }
    }

    func run() {
        Task { @MainActor in AutomationState.shared.clientConnected() }
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { break }
            buffer.append(chunk, count: count)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[buffer.startIndex..<newline])
                buffer = Data(buffer[(newline + 1)...])
                if !line.isEmpty { handle(line) }
            }
        }
        tasksLock.lock()
        let running = tasks.values
        tasks = [:]
        tasksLock.unlock()
        for task in running { task.cancel() }
        closeLock.lock()
        isClosed = true
        close(fd)
        closeLock.unlock()
        Task { @MainActor in AutomationState.shared.clientDisconnected() }
    }

    private static func key(for id: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: [id], options: [.fragmentsAllowed]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\(id)"
    }

    private func handle(_ line: Data) {
        guard let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any] else { return }
        let method = message["method"] as? String
        if method == "notifications/cancelled" {
            let params = message["params"] as? [String: Any]
            if let requestID = params?["requestId"] {
                tasksLock.lock()
                let task = tasks.removeValue(forKey: Self.key(for: requestID))
                tasksLock.unlock()
                task?.cancel()
            }
            return
        }
        guard let id = message["id"] else { return }
        guard method == "tools/call", let params = message["params"] as? [String: Any],
              let name = params["name"] as? String else {
            return send(["jsonrpc": "2.0", "id": id, "error": ["code": -32601, "message": "Unsupported"]])
        }
        let arguments = params["arguments"] as? [String: Any] ?? [:]
        let key = Self.key(for: id)
        // JSON objects aren't Sendable; they cross to the main actor as data.
        let argumentData = (try? JSONSerialization.data(withJSONObject: arguments)) ?? Data("{}".utf8)
        let task = Task { @MainActor [weak self, session] in
            let arguments = ((try? JSONSerialization.jsonObject(with: argumentData)) as? [String: Any]) ?? [:]
            let result = await AutomationTools.$session.withValue(session) {
                await AutomationTools.shared.call(name, arguments: arguments)
            }
            let encoded = result.encoded()
            self?.finish(id: key, result: encoded)
        }
        tasksLock.lock()
        tasks[key] = task
        tasksLock.unlock()
    }

    private func finish(id key: String, result: Data) {
        tasksLock.lock()
        tasks[key] = nil
        tasksLock.unlock()
        // {"jsonrpc":"2.0","id":<id>,"result":<result>} without decoding the result again.
        var line = Data("{\"jsonrpc\":\"2.0\",\"id\":".utf8)
        line.append(Data(String(key.dropFirst().dropLast()).utf8))
        line.append(Data(",\"result\":".utf8))
        line.append(result)
        line.append(Data("}".utf8))
        write(line)
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message) else { return }
        write(data)
    }

    private func write(_ data: Data) {
        writeLock.lock()
        defer { writeLock.unlock() }
        var line = data
        line.append(0x0A)
        line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { return }
                offset += written
            }
        }
    }
}

/// A tool's answer: text, images, or an error the model should read.
struct ToolResult {
    enum Content {
        case text(String)
        case jpeg(Data)
    }

    var content: [Content]
    var isError = false

    static func text(_ text: String) -> ToolResult { ToolResult(content: [.text(text)]) }
    static func error(_ text: String) -> ToolResult { ToolResult(content: [.text(text)], isError: true) }

    func encoded() -> Data {
        let items: [[String: Any]] = content.map {
            switch $0 {
            case .text(let text): ["type": "text", "text": text]
            case .jpeg(let data): ["type": "image", "data": data.base64EncodedString(), "mimeType": "image/jpeg"]
            }
        }
        var result: [String: Any] = ["content": items]
        if isError { result["isError"] = true }
        return (try? JSONSerialization.data(withJSONObject: result, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
    }
}
