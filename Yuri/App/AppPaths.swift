import Foundation

/// Where Yuri keeps its files: ~/Library/Application Support/Yuri.
/// Launching with `-YuriSupportDirectory <path>` points an instance at other files,
/// so a change can be tried out without touching the real session.
enum AppPaths {
    nonisolated static let support: URL = {
        if let override = UserDefaults.standard.string(forKey: "YuriSupportDirectory"), !override.isEmpty {
            return URL(fileURLWithPath: override, isDirectory: true)
        }
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appending(path: "Yuri")
    }()
}
