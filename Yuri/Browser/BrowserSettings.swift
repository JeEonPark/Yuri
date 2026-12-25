import AppKit
import Observation

/// Where address-bar searches go, and where their suggestions come from.
enum SearchEngine: String, CaseIterable, Identifiable {
    // Raw values are persisted.
    case google, naver, duckDuckGo, brave

    var id: String { rawValue }

    var name: String {
        switch self {
        case .google: "Google"
        case .naver: "Naver"
        case .duckDuckGo: "DuckDuckGo"
        case .brave: "Brave Search"
        }
    }

    /// The engine chosen in Settings (read straight from defaults, so it works from any thread).
    nonisolated static var current: SearchEngine {
        UserDefaults.standard.string(forKey: BrowserSettings.Keys.searchEngine).flatMap(SearchEngine.init(rawValue:)) ?? .google
    }

    nonisolated func searchURL(for query: String) -> URL? {
        let q = Self.encode(query)
        return switch self {
        case .google: URL(string: "https://www.google.com/search?q=\(q)")
        case .naver: URL(string: "https://search.naver.com/search.naver?query=\(q)")
        case .duckDuckGo: URL(string: "https://duckduckgo.com/?q=\(q)")
        case .brave: URL(string: "https://search.brave.com/search?q=\(q)")
        }
    }

    nonisolated func suggestionURL(for query: String, language: String?) -> URL? {
        let q = Self.encode(query)
        return switch self {
        case .google:
            URL(string: "https://suggestqueries.google.com/complete/search?client=firefox&ie=utf-8&oe=utf-8&q=\(q)"
                + (language.map { "&hl=\($0)" } ?? ""))
        case .naver:
            URL(string: "https://ac.search.naver.com/nx/ac?q=\(q)&con=1&frm=nv&ans=2&r_format=json&r_enc=UTF-8&r_unicode=0&t_koreng=1&run=2&rev=4&q_enc=UTF-8&st=100")
        case .duckDuckGo:
            URL(string: "https://duckduckgo.com/ac/?q=\(q)&type=list")
        case .brave:
            URL(string: "https://search.brave.com/api/suggest?q=\(q)")
        }
    }

    /// Reads a suggestion response: OpenSearch `["query", ["a", "b"]]`, or Naver's own format.
    nonisolated func parseSuggestions(_ data: Data) -> [String] {
        guard let json = try? JSONSerialization.jsonObject(with: data) else { return [] }
        switch self {
        case .naver:
            // {"items": [[["suggestion", "0"], ...]]}
            guard let items = (json as? [String: Any])?["items"] as? [[[Any]]], let first = items.first else { return [] }
            return first.compactMap { $0.first as? String }
        case .google, .duckDuckGo, .brave:
            guard let list = json as? [Any], list.count > 1 else { return [] }
            return list[1] as? [String] ?? []
        }
    }

    /// A results page of this engine (kept out of history matches; suggestions cover them).
    nonisolated func isResultsPage(_ url: URL) -> Bool {
        let host = url.host()?.lowercased() ?? ""
        return switch self {
        case .google: host.contains("google.") && url.path() == "/search"
        case .naver: host == "search.naver.com"
        case .duckDuckGo: host.hasSuffix("duckduckgo.com") && (url.query() ?? "").contains("q=")
        case .brave: host == "search.brave.com" && url.path() == "/search"
        }
    }

    /// Strict percent-encoding: "+" and "&" in a query must not change its meaning.
    private nonisolated static func encode(_ query: String) -> String {
        let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return query.addingPercentEncoding(withAllowedCharacters: unreserved) ?? query
    }
}

enum SettingsPane: Hashable {
    case general, languages, extensions, privacy, shortcuts, claude
}

/// App-wide preferences, shown in Settings (⌘,).
@MainActor
@Observable
final class BrowserSettings {
    enum Keys {
        static let searchEngine = "searchEngine"
        static let showsSearchSuggestions = "showsSearchSuggestions"
        static let pageZoom = "pageZoom"
        static let siteZoom = "siteZoom"
        static let externalLinks = "externalLinks"
        static let translationTarget = "translationTarget"
        static let automaticPictureInPicture = "automaticPictureInPicture"
        static let asksBeforeQuitting = "asksBeforeQuitting"
    }

    /// Where links from other apps open (when Yuri is the default browser).
    var externalLinks: ExternalLinkTarget {
        didSet { defaults.set(externalLinks.rawValue, forKey: Keys.externalLinks) }
    }

