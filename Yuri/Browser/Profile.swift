import SwiftUI
import WebKit
import Observation

enum ProfileTint: String, Codable, CaseIterable {
    // Raw values are persisted; append new cases, never rename existing ones.
    case blue, purple, pink, orange, green, gray
    case red, yellow, mint, teal, indigo, brown
    case coral, lime, sky, lavender, rose, slate

    /// A color this build doesn't know (saved by a newer one) reads as blue rather than
    /// making the whole session unreadable.
    init(from decoder: Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        self = ProfileTint(rawValue: raw) ?? .blue
    }

    var color: Color {
        switch self {
        case .blue: Color(red: 0.30, green: 0.55, blue: 1.00)
        case .purple: Color(red: 0.62, green: 0.42, blue: 1.00)
        case .pink: Color(red: 1.00, green: 0.42, blue: 0.66)
        case .orange: Color(red: 1.00, green: 0.62, blue: 0.25)
        case .green: Color(red: 0.30, green: 0.80, blue: 0.55)
        case .gray: Color(white: 0.6)
        case .red: Color(red: 1.00, green: 0.36, blue: 0.36)
        case .yellow: Color(red: 1.00, green: 0.82, blue: 0.25)
        case .mint: Color(red: 0.40, green: 0.90, blue: 0.80)
        case .teal: Color(red: 0.25, green: 0.70, blue: 0.80)
        case .indigo: Color(red: 0.40, green: 0.40, blue: 0.95)
        case .brown: Color(red: 0.72, green: 0.55, blue: 0.40)
        case .coral: Color(red: 1.00, green: 0.50, blue: 0.42)
        case .lime: Color(red: 0.65, green: 0.85, blue: 0.25)
        case .sky: Color(red: 0.40, green: 0.75, blue: 1.00)
        case .lavender: Color(red: 0.72, green: 0.62, blue: 1.00)
        case .rose: Color(red: 0.85, green: 0.30, blue: 0.45)
        case .slate: Color(red: 0.45, green: 0.52, blue: 0.62)
        }
    }

    /// Display order in the picker: a color wheel rather than declaration order.
    static let pickerOrder: [ProfileTint] = [
        .red, .coral, .orange, .yellow, .lime, .green,
        .mint, .teal, .sky, .blue, .indigo, .lavender,
        .purple, .pink, .rose, .brown, .slate, .gray,
    ]
}

/// A separate browsing identity: its own cookies/logins (website data store),
/// tabs, favorites, bookmarks, history and learned omnibox choices.
@MainActor
@Observable
final class Profile: Identifiable {
    static let symbols = [
        "person.fill", "briefcase.fill", "house.fill", "star.fill", "heart.fill", "sparkles",
        "leaf.fill", "flame.fill", "bolt.fill", "moon.fill", "sun.max.fill", "cloud.fill",
        "book.fill", "graduationcap.fill", "hammer.fill", "paintbrush.fill", "music.note", "camera.fill",
        "gamecontroller.fill", "cart.fill", "airplane", "globe.asia.australia.fill", "pawprint.fill", "cup.and.saucer.fill",
    ]

    let id: UUID
    var name: String
    var symbol: String
    var tint: ProfileTint
    /// How much frosted glass shows: 0 = solid, 1 = full glass (default).
    /// The blur itself is never reduced, so it always stays glass, never plain see-through.
    var glass: Double = 1
    /// How strongly the profile's color dyes the glass: 0 faint … 0.5 default … 1 strong.
    var colorStrength: Double = 0.5
    /// How much the desktop behind the window is blurred: 0 sharp … 1 frosted (the default).
    var blur: Double = 1
    /// Every open tab, including the live tabs of favorites and bookmarks (see `looseTabs`).
    var tabs: [BrowserTab] = []
    /// The tile grid at the top of the sidebar.
    var favorites: [Bookmark] = []
    /// The bookmark tree (folders nest at most two levels).
    var bookmarks: [BookmarkItem] = []
    /// Website languages, most preferred first; empty follows macOS. Applies to pages loaded
    /// from the change on (see WebsiteLanguages).
    var languages: [String] = [] {
        didSet {
            guard languages != oldValue else { return }
            if !oldValue.isEmpty { hadOtherLanguages = true }
            updateLanguages()
        }
    }
    @ObservationIgnored private var hadOtherLanguages = false
    @ObservationIgnored private var languageScript: WKUserScript?
    /// The languages as pages' Accept-Language header.
    @ObservationIgnored let languageRule: LanguageRule

