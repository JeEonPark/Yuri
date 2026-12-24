import Foundation

struct HistoryEntry: Codable {
    var url: URL
    var title: String
    var visitCount: Int
    /// Visits that started from the address bar. Optional for files written before it existed.
    var typedCount: Int?
    var lastVisited: Date

    var typed: Int { typedCount ?? 0 }
}

/// Visited pages, used by the omnibox.
/// Persisted to ~/Library/Application Support/Yuri/history.json.
@MainActor
final class HistoryStore {
    struct Match {
        let entry: HistoryEntry
        let score: Double
        /// The query is a prefix of the URL (e.g. "git" → github.com), not just a word match.
        let isURLPrefix: Bool
    }

    struct PrefixCandidate {
        /// Completed text in address-bar form, e.g. "github.com".
        let text: String
        let url: URL
        let title: String
    }

    private(set) var entries: [String: HistoryEntry] = [:]
    private let fileURL: URL?
    private var saveTask: Task<Void, Never>?
    private let maxEntries = 5000

    init(fileURL: URL? = HistoryStore.defaultFileURL) {
        self.fileURL = fileURL
        load()
    }

    nonisolated static var defaultFileURL: URL {
        AppPaths.support.appending(path: "history.json")
    }

    func record(url: URL?, title: String?, typed: Bool = false, at date: Date = .now) {
        guard let url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let key = Self.stripped(url)
        var entry = entries[key] ?? HistoryEntry(url: url, title: "", visitCount: 0, typedCount: 0, lastVisited: date)
        entry.url = url
        entry.visitCount += 1
        if typed { entry.typedCount = entry.typed + 1 }
        entry.lastVisited = date
        if let title, !title.isEmpty { entry.title = title }
        entries[key] = entry
        trimIfNeeded()
        scheduleSave()
    }

    // MARK: - Queries

    /// Best inline-completion target for `query`. Hosts first ("g" → "github.com");
    /// full paths only once the query contains "/".
    func prefixCandidate(for query: String) -> PrefixCandidate? {
        let query = query.lowercased()
        guard !query.isEmpty, !query.contains(" "), !query.contains("://") else { return nil }
        let usable = entries.values.filter { !Self.isSearchResultsPage($0.url) }

        if !query.contains("/") {
            struct HostInfo { var score = 0.0; var root: HistoryEntry?; var best: HistoryEntry?; var bestScore = -1.0 }
            var hosts: [String: HostInfo] = [:]
            for entry in usable {
                guard let rawHost = entry.url.host()?.lowercased() else { continue }
                // "localhost:3000" is its own site, and its port stays in the address.
                let host = Self.withoutWWW(rawHost) + (entry.url.port.map { ":\($0)" } ?? "")
                let score = Self.frecency(entry)
                var info = hosts[host] ?? HostInfo()
                info.score += score
                if Self.stripped(entry.url).lowercased() == host { info.root = entry }
                if score > info.bestScore { info.best = entry; info.bestScore = score }
                hosts[host] = info
            }
            let wantsWWW = query.hasPrefix("www.")
            let match = hosts
                .filter { host, _ in
                    let text = wantsWWW ? "www.\(host)" : host
                    return text.hasPrefix(query) && text.count > query.count
                }
                .max { $0.value.score < $1.value.score }
            guard let (host, info) = match, let representative = info.root ?? info.best else { return nil }
            let scheme = representative.url.scheme ?? "https"
            let port = representative.url.port.map { ":\($0)" } ?? ""
            let url = info.root?.url ?? URL(string: "\(scheme)://\(representative.url.host() ?? host)\(port)/")
                ?? representative.url
            return PrefixCandidate(text: wantsWWW ? "www.\(host)" : host, url: url, title: info.root?.title ?? "")
        }

        let best = usable
            .filter {
                let text = Self.stripped($0.url).lowercased()
                return text.hasPrefix(query) && text.count > query.count
            }
            .max { Self.frecency($0) < Self.frecency($1) }
        guard let best else { return nil }
        return PrefixCandidate(text: Self.stripped(best.url), url: best.url, title: best.title)
    }