    static let zoomLevels: [Double] = [0.75, 0.85, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2]

    @ObservationIgnored private let defaults = UserDefaults.standard

    /// Leaving a tab with a call or a playing video floats its video in its own window
    /// (and coming back puts it back), as in Arc.
    var automaticPictureInPicture: Bool {
        didSet { defaults.set(automaticPictureInPicture, forKey: Keys.automaticPictureInPicture) }
    }

    /// ⌘Q quits only when pressed twice (see QuitGuard).
    var asksBeforeQuitting: Bool {
        didSet { defaults.set(asksBeforeQuitting, forKey: Keys.asksBeforeQuitting) }
    }

    /// The language "Translate Page" translates into (a language identifier, e.g. "ko").
    var translationTarget: String {
        didSet { defaults.set(translationTarget, forKey: Keys.translationTarget) }
    }

    /// macOS's first language.
    static var defaultTranslationTarget: String {
        let list = CFPreferencesCopyAppValue("AppleLanguages" as CFString, kCFPreferencesAnyApplication) as? [String]
        let first = list?.first.map(Locale.Language.init(identifier:)) ?? Locale.current.language
        return first.minimalIdentifier
    }

    var searchEngine: SearchEngine {
        didSet { defaults.set(searchEngine.rawValue, forKey: Keys.searchEngine) }
    }

    var showsSearchSuggestions: Bool {
        didSet { defaults.set(showsSearchSuggestions, forKey: Keys.showsSearchSuggestions) }
    }

    /// Default zoom for every page.
    var pageZoom: Double {
        didSet {
            defaults.set(pageZoom, forKey: Keys.pageZoom)
            pageZoomDidChange?(pageZoom)
        }
    }
    @ObservationIgnored var pageZoomDidChange: ((Double) -> Void)?

    /// Zoom chosen with ⌘+/⌘− for particular sites (host → level), like Chrome.
    @ObservationIgnored private var siteZoom: [String: Double]

    /// The Settings pane on show (⌘⇧⌫ opens Privacy).
    var pane: SettingsPane = .general
    /// The profile the Privacy pane should start on: the one of the window ⌘⇧⌫ came from.
    var privacyProfileRequest: UUID?

    func zoom(forHost host: String?) -> Double {
        host.flatMap { siteZoom[$0] } ?? pageZoom
    }

    func setZoom(_ level: Double, forHost host: String) {
        if abs(level - pageZoom) < 0.001 {
            siteZoom[host] = nil
        } else {
            siteZoom[host] = level
        }
        if remembersSiteZoom {
            defaults.set(siteZoom, forKey: Keys.siteZoom)
        }
    }

    /// False in private windows: their zoom changes stay in memory.
    @ObservationIgnored private let remembersSiteZoom: Bool

    nonisolated static var currentShowsSearchSuggestions: Bool {
        UserDefaults.standard.object(forKey: Keys.showsSearchSuggestions) as? Bool ?? true
    }

    static var currentAsksBeforeQuitting: Bool {
        UserDefaults.standard.object(forKey: Keys.asksBeforeQuitting) as? Bool ?? true
    }

    init(remembersSiteZoom: Bool = true) {
        self.remembersSiteZoom = remembersSiteZoom
        searchEngine = SearchEngine.current
        showsSearchSuggestions = Self.currentShowsSearchSuggestions
        let zoom = defaults.double(forKey: Keys.pageZoom)
        pageZoom = zoom > 0 ? zoom : 1
        siteZoom = defaults.dictionary(forKey: Keys.siteZoom) as? [String: Double] ?? [:]
        translationTarget = defaults.string(forKey: Keys.translationTarget) ?? Self.defaultTranslationTarget
        automaticPictureInPicture = defaults.object(forKey: Keys.automaticPictureInPicture) as? Bool ?? true
        asksBeforeQuitting = Self.currentAsksBeforeQuitting
        externalLinks = defaults.string(forKey: Keys.externalLinks).flatMap(ExternalLinkTarget.init(rawValue:)) ?? .miniWindow
    }

    /// The language websites get from a profile without its own list (macOS's first language).
    var systemLanguage: WebsiteLanguage? {
        let list = CFPreferencesCopyAppValue("AppleLanguages" as CFString, kCFPreferencesAnyApplication) as? [String]
        return list?.first.map(WebsiteLanguage.init(code:))
    }
}