    /// The profile's languages, or the sites shown plain, changed.
    func updateLanguages() {
        updateLanguageScript()
        languageRule.update(languages: languages, cleansUp: hadOtherLanguages)
    }

    /// The one script that gives pages the profile's language: only where WebKit's own
    /// language differs (see WebsiteLanguages.needsPageOverride), and not on sites shown
    /// plain (where Cloudflare's check failed, see ChallengePages). Applies to pages loaded
    /// from now on.
    private func updateLanguageScript() {
        let controller = configuration.userContentController
        if let languageScript {
            // Not public API (WKUserContentControllerPrivate, macOS 10.12+).
            let remove = NSSelectorFromString("_removeUserScript:")
            if controller.responds(to: remove) { controller.perform(remove, with: languageScript) }
        }
        languageScript = nil
        guard WebsiteLanguages.needsPageOverride(languages) else { return }
        let script = WebsiteLanguages.userScript(for: languages, except: ChallengePages.plainHosts(for: id))
        controller.addUserScript(script)
        languageScript = script
    }

    /// Remembered answers to sites asking for the camera, microphone or location
    /// (origin → permission → decision). No entry: the site is asked.
    var sitePermissions: [String: [SitePermission: SitePermissionDecision]] = [:]

    /// Kinds of app links (link schemes) each site may open without asking: origin → schemes.
    var allowedAppLinks: [String: Set<String>] = [:]

    /// Sites whose untrusted certificate the person chose to accept, for this session only.
    @ObservationIgnored var certificateExceptions: Set<String> = []

    /// Recently closed tabs, newest last (⌘⇧T). Kept for this session only.
    @ObservationIgnored var closedTabs: [ClosedTab] = []

    /// The Accept-Language header for this profile's pages; nil leaves WebKit's default.
    var acceptLanguage: String? {
        WebsiteLanguages.acceptLanguageHeader(for: languages)
    }

    /// The first profile keeps the default data store, so existing logins stay where they were.
    @ObservationIgnored let usesDefaultDataStore: Bool
    /// A private window's profile: cookies, storage, history live in memory only and are
    /// gone when the window closes.
    @ObservationIgnored let isEphemeral: Bool
    @ObservationIgnored let configuration: WKWebViewConfiguration
    @ObservationIgnored let history: HistoryStore
    @ObservationIgnored let shortcuts: ShortcutStore

