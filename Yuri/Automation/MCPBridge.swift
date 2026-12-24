import Foundation

/// `Yuri --mcp`: the process Claude Code starts (a stdio MCP server). It answers the
/// handshake and the tool list itself, so a Claude session starting up never launches Yuri;
/// the first tool call connects to Yuri's socket (opening Yuri in the background if it isn't
/// running) and from then on passes calls through and answers back, one JSON message per line.
final class MCPBridge: @unchecked Sendable {
    private let outputLock = NSLock()
    private let connectionLock = NSLock()
    private var socket: Int32 = -1
    /// Calls sent to Yuri and not answered yet (JSON-encoded ids), answered with an error if
    /// Yuri goes away.
    private var pending: [String: Any] = [:]
    private let pendingLock = NSLock()

    nonisolated static func run() -> Never {
        signal(SIGPIPE, SIG_IGN)
        let bridge = MCPBridge()
        while let line = readLine(strippingNewline: true) {
            guard !line.isEmpty, let data = line.data(using: .utf8) else { continue }
            bridge.handle(data)
        }
        exit(0)
    }

    private func handle(_ data: Data) {
        guard let message = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return reply(error: -32700, message: "Parse error", id: NSNull())
        }
        let id = message["id"]
        switch message["method"] as? String {
        case "initialize":
            let params = message["params"] as? [String: Any]
            let requested = params?["protocolVersion"] as? String ?? ""
            let version = AutomationCatalog.protocolVersions.contains(requested)
                ? requested : AutomationCatalog.protocolVersions[1]
            let info = Bundle.main.infoDictionary
            reply(result: [
                "protocolVersion": version,
                "capabilities": ["tools": ["listChanged": false]],
                "serverInfo": [
                    "name": AutomationCatalog.serverName,
                    "title": "Claude in Yuri",
                    "version": info?["CFBundleShortVersionString"] as? String ?? "0",
                ],
                "instructions": AutomationCatalog.instructions,
            ], id: id)
        case "ping":
            reply(result: [:], id: id)
        case "tools/list":
            reply(result: ["tools": AutomationCatalog.tools], id: id)
        case "tools/call":
            guard let id else { return }
            DispatchQueue.global(qos: .userInitiated).async { self.forward(data, id: id) }
        case "notifications/cancelled":
            // Lets Yuri stop waiting (for a page to load, say) when the call was cancelled.
            connectionLock.lock()
            if socket >= 0 { send(data, on: socket) }
            connectionLock.unlock()
        case let method?:
            if id != nil, !method.hasPrefix("notifications/") {
                reply(error: -32601, message: "Method not found: \(method)", id: id ?? NSNull())
            }
        case nil:
            break
        }
    }

    // MARK: - To and from Yuri

    private func forward(_ data: Data, id: Any) {
        // Not opening Yuri for a call it won't take.
        guard ClaudeAccess.isTurnedOn else { return reply(toolError: AutomationCatalog.turnedOffMessage, id: id) }
        connectionLock.lock()
        if socket < 0 { socket = connect() }
        let socket = self.socket
        if socket >= 0 {
            track(id)
            if !send(data, on: socket) {
                self.socket = -1
                close(socket)
                untrack(id)
            }
        }
        connectionLock.unlock()
        if socket < 0 || self.socket != socket {
            reply(toolError: "Couldn't reach Yuri. Make sure Yuri is installed in Applications and can open, then try again.", id: id)
        }
    }

    /// Connects to Yuri, opening it in the background first if nothing is listening.
    private func connect() -> Int32 {
        let path = AutomationCatalog.socketPath
        if let fd = Self.open(path) { return started(fd) }
        launchYuri()
        let deadline = Date().addingTimeInterval(30)
        while Date() < deadline {
            usleep(200_000)
            if let fd = Self.open(path) { return started(fd) }
        }
        return -1
    }

    private func started(_ fd: Int32) -> Int32 {
        Thread.detachNewThread { [self] in readReplies(from: fd) }
        return fd
    }

    private static func open(_ path: String) -> Int32? {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { buffer in
            buffer.copyBytes(from: bytes)
            buffer[bytes.count] = 0
        }
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard result == 0 else { close(fd); return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        return fd
    }

    /// Opens this Yuri (the app around this executable) without bringing it to the front, so
    /// the user's typing stays where it is.
    private func launchYuri() {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/open")
        var arguments = ["-g", "-a", Bundle.main.bundlePath]
        if let support = UserDefaults.standard.string(forKey: "YuriSupportDirectory") {
            arguments += ["--args", "-YuriSupportDirectory", support]
        }
        process.arguments = arguments
        try? process.run()
        process.waitUntilExit()
    }

    private func readReplies(from fd: Int32) {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 64 * 1024)
        while true {
            let count = read(fd, &chunk, chunk.count)
            if count <= 0 { break }
            buffer.append(chunk, count: count)
            while let newline = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<newline]
                buffer = Data(buffer[(newline + 1)...])
                guard !line.isEmpty else { continue }
                if let message = (try? JSONSerialization.jsonObject(with: line)) as? [String: Any], let id = message["id"] {
                    untrack(id)
                }
                write(Data(line))
            }
        }
        connectionLock.lock()
        if socket == fd { socket = -1 }
        connectionLock.unlock()
        close(fd)
        // Yuri quit (or was reinstalled) mid-call.
        pendingLock.lock()
        let orphans = pending
        pending = [:]
        pendingLock.unlock()
        for id in orphans.values {
            reply(toolError: "Yuri closed before finishing. Try again (Yuri opens again if needed).", id: id)
        }
    }

    private static func key(for id: Any) -> String {
        (try? JSONSerialization.data(withJSONObject: [id], options: [.fragmentsAllowed]))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "\(id)"
    }

    private func track(_ id: Any) {
        pendingLock.lock(); pending[Self.key(for: id)] = id; pendingLock.unlock()
    }

    private func untrack(_ id: Any) {
        pendingLock.lock(); pending[Self.key(for: id)] = nil; pendingLock.unlock()
    }

    @discardableResult
    private func send(_ data: Data, on fd: Int32) -> Bool {
        var line = data
        line.append(0x0A)
        return line.withUnsafeBytes { buffer in
            var offset = 0
            while offset < buffer.count {
                let written = Darwin.write(fd, buffer.baseAddress! + offset, buffer.count - offset)
                if written <= 0 { return false }
                offset += written
            }
            return true
        }
    }

    // MARK: - To Claude

    private func write(_ data: Data) {
        outputLock.lock()
        defer { outputLock.unlock() }
        var line = data
        line.append(0x0A)
        FileHandle.standardOutput.write(line)
    }

    private func reply(result: [String: Any], id: Any?) {
        guard let id else { return }
        send(["jsonrpc": "2.0", "id": id, "result": result])
    }

    private func reply(error code: Int, message: String, id: Any) {
        send(["jsonrpc": "2.0", "id": id, "error": ["code": code, "message": message]])
    }

    private func reply(toolError text: String, id: Any) {
        reply(result: ["content": [["type": "text", "text": text]], "isError": true], id: id)
    }

    private func send(_ message: [String: Any]) {
        guard let data = try? JSONSerialization.data(withJSONObject: message, options: [.withoutEscapingSlashes]) else { return }
        write(data)
    }
}
