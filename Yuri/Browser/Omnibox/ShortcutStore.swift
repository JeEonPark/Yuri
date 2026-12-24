import Foundation

/// What the user picked after typing a given text ("g" → github.com).
struct ShortcutEntry: Codable {
    var text: String
    var url: URL
    var title: String
    var isSearch: Bool
    var hits: Int
    var lastUsed: Date
}

/// Learns omnibox choices, like Chrome's shortcuts provider.
/// Persisted to ~/Library/Application Support/Yuri/shortcuts.json.
@MainActor
final class ShortcutStore {
    private(set) var entries: [String: ShortcutEntry] = [:]
    private let fileURL: URL?
    private var saveTask: Task<Void, Never>?
    private let maxEntries = 1000

    init(fileURL: URL? = ShortcutStore.defaultFileURL) {
        self.fileURL = fileURL
        load()
    }

    nonisolated static var defaultFileURL: URL {
        AppPaths.support.appending(path: "shortcuts.json")
    }

    func record(input: String, suggestion: OmniboxSuggestion, at date: Date = .now) {
        let text = Self.normalize(input)
        guard !text.isEmpty else { return }
        if case .switchTab = suggestion.kind { return }
        let isSearch = suggestion.kind == .search
        let key = "\(text)|\(suggestion.url.absoluteString)"
        var entry = entries[key] ?? ShortcutEntry(
            text: text, url: suggestion.url, title: suggestion.title, isSearch: isSearch, hits: 0, lastUsed: date
        )
        entry.hits += 1
        entry.lastUsed = date
        entry.title = suggestion.title
        entries[key] = entry
        trimIfNeeded()
        scheduleSave()
    }

    /// Learned entries whose recorded text starts with `input`, best first.
    func matches(for input: String) -> [(entry: ShortcutEntry, score: Double)] {
        let text = Self.normalize(input)
        guard !text.isEmpty else { return [] }
        return entries.values
            .filter { $0.text.hasPrefix(text) }
            .map { ($0, Self.score($0, input: text)) }
            .sorted { $0.score > $1.score }
    }

    /// More hits, a closer text match and recent use all raise the score (0…1).
    nonisolated static func score(_ entry: ShortcutEntry, input: String, now: Date = .now) -> Double {
        let days = max(0, now.timeIntervalSince(entry.lastUsed) / 86_400)
        let recency = pow(0.5, days / 14)
        let completeness = Double(input.count) / Double(max(entry.text.count, 1))
        let hits = min(Double(entry.hits), 5) / 5
        return recency * (0.4 + 0.3 * hits + 0.3 * completeness)
    }

    nonisolated static func normalize(_ input: String) -> String {
        input.trimmingCharacters(in: .whitespaces).lowercased()
    }

    /// Forgets choices made at or after `date` (cleared together with history).
    func removeEntries(usedSince date: Date) {
        entries = entries.filter { $0.value.lastUsed < date }
        saveNow()
    }

    private func trimIfNeeded() {
        guard entries.count > maxEntries else { return }
        let keep = entries.sorted { $0.value.lastUsed > $1.value.lastUsed }.prefix(maxEntries)
        entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    private func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        guard let list = try? JSONDecoder().decode([ShortcutEntry].self, from: data) else {
            // Kept beside it, not overwritten by the next save.
            SessionStore.keepUnreadable(fileURL)
            return
        }
        for entry in list {
            entries["\(entry.text)|\(entry.url.absoluteString)"] = entry
        }
    }

    private func scheduleSave() {
        guard fileURL != nil else { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// Writes now if a change is waiting to be saved (quitting).
    func flushPendingSave() {
        guard saveTask != nil else { return }
        saveNow()
    }

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(entries.values)).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Yuri: failed to save shortcuts: \(error)")
        }
    }
}
