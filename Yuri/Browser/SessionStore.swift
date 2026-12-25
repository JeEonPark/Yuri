import Foundation

struct SavedTab: Codable {
    var id: UUID
    var url: URL?
    var title: String
    var faviconURL: URL?
    /// Set when the tab is a bookmark's (or favorite's) live tab.
    var bookmarkID: UUID?
    /// Where the bookmark's page landed after redirects (so it isn't taken as "left").
    var bookmarkLandingURL: URL?
}

/// A favorite or bookmark, or a folder when `items` is set.
struct SavedBookmarkNode: Codable {
    var id: UUID
    var title: String
    var url: URL?
    var faviconURL: URL?
    var items: [SavedBookmarkNode]?
    var isExpanded: Bool?
}

struct SavedProfile: Codable {
    var id: UUID
    var name: String
    var symbol: String
    var tint: ProfileTint
    var glass: Double?
    var colorStrength: Double?
    var blur: Double?
    /// Older scale (0 solid … 0.5 frosted … 1 see-through); migrated into `glass`.
    var transparency: Double?
    var usesDefaultDataStore: Bool
    var tabs: [SavedTab]
    var selectedTabID: UUID?
    var favorites: [SavedBookmarkNode]?
    var bookmarks: [SavedBookmarkNode]?
    var languages: [String]?
    /// Remembered camera / microphone / location answers: origin → permission → decision.
    var sitePermissions: [String: [String: String]]?
    /// App links a site may open without asking: origin → schemes.
    var appLinks: [String: [String]]?
}

/// A window other than the main one (⌘N): which profile and tabs it shows.
struct SavedWindow: Codable {
    var id: UUID
    var activeProfileID: UUID?
    /// Profile id → tab id.
    var selections: [String: UUID]?
    var isSidebarVisible: Bool?
}

struct SessionSnapshot: Codable {
    var profiles: [SavedProfile]?
    var activeProfileID: UUID?
    var isSidebarVisible: Bool?
    var windows: [SavedWindow]?

    // Pre-profile format: a single tab list. Read once and migrated into the first profile.
    var tabs: [SavedTab]?
    var selectedTabID: UUID?
}

/// Persists profiles, their tabs and bookmarks to ~/Library/Application Support/Yuri/session.json.
struct SessionStore {
    private let fileURL: URL = {
        AppPaths.support.appending(path: "session.json")
    }()

    /// Yuri has been used with these files before (even if the session can't be read).
    var exists: Bool { FileManager.default.fileExists(atPath: fileURL.path) }

    func load() -> SessionSnapshot? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        do {
            return try JSONDecoder().decode(SessionSnapshot.self, from: data)
        } catch {
            // Starting fresh would overwrite every profile, tab and bookmark at the next
            // save: the file is kept beside it first.
            NSLog("Yuri: session.json could not be read (\(error)); keeping a copy")
            SessionStore.keepUnreadable(fileURL)
            return nil
        }
    }

    /// The first profile's website languages, read before anything else starts (for WebKit,
    /// see WebsiteLanguages.applyToWebKit). Quiet: `load()` deals with an unreadable file.
    func firstProfileLanguages() -> [String] {
        guard let data = try? Data(contentsOf: fileURL),
              let snapshot = try? JSONDecoder().decode(SessionSnapshot.self, from: data) else { return [] }
        return snapshot.profiles?.first?.languages ?? []
    }

    /// Copies a file that couldn't be read to "<name>-unreadable-<date>.json".
    static func keepUnreadable(_ fileURL: URL) {
        let stamp = Int(Date().timeIntervalSince1970)
        let name = fileURL.deletingPathExtension().lastPathComponent
        let copy = fileURL.deletingLastPathComponent().appending(path: "\(name)-unreadable-\(stamp).json")
        try? FileManager.default.copyItem(at: fileURL, to: copy)
    }

    /// Writes, one after another, off the main thread.
    private static let writer = DispatchQueue(label: "Yuri.SessionStore.write")

    /// Encoded here, written on `writer`; `waiting` returns once it is on disk (quitting).
    func save(_ snapshot: SessionSnapshot, waiting: Bool = false) {
        let data: Data
        do {
            data = try JSONEncoder().encode(snapshot)
        } catch {
            NSLog("Yuri: failed to save session: \(error)")
            return
        }
        let fileURL = fileURL
        let write = {
            do {
                try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
                try data.write(to: fileURL, options: .atomic)
            } catch {
                NSLog("Yuri: failed to save session: \(error)")
            }
        }
        if waiting { Self.writer.sync(execute: write) } else { Self.writer.async(execute: write) }
    }
}
