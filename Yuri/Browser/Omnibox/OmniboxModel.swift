import Foundation
import Observation

/// Live state of one address bar while the user is typing.
@MainActor
@Observable
final class OmniboxModel {
    private(set) var input = ""
    private(set) var suggestions: [OmniboxSuggestion] = []
    var selectedIndex = 0

    @ObservationIgnored private var inline: OmniboxEngine.Inline?
    @ObservationIgnored private var remoteQuery = ""
    @ObservationIgnored private var remoteResults: [String] = []
    @ObservationIgnored private var fetchTask: Task<Void, Never>?

    var selected: OmniboxSuggestion? {
        suggestions.indices.contains(selectedIndex) ? suggestions[selectedIndex] : nil
    }

    /// Recomputes suggestions for new input and returns the inline completion text, if any.
    func update(typed: String, allowInline: Bool, engine: OmniboxEngine) -> String? {
        // Text was deleted (a completion removed with space + delete, or a letter): as in
        // Chrome, Return then does what was typed (searches it), not a remembered link.
        let deleted = (typed as NSString).length < (input as NSString).length
        input = typed
        inline = allowInline ? engine.inlineCompletion(for: typed) : nil
        suggestions = engine.suggestions(for: typed, inline: inline, searchSuggestions: currentRemoteResults())
        if deleted { putTypedFirst() }
        selectedIndex = 0
        scheduleFetch(engine: engine)
        return inline?.text
    }

    /// "Search for what was typed" (or "open the typed address") moves to the top.
    private func putTypedFirst() {
        let typed = input.trimmingCharacters(in: .whitespaces)
        guard let index = suggestions.firstIndex(where: { suggestion in
            suggestion.title == typed && {
                if case .search = suggestion.kind { return true }
                if case .navigate = suggestion.kind { return suggestion.detail == nil }
                return false
            }()
        }), index > 0 else { return }
        suggestions.insert(suggestions.remove(at: index), at: 0)
    }

    func move(by delta: Int) -> Bool {
        guard !suggestions.isEmpty else { return false }
        selectedIndex = min(max(selectedIndex + delta, 0), suggestions.count - 1)
        return true
    }

    func reset() {
        fetchTask?.cancel()
        input = ""
        inline = nil
        suggestions = []
        selectedIndex = 0
        remoteQuery = ""
        remoteResults = []
    }

    /// Older results stay visible while new ones load, but only those still matching the input.
    private func currentRemoteResults() -> [String] {
        let query = input.lowercased()
        guard !remoteQuery.isEmpty, query.hasPrefix(remoteQuery.lowercased()) else { return [] }
        return remoteResults.filter { $0.lowercased().hasPrefix(query) }
    }

    private func scheduleFetch(engine: OmniboxEngine) {
        fetchTask?.cancel()
        let query = input.trimmingCharacters(in: .whitespaces)
        // Do not send things that look like addresses to the search engine.
        guard SearchSuggestService.shouldFetch(query),
              case .search = AddressResolver.suggestion(for: query) else { return }

        fetchTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled else { return }
            let results = await SearchSuggestService.fetch(query)
            guard !Task.isCancelled, let self, self.input.trimmingCharacters(in: .whitespaces) == query else { return }
            self.remoteQuery = query
            self.remoteResults = results
            let selectedID = self.selected?.id
            self.suggestions = engine.suggestions(
                for: self.input, inline: self.inline, searchSuggestions: self.currentRemoteResults()
            )
            self.selectedIndex = self.suggestions.firstIndex { $0.id == selectedID } ?? 0
        }
    }
}