    init(id: UUID = UUID(), name: String, symbol: String, tint: ProfileTint, usesDefaultDataStore: Bool, isEphemeral: Bool = false) {
        self.id = id
        self.name = name
        self.symbol = symbol
        self.tint = tint
        self.usesDefaultDataStore = usesDefaultDataStore
        self.isEphemeral = isEphemeral

        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = isEphemeral ? .nonPersistent()
            : usesDefaultDataStore ? .default() : WKWebsiteDataStore(forIdentifier: id)
        // Without a Safari-like token some sites serve a degraded page.
        configuration.applicationNameForUserAgent = "Version/26.0 Safari/605.1.15"
        configuration.preferences.isElementFullscreenEnabled = true
        // Videos float in their own window; WebKit leaves this off outside Safari (not public API).
        if configuration.preferences.responds(to: NSSelectorFromString("_setAllowsPictureInPictureMediaPlayback:")) {
            configuration.preferences.setValue(true, forKey: "allowsPictureInPictureMediaPlayback")
        }
        // Every window.open reaches Yuri, which blocks the ones nobody clicked for
        // (BrowserTab.allowsPopup) and lists them in the address bar.
        configuration.preferences.javaScriptCanOpenWindowsAutomatically = true
        // WebKit's developer features: without them the Web Inspector never opens and the
        // page menu has no "Inspect Element" (not public API, a WKPreferences key).
        configuration.preferences.setValue(true, forKey: "developerExtrasEnabled")
        // Pages' console messages reach Yuri, for Claude's read_console_messages (not public
        // API; BrowserTab receives them).
        let consoleLogs = NSSelectorFromString("_setShouldSendConsoleLogsToUIProcessForTesting:")
        if configuration.responds(to: consoleLogs) {
            typealias SetEnabled = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(configuration.method(for: consoleLogs), to: SetEnabled.self)(configuration, consoleLogs, true)
        }
        // Remembers what was right-clicked (a link, an image, selected text) for the page menu.
        configuration.userContentController.addUserScript(PageContextMenu.userScript)
        // Screen sharing at the display's own resolution (see ScreenShare).
        configuration.userContentController.addUserScript(ScreenShare.userScript)
        configuration.userContentController.add(ScreenShare.Reports(), contentWorld: .page, name: ScreenShare.handlerName)
        // Pages' own picture-in-picture windows (Meet's call controls; see DocumentPiP).
        DocumentPiP.install(on: configuration)
        // What Cloudflare's challenge reports, to the log (see ChallengePages).
        ChallengePages.install(on: configuration, profileID: id)
        // Claude stays out of a tab while the person signs in there (see SignInGuard).
        SignInGuard.install(on: configuration)
        // Speaker choice for Web Audio (Google Meet's speaker list; see SpeakerSelection).
        configuration.userContentController.addUserScript(SpeakerSelection.userScript)
        SpeakerSelection.allowChoosingWithoutClick(configuration.preferences)
        configuration.userContentController.add(
            PageContextMenu.Messages(), contentWorld: PageContextMenu.world, name: PageContextMenu.handlerName
        )
        self.configuration = configuration
        languageRule = LanguageRule(profileID: id, controller: configuration.userContentController)

        if isEphemeral {
            // In memory only.
            history = HistoryStore(fileURL: nil)
            shortcuts = ShortcutStore(fileURL: nil)
        } else {
            // The default profile keeps the files it had before profiles existed.
            let directory = usesDefaultDataStore ? nil : Self.directory(for: id)
            history = HistoryStore(fileURL: directory?.appending(path: "history.json") ?? HistoryStore.defaultFileURL)
            shortcuts = ShortcutStore(fileURL: directory?.appending(path: "shortcuts.json") ?? ShortcutStore.defaultFileURL)
        }
    }

    /// The digit of its ⌃-number shortcut: ⌃1…⌃8 by position, ⌃9 for the last one.
    static func shortcutDigit(of profile: Profile, in profiles: [Profile]) -> Int? {
        guard let index = profiles.firstIndex(where: { $0 === profile }) else { return nil }
        if index < 8 { return index + 1 }
        return index == profiles.count - 1 ? 9 : nil
    }

    nonisolated static func directory(for id: UUID) -> URL {
        AppPaths.support.appending(path: "Profiles/\(id.uuidString)")
    }

    /// Closes every tab and deletes the profile's cookies, storage and history from disk.
    func destroy() async {
        for tab in tabs { tab.tearDown() }
        tabs = []
        guard !isEphemeral else { return }
        // Cookies, logins and site storage first: removing the store itself fails while
        // it is still in use (it is, by this profile's configuration), and then nothing
        // would be deleted.
        let store = configuration.websiteDataStore
        await store.removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast)
        if usesDefaultDataStore {
            // The first profile keeps its history in the app's own files.
            history.removeEntries(visitedSince: .distantPast)
            shortcuts.removeEntries(usedSince: .distantPast)
        } else {
            do {
                try await WKWebsiteDataStore.remove(forIdentifier: id)
            } catch {
                // Still in use: removed at the next launch (see removeDeletedDataStores).
                Self.deletedDataStores.insert(id.uuidString)
            }
            try? FileManager.default.removeItem(at: Self.directory(for: id))
        }
    }

    /// Stores of deleted profiles that couldn't be removed at the time (only these: a
    /// store is never removed just because no profile is listed for it).
    private static var deletedDataStores: Set<String> {
        get { Set(UserDefaults.standard.stringArray(forKey: "deletedProfileDataStores") ?? []) }
        set { UserDefaults.standard.set(Array(newValue), forKey: "deletedProfileDataStores") }
    }

    /// At launch, before any of their pages exist: finishes removing deleted profiles' stores.
    static func removeDeletedDataStores(keeping profiles: [Profile]) async {
        let used = Set(profiles.map(\.id.uuidString))
        for raw in deletedDataStores {
            guard !used.contains(raw), let id = UUID(uuidString: raw) else {
                deletedDataStores.remove(raw)
                continue
            }
            if (try? await WKWebsiteDataStore.remove(forIdentifier: id)) != nil {
                deletedDataStores.remove(raw)
            }
        }
    }
}