    /// Pages whose URL starts with the query, or whose title/URL words start with every term.
    func matches(for query: String, limit: Int) -> [Match] {
        let query = query.lowercased().trimmingCharacters(in: .whitespaces)
        let terms = query.split(separator: " ").map(String.init)
        guard !terms.isEmpty else { return [] }

        var results: [Match] = []
        for entry in entries.values where !Self.isSearchResultsPage(entry.url) {
            let stripped = Self.stripped(entry.url).lowercased()
            let isURLPrefix = terms.count == 1 && stripped.hasPrefix(query)
            var matched = isURLPrefix
            if !matched {
                let words = Self.words(in: entry.title) + Self.words(in: stripped)
                matched = terms.allSatisfy { term in words.contains { $0.hasPrefix(term) } }
            }
            if matched {
                results.append(Match(entry: entry, score: Self.frecency(entry), isURLPrefix: isURLPrefix))
            }
        }
        return Array(results.sorted {
            if $0.isURLPrefix != $1.isURLPrefix { return $0.isURLPrefix }
            return $0.score > $1.score
        }.prefix(limit))
    }

    // MARK: - Scoring

    /// Firefox-style frecency: typed visits weigh 3×, and older visits fade in buckets.
    nonisolated static func frecency(_ entry: HistoryEntry, now: Date = .now) -> Double {
        let days = max(0, now.timeIntervalSince(entry.lastVisited) / 86_400)
        let recency: Double = switch days {
        case ..<4: 1.0
        case ..<14: 0.7
        case ..<31: 0.5
        case ..<90: 0.3
        default: 0.1
        }
        return (Double(entry.visitCount) + Double(entry.typed) * 2) * recency
    }

    // MARK: - Helpers

    /// "https://www.github.com/a/" → "github.com/a"
    nonisolated static func stripped(_ url: URL) -> String {
        var text = url.absoluteString
        for prefix in ["https://", "http://"] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        text = withoutWWW(text)
        if text.hasSuffix("/") { text.removeLast() }
        return text
    }

    nonisolated static func withoutWWW(_ text: String) -> String {
        text.lowercased().hasPrefix("www.") ? String(text.dropFirst(4)) : text
    }

    nonisolated static func words(in text: String) -> [String] {
        text.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
    }

    /// Search result pages are covered by search suggestions; keeping them out of history
    /// matches stops e.g. google.com from taking over every "g".
    nonisolated static func isSearchResultsPage(_ url: URL) -> Bool {
        if SearchEngine.allCases.contains(where: { $0.isResultsPage(url) }) { return true }
        guard url.path() == "/search" || url.path() == "/" else { return false }
        let query = url.query() ?? ""
        return query.contains("q=")
    }

    /// Every page, most recently visited first (the History panel).
    var recent: [HistoryEntry] {
        entries.values.sorted { $0.lastVisited > $1.lastVisited }
    }

    /// Forgets one page.
    func remove(_ url: URL) {
        entries[Self.stripped(url)] = nil
        saveNow()
    }

    /// Forgets pages last visited at or after `date` (Settings → Privacy).
    func removeEntries(visitedSince date: Date) {
        entries = entries.filter { $0.value.lastVisited < date }
        saveNow()
    }

    private func trimIfNeeded() {
        guard entries.count > maxEntries else { return }
        // Down to 90%, so the sort runs once in a while, not on every page from then on.
        let keep = entries.sorted { Self.frecency($0.value) > Self.frecency($1.value) }.prefix(maxEntries * 9 / 10)
        entries = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
    }

    // MARK: - Persistence

    /// A history file existed at launch (even an empty one): history was kept, or cleared.
    private(set) var hasSavedFile = false

    private func load() {
        guard let fileURL, let data = try? Data(contentsOf: fileURL) else { return }
        hasSavedFile = true
        guard let list = try? JSONDecoder().decode([HistoryEntry].self, from: data) else {
            NSLog("Yuri: history could not be read; keeping a copy")
            SessionStore.keepUnreadable(fileURL)
            return
        }
        for entry in list {
            entries[Self.stripped(entry.url)] = entry
        }
    }

    /// Writes now if a change is waiting to be saved (quitting).
    func flushPendingSave() {
        guard saveTask != nil else { return }
        saveNow()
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

    func saveNow() {
        saveTask?.cancel()
        saveTask = nil
        guard let fileURL else { return }
        do {
            try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(Array(entries.values)).write(to: fileURL, options: .atomic)
        } catch {
            NSLog("Yuri: failed to save history: \(error)")
        }
    }
}
