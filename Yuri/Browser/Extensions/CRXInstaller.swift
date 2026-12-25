import Foundation

/// Downloads Chrome Web Store extensions and unpacks them into a folder WebKit can load.
enum CRXInstaller {
    enum InstallError: LocalizedError {
        case invalidInput
        case downloadFailed(String)
        case notOffered
        case notACRX
        case unzipFailed
        case notSigned

        var errorDescription: String? {
            switch self {
            case .invalidInput: "Enter a Chrome Web Store link or a 32-letter extension ID."
            case .downloadFailed(let reason): "Download failed: \(reason)"
            case .notOffered: "The Chrome Web Store has no version of this extension that Yuri can use."
            case .notACRX: "The download was not a Chrome extension package."
            case .notSigned: "The download isn't the extension you asked for, so it wasn't added."
            case .unzipFailed: "Could not unpack the extension."
            }
        }
    }

    /// The Chrome version Yuri gives the store. For an extension that needs a newer Chrome the
    /// store sends nothing, so a real version stops working as extensions move on (1Password and
    /// Bitwarden, with 131). Yuri isn't Chrome and has no version to compare: this one is above
    /// any Chrome, so the store always sends the extension's current version.
    private static let storeChromeVersion = "9999.0.0.0"

    /// Extracts the extension ID from a Web Store URL or a bare ID.
    /// IDs are 32 characters in the range a–p.
    static func extensionID(from input: String) -> String? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isID: (Substring) -> Bool = { $0.count == 32 && $0.allSatisfy { ("a"..."p").contains($0) } }
        if isID(Substring(text)) { return text }
        guard let url = URL(string: text) else { return nil }
        return url.pathComponents.reversed().map { Substring($0) }.first(where: isID).map(String.init)
    }

    /// Whether a URL is a Web Store detail page, so the UI can offer "Add to Yuri".
    static func webStoreID(for url: URL?) -> String? {
        guard let url, let host = url.host(),
              host == "chromewebstore.google.com" || host == "chrome.google.com" else { return nil }
        return extensionID(from: url.absoluteString)
    }

    /// Downloads the CRX for `id` and unpacks it into `destination` (replacing it).
    static func install(id: String, into destination: URL) async throws {
        var components = URLComponents(string: "https://clients2.google.com/service/update2/crx")!
        components.queryItems = [
            URLQueryItem(name: "response", value: "redirect"),
            URLQueryItem(name: "prodversion", value: storeChromeVersion),
            URLQueryItem(name: "acceptformat", value: "crx2,crx3"),
            URLQueryItem(name: "x", value: "id=\(id)&uc"),
        ]
        guard let url = components.url else { throw InstallError.invalidInput }

        let data: Data
        do {
            let (body, response) = try await URLSession.shared.data(from: url)
            if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) {
                throw InstallError.downloadFailed("HTTP \(http.statusCode)")
            }
            // The store's answer when it has nothing for this browser: 204, no content.
            guard !body.isEmpty else { throw InstallError.notOffered }
            data = body
        } catch let error as InstallError {
            throw error
        } catch {
            throw InstallError.downloadFailed(error.localizedDescription)
        }

        guard CRXSignature.isValid(data, id: id) else { throw InstallError.notSigned }
        let zip = try zipPayload(of: data)
        try unzip(zip, into: destination)
    }

    /// Strips the CRX header (versions 2 and 3) and returns the ZIP archive inside.
    static func zipPayload(of crx: Data) throws -> Data {
        let bytes = [UInt8](crx)
        func uint32(at offset: Int) -> Int? {
            guard offset + 4 <= bytes.count else { return nil }
            return Int(bytes[offset]) | Int(bytes[offset + 1]) << 8 | Int(bytes[offset + 2]) << 16 | Int(bytes[offset + 3]) << 24
        }
        // Already a plain ZIP ("PK\u{3}\u{4}").
        if bytes.starts(with: [0x50, 0x4B, 0x03, 0x04]) { return crx }
        guard bytes.starts(with: Array("Cr24".utf8)), let version = uint32(at: 4) else { throw InstallError.notACRX }

        let start: Int
        switch version {
        case 3:
            guard let headerSize = uint32(at: 8) else { throw InstallError.notACRX }
            start = 12 + headerSize
        case 2:
            guard let keyLength = uint32(at: 8), let signatureLength = uint32(at: 12) else { throw InstallError.notACRX }
            start = 16 + keyLength + signatureLength
        default:
            throw InstallError.notACRX
        }
        guard start < bytes.count else { throw InstallError.notACRX }
        return crx.subdata(in: start..<crx.count)
    }

    /// Unpacks a ZIP into `destination` with the system `ditto`.
    static func unzip(_ zip: Data, into destination: URL) throws {
        let fileManager = FileManager.default
        let archive = fileManager.temporaryDirectory.appending(path: "yuri-\(UUID().uuidString).zip")
        try zip.write(to: archive)
        defer { try? fileManager.removeItem(at: archive) }

        try? fileManager.removeItem(at: destination)
        try fileManager.createDirectory(at: destination, withIntermediateDirectories: true)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/ditto")
        process.arguments = ["-x", "-k", archive.path, destination.path]
        try process.run()
        process.waitUntilExit()
        guard process.terminationStatus == 0,
              fileManager.fileExists(atPath: destination.appending(path: "manifest.json").path) else {
            try? fileManager.removeItem(at: destination)
            throw InstallError.unzipFailed
        }
    }
}
