import Foundation

/// Search suggestions from the engine chosen in Settings (off when Settings says so).
enum SearchSuggestService {
    static func fetch(_ query: String) async -> [String] {
        guard BrowserSettings.currentShowsSearchSuggestions, shouldFetch(query) else { return [] }
        let engine = SearchEngine.current
        let language = Locale.preferredLanguages.first?.split(separator: "-").first.map(String.init)
        guard let url = engine.suggestionURL(for: query, language: language) else { return [] }

        let request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 2)
        guard let (data, _) = try? await session.data(for: request) else { return [] }
        return engine.parseSuggestions(data).filter { $0.lowercased() != query.lowercased() }
    }

    /// What is typed must not be kept on disk or tied to cookies (also typed in private
    /// windows): no cache, no cookie jar.
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        return URLSession(configuration: configuration)
    }()

    /// Keep local addresses and explicit URLs out of the request.
    static func shouldFetch(_ query: String) -> Bool {
        let text = query.trimmingCharacters(in: .whitespaces).lowercased()
        guard !text.isEmpty, text.count <= 200 else { return false }
        let privateRanges = (16...31).map { "172.\($0)." }
        let blockedPrefixes = ["localhost", "127.", "192.168.", "10.", "169.254.", "[", "file:", "about:"] + privateRanges
        return !text.contains("://") && !blockedPrefixes.contains { text.hasPrefix($0) } && !looksLikeIPAddress(text)
    }

    /// An IPv4 address being typed: at least three numbers with dots ("192.16.4"), or a
    /// number with a port. A single dot ("3.14") is left alone; it is also a search.
    private static func looksLikeIPAddress(_ text: String) -> Bool {
        text.range(of: #"^\d{1,3}(\.\d{0,3}){2,3}(:\d*)?(/.*)?$|^\d{1,3}(\.\d{1,3}){0,3}:\d*(/.*)?$"#, options: .regularExpression) != nil
    }
}
