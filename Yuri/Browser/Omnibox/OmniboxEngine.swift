import Foundation

struct OmniboxSuggestion: Identifiable, Equatable {
    enum Kind: Equatable {
        /// Open a URL the user typed or that inline completion filled in.
        case navigate
        case history
        case switchTab(UUID)
        case search
    }

    let kind: Kind
    /// Primary line: page title, typed URL, or search query.
    let title: String
    /// Secondary line: the URL in address-bar form.
    let detail: String?
    let url: URL
    var relevance: Int

    var id: String { "\(kind)|\(url.absoluteString)" }

    /// Two suggestions with the same key are duplicates; the more relevant one wins.
    var dedupeKey: String {
        kind == .search ? "search|\(title.lowercased())" : "url|\(HistoryStore.stripped(url).lowercased())"
    }
}

struct OpenTabInfo {
    let id: UUID
    let title: String
    let url: URL?
}

/// Builds omnibox results from several providers and ranks them by relevance,
/// loosely following Chrome's omnibox:
///
/// | Provider                 | Relevance            |
/// |--------------------------|----------------------|
/// | Inline completion        | 1500 (always first)  |
/// | Learned, picked 2+ times | 1450                 |
/// | What you typed           | 1400 / 1150 if inline|
/// | Learned shortcuts        | 1150 – 1350          |
/// | Open tabs                | 1100 / 900 word match|
/// | History, URL prefix      | 1000 – 1150          |
/// | History, word match      |  800 –  950          |
/// | Search suggestions       |  900 –  850          |
@MainActor
struct OmniboxEngine {
    static let maxResults = 8
    static let maxSearchSuggestions = 4

    let history: HistoryStore
    let shortcuts: ShortcutStore
    let openTabs: [OpenTabInfo]
    let currentTabID: UUID?

    struct Inline {
        /// Full text for the field: what the user typed + the completed rest.
        let text: String
        let url: URL
        let title: String
    }

    // MARK: - Inline completion

    func inlineCompletion(for typed: String) -> Inline? {
        let query = typed.lowercased()
        guard !query.isEmpty, !query.contains(" "), !query.contains("://") else { return nil }

        // A learned choice wins if it can be shown as a completion of the typed text.
        for (entry, _) in shortcuts.matches(for: query) where !entry.isSearch {
            let target = HistoryStore.stripped(entry.url)
            if target.lowercased().hasPrefix(query), target.count > query.count {
                return Inline(text: typed + target.dropFirst(typed.count), url: entry.url, title: entry.title)
            }
        }
        if let candidate = history.prefixCandidate(for: query) {
            return Inline(text: typed + candidate.text.dropFirst(typed.count), url: candidate.url, title: candidate.title)
        }
        return nil
    }

    // MARK: - Suggestions

    func suggestions(for input: String, inline: Inline?, searchSuggestions: [String]) -> [OmniboxSuggestion] {
        let query = input.trimmingCharacters(in: .whitespaces)
        guard !query.isEmpty else { return [] }
        var results: [OmniboxSuggestion] = []

        if let inline {
            let text = Self.display(inline.url)
            results.append(OmniboxSuggestion(
                kind: .navigate, title: inline.title.isEmpty ? text : inline.title,
                detail: text, url: inline.url, relevance: 1500
            ))
        }

        switch AddressResolver.suggestion(for: query) {
        case .open(let url):
            results.append(OmniboxSuggestion(
                kind: .navigate, title: query, detail: nil, url: url, relevance: inline == nil ? 1400 : 1150
            ))
        case .search(let text, let url):
            results.append(OmniboxSuggestion(
                kind: .search, title: text, detail: nil, url: url, relevance: inline == nil ? 1400 : 1150
            ))
        case nil:
            break
        }

        let normalized = ShortcutStore.normalize(query)
        for (entry, score) in shortcuts.matches(for: query).prefix(3) {
            let detail = entry.isSearch ? nil : Self.display(entry.url)
            // Picked at least twice for exactly this input: make it the Enter target.
            let isLearnedDefault = inline == nil && !entry.isSearch && entry.text == normalized && entry.hits >= 2
            results.append(OmniboxSuggestion(
                kind: entry.isSearch ? .search : .history,
                title: entry.title.isEmpty ? (detail ?? entry.text) : entry.title,
                detail: detail, url: entry.url,
                relevance: isLearnedDefault ? 1450 : 1150 + Int(score * 200)
            ))
        }

        for tab in openTabs where tab.id != currentTabID {
            guard let url = tab.url, let quality = Self.matchQuality(query, title: tab.title, url: url) else { continue }
            results.append(OmniboxSuggestion(
                kind: .switchTab(tab.id), title: tab.title, detail: Self.display(url),
                url: url, relevance: quality == .urlPrefix ? 1100 : 900
            ))
        }

        for match in history.matches(for: query, limit: 6) {
            let bonus = min(150, Int(40 * log2(1 + match.score)))
            let text = Self.display(match.entry.url)
            results.append(OmniboxSuggestion(
                kind: .history, title: match.entry.title.isEmpty ? text : match.entry.title,
                detail: text, url: match.entry.url,
                relevance: (match.isURLPrefix ? 1000 : 800) + bonus
            ))
        }

        for (index, text) in searchSuggestions.prefix(Self.maxSearchSuggestions).enumerated() {
            guard let url = AddressResolver.searchURL(for: text) else { continue }
            results.append(OmniboxSuggestion(
                kind: .search, title: text, detail: nil, url: url, relevance: 900 - index * 10
            ))
        }

        return Self.rank(results)
    }

    /// Dedupe (keeping the most relevant, and preferring "switch to tab"), sort, and cap.
    static func rank(_ suggestions: [OmniboxSuggestion]) -> [OmniboxSuggestion] {
        var best: [String: OmniboxSuggestion] = [:]
        for suggestion in suggestions {
            let key = suggestion.dedupeKey
            guard let existing = best[key] else {
                best[key] = suggestion
                continue
            }
            let isTab: (OmniboxSuggestion) -> Bool = { if case .switchTab = $0.kind { true } else { false } }
            if existing.relevance >= 1400 {
                continue // never replace the default match
            } else if isTab(suggestion) && !isTab(existing) {
                var tab = suggestion
                tab.relevance = max(tab.relevance, existing.relevance)
                best[key] = tab
            } else if suggestion.relevance > existing.relevance && !isTab(existing) {
                best[key] = suggestion
            }
        }
        return Array(best.values.sorted { $0.relevance > $1.relevance }.prefix(maxResults))
    }

    /// Address-bar form for display, with percent-escapes decoded (e.g. Japanese paths).
    static func display(_ url: URL) -> String {
        let text = HistoryStore.stripped(url)
        return text.removingPercentEncoding ?? text
    }

    enum MatchQuality { case urlPrefix, words }

    static func matchQuality(_ query: String, title: String, url: URL) -> MatchQuality? {
        let terms = query.lowercased().split(separator: " ").map(String.init)
        let stripped = HistoryStore.stripped(url).lowercased()
        if terms.count == 1, stripped.hasPrefix(terms[0]) { return .urlPrefix }
        let words = HistoryStore.words(in: title) + HistoryStore.words(in: stripped)
        let matched = !terms.isEmpty && terms.allSatisfy { term in words.contains { $0.hasPrefix(term) } }
        return matched ? .words : nil
    }
}
