import SwiftUI
import WebKit
import Observation

/// Single source of truth for a browser window.
/// Every user-facing action goes through here so that future automation
/// (keyboard, command bar, AI agents) can drive the browser the same way.
///
/// The main window's store owns the profiles, their tabs and bookmarks. More windows (⌘N)
/// work like Arc's: each has a store of its own that shares the main one's profiles and
/// tabs (one sidebar everywhere), while choosing its own profile and tab to show.
@MainActor
@Observable
final class BrowserStore {
    /// The main window's store, for another window onto its profiles; nil for the main
    /// window and private windows (which own their profiles).
    @ObservationIgnored let primary: BrowserStore?
    private var ownProfiles: [Profile] = []
    var profiles: [Profile] {
        get { primary?.profiles ?? ownProfiles }
        set {
            if let primary { primary.profiles = newValue } else { ownProfiles = newValue }
        }
    }
    var activeProfileID: UUID
    /// The tab this window shows in each profile (profile id → tab id).
    private var selections: [UUID: UUID] = [:]
    /// Tabs this window showed before, most recent last, per profile (closing goes back).
    @ObservationIgnored private var recentSelections: [UUID: [UUID]] = [:]
    /// Identifies the window; a tab on screen belongs to one window at a time.
    @ObservationIgnored let windowID: UUID
    static let mainWindowID = UUID(uuidString: "0E7A4C52-3C59-4E0B-9E31-6B8D2F1A7C40")!
    /// Other windows' state from the last session, by window id (main window's store only).
    @ObservationIgnored private(set) var savedWindows: [UUID: SavedWindow] = [:]
    var isSidebarVisible = true
    /// Incremented to ask the address field to take focus.
    var addressFocusRequest = 0
    /// The ⌘T palette is open.
    var isCommandBarPresented = false
    /// ⌘Y: the History panel over the page.
    var isHistoryPresented = false
    /// The sidebar item (bookmark or folder) whose name is being edited in place.
    var renamingItemID: UUID?

    /// A private window's store: one memory-only profile, nothing saved, extensions off.
    @ObservationIgnored let isPrivate: Bool
    /// App-wide preferences (Settings, ⌘,).
    @ObservationIgnored let settings: BrowserSettings
    /// The browser window; keyboard shortcuts are routed only for it.
    @ObservationIgnored weak var window: NSWindow?
    /// Opens the Settings window (provided by the SwiftUI scene).
    @ObservationIgnored var openSettings: (() -> Void)?
    /// Closing tabs in this window, for ⌘Z (reopen) and ⇧⌘Z (close again), as in Arc.
    @ObservationIgnored let tabUndo = UndoManager()
    /// When `tabUndo` last changed (YuriWebView compares it with the page's typing).
    @ObservationIgnored var tabUndoChanged = Date.distantPast
    /// What `tabUndo`'s actions are registered with. UndoManager doesn't keep its targets
    /// alive (an action whose target is gone crashes), so they are kept here.
    @ObservationIgnored var tabUndoTargets: [ClosedTabToken] = []
    /// Find in page (⌘F).
    @ObservationIgnored let find = FindController()
    /// A short message shown over the page ("Link copied").
    var toast: String?
    @ObservationIgnored var toastTask: Task<Void, Never>?
    @ObservationIgnored private lazy var pageShortcutBridge = PageShortcutBridge(store: self)

    @ObservationIgnored private let session = SessionStore()
    /// Chrome-style extensions, each profile with its own.
    @ObservationIgnored let extensions: ExtensionManager
    /// Yuri's own WebAuthn client (passkeys via phone or security key), shared by the windows.
    @ObservationIgnored let webAuthn: WebAuthnCoordinator
    @ObservationIgnored private lazy var webAuthnBridge = WebAuthnBridge(coordinator: webAuthn)
    @ObservationIgnored private var saveTask: Task<Void, Never>?

    var activeProfile: Profile {
        profiles.first { $0.id == activeProfileID } ?? profiles[0]
    }

    // The active profile's state, so the rest of the app can stay profile-agnostic.
    var tabs: [BrowserTab] {
        get { activeProfile.tabs }
        set { activeProfile.tabs = newValue }
    }

    var selectedTabID: UUID? {
        get { selections[activeProfileID] }
        set { setSelectedTab(newValue, in: activeProfile) }
    }

    var selectedTab: BrowserTab? { selectedTab(in: activeProfile) }

    // MARK: - This window's tab in each profile

    func selectedTabID(in profile: Profile) -> UUID? {
        selections[profile.id]
    }

    func selectedTab(in profile: Profile) -> BrowserTab? {
        guard let id = selections[profile.id] else { return nil }
        return profile.tabs.first { $0.id == id }
    }

    func setSelectedTab(_ id: UUID?, in profile: Profile) {
        let old = selections[profile.id]
        guard old != id else { return }
        if profile.id == activeProfileID {
            handOffPictureInPicture(
                from: old.flatMap { old in profile.tabs.first { $0.id == old } },
                to: id.flatMap { id in profile.tabs.first { $0.id == id } }
            )
        }
        // Remember what was looked at before, so closing a tab goes back to it.
        if let old {
            var recent = recentSelections[profile.id] ?? []
            recent.removeAll { $0 == old }
            recent.append(old)
            if recent.count > 50 { recent.removeFirst(recent.count - 50) }
            recentSelections[profile.id] = recent
        }
        selections[profile.id] = id
    }

    /// The most recently looked-at tab in this window that is still open, other than `tab`.
    func previouslySelectedTab(in profile: Profile, excluding tab: BrowserTab) -> BrowserTab? {
        for id in (recentSelections[profile.id] ?? []).reversed() where id != tab.id {
            if let previous = profile.tabs.first(where: { $0.id == id }) { return previous }
        }
        return nil
    }

    /// Leaving a tab in a call floats the call's page (CallWindow); leaving one playing a
    /// video floats the video (picture in picture). Coming back puts either back.
    func handOffPictureInPicture(from old: BrowserTab?, to new: BrowserTab?) {
        guard old !== new else { return }
        if let new {
            // A floating call goes back when this window's page area takes it (WebContainer),
            // straight from the call window: taking it out first left the page blank.
            if CallWindow.shared.isShowing(new), WebContainerView.container(in: window) == nil {
                CallWindow.shared.putBack()
            }
            if new.isPictureInPictureActive { new.togglePictureInPicture() }
            // The page's own window opened on leaving it goes when coming back, as in Chrome.
            if DocumentPiPWindow.shared.isShowingAutomatically(new) { DocumentPiPWindow.shared.close() }
        }
        guard settings.automaticPictureInPicture, let old else { return }
        // Only the window showing it: another window with the same tab selected only shows
        // "open in another window", and must not pull the page out of the one showing it.
        guard old.displayWindowID == nil || old.displayWindowID == windowID, windowShowing(old) == nil else { return }
        // Its own picture-in-picture window is already floating.
        guard !DocumentPiPWindow.shared.isShowing(old) else { return }
        let inCall = CallWindow.isInCall(old)
        // A page with its own picture in picture (Meet's) opens it, as Chrome lets it; the
        // whole page floats only if it doesn't.
        if old.hasAutomaticPictureInPicture, inCall || old.isPlayingAudio {
            Task { @MainActor [weak self, weak old] in
                guard let old, await !old.enterAutomaticPictureInPicture() else { return }
                // Still away from the tab.
                guard let self, self.selectedTab !== old || self.window?.isVisible != true,
                      self.windowShowing(old) == nil else { return }
                if CallWindow.isInCall(old) {
                    CallWindow.shared.show(old)
                } else if old.wantsAutomaticPictureInPicture {
                    old.togglePictureInPicture()
                }
            }
        } else if inCall {
            CallWindow.shared.show(old)
        } else if old.wantsAutomaticPictureInPicture {
            old.togglePictureInPicture()
        }
    }

    // MARK: - Windows

    /// Every window onto these profiles: the main window's store and its other windows'.
    var windowStores: [BrowserStore] {
        let root = primary ?? self
        return Self.live.allObjects.filter { $0 === root || $0.primary === root }
    }

    /// The window in front among them (for extensions asking for "the active tab").
    var frontWindowStore: BrowserStore {
        windowStores.first { $0.window?.isKeyWindow == true }
            ?? windowStores.first { $0.window?.isMainWindow == true }
            ?? (primary ?? self)
    }

    /// Another visible window showing `tab` right now, if any.
    func windowShowing(_ tab: BrowserTab) -> BrowserStore? {
        windowStores.first { other in
            other !== self && other.windowID == tab.displayWindowID
                && other.selectedTab === tab && other.window?.isVisible == true
        }
    }

    /// Shows the tab in this window unless another window is showing it.
    func claimDisplay(of tab: BrowserTab) {
        guard tab.displayWindowID != windowID, windowShowing(tab) == nil else { return }
        tab.displayWindowID = windowID
    }

    /// "Show Here": takes the tab over from the window that shows it.
    func showHere(_ tab: BrowserTab) {
        tab.displayWindowID = windowID
    }
    var history: HistoryStore { activeProfile.history }
    var shortcuts: ShortcutStore { activeProfile.shortcuts }

    /// Every open store (the main window's and each private window's), for routing keys.
    private static let live = NSHashTable<BrowserStore>.weakObjects()

    /// Every open window's store (for Claude's tab list).
    static var allStores: [BrowserStore] { live.allObjects }

    /// The store whose window this is.
    static func store(for window: NSWindow?) -> BrowserStore? {
        guard let window else { return nil }
        return live.allObjects.first { $0.window === window }
    }

    /// WebKit reads these from the app's defaults: check spelling as you type (a red
    /// underline), as Safari does. Without them a WebKit app has it off.
    private static func registerWebKitDefaults() {
        UserDefaults.standard.register(defaults: [
            "WebContinuousSpellCheckingEnabled": true,
            "WebGrammarCheckingEnabled": false,
        ])
    }

    /// Every open window's store.
    static var liveStores: [BrowserStore] { live.allObjects }

    init(isPrivate: Bool = false) {
        Self.registerWebKitDefaults()
        self.isPrivate = isPrivate
        primary = nil
        windowID = isPrivate ? UUID() : Self.mainWindowID
        webAuthn = WebAuthnCoordinator()
        settings = BrowserSettings(remembersSiteZoom: !isPrivate)
        extensions = ExtensionManager(isEnabled: !isPrivate)
        if isPrivate {
            let profile = Profile(
                name: "Private", symbol: "eye.slash.fill", tint: .indigo,
                usesDefaultDataStore: false, isEphemeral: true
            )
            ownProfiles = [profile]
            activeProfileID = profile.id
        } else {
            let personal = Profile(name: "Personal", symbol: "person.fill", tint: .blue, usesDefaultDataStore: true)
            ownProfiles = [personal]
            activeProfileID = personal.id
            restore()
        }
        Self.live.add(self)
        // Extensions must be attached before any web view is created.
        extensions.store = self
        find.page = { [weak self] in self?.selectedTab?.loadedWebView }
        for profile in profiles {
            extensions.attach(to: profile)
            webAuthnBridge.install(on: profile.configuration)
            pageShortcutBridge.install(on: profile.configuration)
        }
        extensions.start()
        if !isPrivate {
            let profiles = profiles
            Task { await Profile.removeDeletedDataStores(keeping: profiles) }
        }
        webAuthn.phoneConnector = { coordinator, request in
            try await HybridAuthenticator.connect(coordinator: coordinator, isCreate: request.isCreate)
        }
        webAuthn.securityKeyConnector = { coordinator in
            try await USBSecurityKey.connect(
                coordinator: coordinator,
                userVerification: coordinator.session?.request.userVerification ?? "preferred"
            )
        }
        settings.pageZoomDidChange = { [weak self] _ in
            guard let self else { return }
            for tab in profiles.flatMap(\.tabs) {
                tab.loadedWebView?.pageZoom = settings.zoom(forHost: tab.url?.host())
            }
        }
        prewarmProfiles()
        #if DEBUG
        // Lets the palette be inspected without synthetic key input.
        if UserDefaults.standard.bool(forKey: "YuriDebugCommandBar") {
            isCommandBarPresented = true
        }
        #endif
    }

    /// Another window (⌘N) onto the main window's profiles and tabs. It opens on the main
    /// window's profile with no tab chosen, or as it was left last session.
    init(sharing primary: BrowserStore, windowID: UUID) {
        self.primary = primary
        self.windowID = windowID
        isPrivate = false
        settings = primary.settings
        extensions = primary.extensions
        webAuthn = primary.webAuthn
        activeProfileID = primary.activeProfileID
        if let saved = primary.savedWindows[windowID] {
            if let active = saved.activeProfileID, primary.profiles.contains(where: { $0.id == active }) {
                activeProfileID = active
            }
            for profile in primary.profiles {
                if let id = saved.selections?[profile.id.uuidString], profile.tabs.contains(where: { $0.id == id }) {
                    selections[profile.id] = id
                }
            }
            isSidebarVisible = saved.isSidebarVisible ?? true
        }
        Self.live.add(self)
        find.page = { [weak self] in self?.selectedTab?.loadedWebView }
    }

    // MARK: - Profiles

    func activateProfile(_ id: UUID) {
        guard id != activeProfileID, let next = profiles.first(where: { $0.id == id }) else { return }
        handOffPictureInPicture(from: selectedTab, to: selectedTab(in: next))
        withAnimation(.smooth(duration: 0.18)) { activeProfileID = id }
        extensions.profileFocused(activeProfile)
        dismissCommandBar()
        scheduleSave()
    }

    /// Creates each profile's current web view shortly after launch, so switching
    /// profiles doesn't build a web view (and its WebKit processes) mid-animation.
    private func prewarmProfiles() {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.5))
            guard let self else { return }
            for profile in profiles where profile.id != activeProfileID {
                _ = selectedTab(in: profile)?.webView
            }
        }
    }

    func selectAdjacentProfile(offset: Int) {
        guard let index = profiles.firstIndex(where: { $0.id == activeProfileID }) else { return }
        let next = index + offset
        guard profiles.indices.contains(next) else { return }
        activateProfile(profiles[next].id)
    }

    /// ⌃1–9: the profile at that position in the switcher (⌃9 is always the last one).
    func selectProfile(atPosition position: Int) {
        guard !profiles.isEmpty else { return }
        let index = position == 9 ? profiles.count - 1 : position - 1
        guard profiles.indices.contains(index) else { return }
        activateProfile(profiles[index].id)
    }

    @discardableResult
    func createProfile(name: String, symbol: String, tint: ProfileTint, glass: Double = 1, colorStrength: Double = 0.5) -> Profile {
        let profile = Profile(name: name, symbol: symbol, tint: tint, usesDefaultDataStore: false)
        profile.glass = glass
        profile.colorStrength = colorStrength
        extensions.attach(to: profile)
        webAuthnBridge.install(on: profile.configuration)
        pageShortcutBridge.install(on: profile.configuration)
        profiles.append(profile)
        extensions.profileOpened(profile)
        activateProfile(profile.id)
        scheduleSave()
        return profile
    }

    func deleteProfile(_ profile: Profile) {
        guard profiles.count > 1, let index = profiles.firstIndex(where: { $0 === profile }) else { return }
        for store in windowStores where profile.id == store.activeProfileID {
            store.activateProfile(profiles[index == 0 ? 1 : index - 1].id)
        }
        extensions.profileClosed(profile)
        // Its pages in mini windows go too (they use its cookies).
        for mini in MiniBrowser.all where mini.profile === profile { mini.window?.close() }
        profiles.remove(at: index)
        scheduleSave()
        Task { await profile.destroy() }
    }

    private func profile(of tab: BrowserTab) -> Profile {
        tab.profile ?? activeProfile
    }

    // MARK: - Tabs

    @discardableResult
    func newTab(url: URL? = nil, select: Bool = true, after anchor: BrowserTab? = nil, in target: Profile? = nil,
                link: URLRequest? = nil) -> BrowserTab {
        let profile = target ?? anchor.map(profile(of:)) ?? activeProfile
        let tab = BrowserTab(store: self, profile: profile, url: url, link: link)
        // Opened by Claude's action in a shared tab: shared too (see ClaudeAccess.inherit).
        ClaudeAccess.shared.inherit(from: anchor, to: tab)
        insert(tab, into: profile, after: anchor)
        extensions.tabOpened(tab)
        if select {
            let previous = selectedTab(in: profile)
            setSelectedTab(tab.id, in: profile)
            extensions.tabActivated(tab, previous: previous)
        }
        scheduleSave()
        return tab
    }

    /// Creates a tab for a page-initiated window (window.open, target=_blank).
    func openPopup(configuration: WKWebViewConfiguration, opener: BrowserTab, select: Bool = true) -> WKWebView {
        let profile = profile(of: opener)
        let tab = BrowserTab(store: self, profile: profile, configuration: configuration)
        tab.opener = opener
        ClaudeAccess.shared.inherit(from: opener, to: tab)
        insert(tab, into: profile, after: opener)
        extensions.tabOpened(tab)
        if select {
            setSelectedTab(tab.id, in: profile)
            extensions.tabActivated(tab, previous: opener)
        }
        scheduleSave()
        return tab.webView
    }

    /// A page Yuri itself links to (Help, About): a new tab in the main window.
    func openInMainWindow(_ url: URL) {
        newTab(url: url)
        WindowOpener.showMainWindow(of: self)
    }

    func select(_ tab: BrowserTab) {
        let profile = profile(of: tab)
        let previous = selectedTab(in: profile)
        setSelectedTab(tab.id, in: profile)
        if previous !== tab {
            extensions.tabActivated(tab, previous: previous)
        }
        if profile.id != activeProfileID {
            activateProfile(profile.id)
        }
        scheduleSave()
    }

    /// ⌘1–9, counting open tabs in sidebar order (open favorites and bookmarks first).
    func selectTab(atPosition position: Int) {
        let order = activeProfile.tabsInSidebarOrder(selected: selectedTabID)
        guard !order.isEmpty else { return }
        // ⌘9 always jumps to the last tab, like other browsers.
        let index = position == 9 ? order.count - 1 : position - 1
        guard order.indices.contains(index) else { return }
        select(order[index])
    }

    func selectAdjacentTab(offset: Int) {
        let order = activeProfile.tabsInSidebarOrder(selected: selectedTabID)
        guard let current = selectedTab, let index = order.firstIndex(where: { $0 === current }) else { return }
        let next = (index + offset + order.count) % order.count
        select(order[next])
    }

    /// Closes a tab. A favorite's or bookmark's tab only unloads: the bookmark stays.
    /// Closing the current tab goes back to the tab looked at before it (e.g. the search
    /// page a link was opened from), like other browsers; without one, to its neighbor.
    func close(_ tab: BrowserTab) {
        close(tab, force: false)
    }

    /// `force` skips the page's "Leave this page?" check (it already agreed, or it hung).
    func close(_ tab: BrowserTab, force: Bool) {
        if !force, tab.askBeforeClosing() { return }
        remove(tab, closing: true)
    }

    /// Takes a tab out of the sidebar without closing its page (it moves to a mini window).
    func detach(_ tab: BrowserTab) {
        remove(tab, closing: false)
    }

    private func remove(_ tab: BrowserTab, closing: Bool) {
        let profile = profile(of: tab)
        guard let index = profile.tabs.firstIndex(where: { $0 === tab }) else { return }
        // Every window showing the tab moves on; the next selection follows what the sidebar
        // shows, not the storage order.
        let showing = windowStores.filter { $0.selectedTabID(in: profile) == tab.id }
        let orders = showing.map { profile.tabsInSidebarOrder(selected: $0.selectedTabID(in: profile)) }
        if closing { rememberClosedTab(tab, at: index, in: profile) }
        profile.tabs.remove(at: index)
        if CallWindow.shared.tab === tab { CallWindow.shared.putBack() }
        if closing {
            extensions.tabClosed(tab)
            tab.tearDown()
        }
        tab.displayWindowID = nil
        for (store, order) in zip(showing, orders) {
            let position = order.firstIndex { $0 === tab } ?? 0
            let remaining = order.filter { $0 !== tab }
            let neighbor = store.previouslySelectedTab(in: profile, excluding: tab)
                ?? (remaining.indices.contains(position) ? remaining[position] : remaining.last)
            store.setSelectedTab(neighbor?.id, in: profile)
            if let neighbor, store === self { extensions.tabActivated(neighbor, previous: nil) }
        }
        scheduleSave()
    }

    func closeSelectedTab() {
        if let tab = selectedTab {
            close(tab)
        }
    }

    /// ⌘W: closes the selected tab. A private window or an extra window (⌘N) with no tab left
    /// closes itself; the main window stays open, empty.
    func closeSelectedTabOrWindow() {
        if let tab = selectedTab {
            close(tab)
        } else if isPrivate || primary != nil {
            window?.close()
        }
    }

    func duplicate(_ tab: BrowserTab) {
        newTab(url: tab.url, select: true, after: tab)
    }

    private func insert(_ tab: BrowserTab, into profile: Profile, after anchor: BrowserTab?) {
        if let anchor, let index = profile.tabs.firstIndex(where: { $0 === anchor }) {
            profile.tabs.insert(tab, at: index + 1)
        } else {
            profile.tabs.append(tab)
        }
    }

    // MARK: - Command bar

    func presentCommandBar() {
        withAnimation(.smooth(duration: 0.18)) {
            isHistoryPresented = false
            isCommandBarPresented = true
        }
    }

    func dismissCommandBar() {
        guard isCommandBarPresented else { return }
        withAnimation(.smooth(duration: 0.15)) { isCommandBarPresented = false }
        // Hand the keyboard back to the page.
        DispatchQueue.main.async { [weak self] in
            NSApp.keyWindow?.makeFirstResponder(self?.selectedTab?.loadedWebView)
        }
    }

    // MARK: - Address

    func submitAddress(_ input: String, inNewTab: Bool = false) {
        switch AddressResolver.suggestion(for: input) {
        case .open(let url): navigate(to: url, typed: true, inNewTab: inNewTab)
        case .search(_, let url): navigate(to: url, typed: false, inNewTab: inNewTab)
        case nil: break
        }
    }

    func omniboxEngine() -> OmniboxEngine {
        OmniboxEngine(
            history: history,
            shortcuts: shortcuts,
            openTabs: tabs.map { OpenTabInfo(id: $0.id, title: $0.displayTitle, url: $0.url) },
            currentTabID: selectedTabID
        )
    }

    /// Runs an omnibox choice and learns from it.
    func open(_ suggestion: OmniboxSuggestion, input: String, inNewTab: Bool = false) {
        shortcuts.record(input: input, suggestion: suggestion)
        switch suggestion.kind {
        case .switchTab(let id):
            guard let target = tabs.first(where: { $0.id == id }) else { return }
            // Switching away from an empty new tab: drop it, it was only used to search.
            if let current = selectedTab, current !== target, !current.hasContent {
                close(current)
            }
            select(target)
        case .navigate, .history:
            navigate(to: suggestion.url, typed: true, inNewTab: inNewTab)
        case .search:
            navigate(to: suggestion.url, typed: false, inNewTab: inNewTab)
        }
    }

    /// `typed` marks visits that came from the address bar; they rank higher in completion.
    func navigate(to url: URL, typed: Bool, inNewTab: Bool = false) {
        let reusable = selectedTab.flatMap { tab in inNewTab && tab.hasContent ? nil : tab }
        let tab = reusable ?? newTab(url: url, after: selectedTab)
        tab.load(url, typed: typed)
        scheduleSave()
    }

    func requestAddressFocus() {
        if !isSidebarVisible {
            withAnimation(.smooth(duration: 0.25)) { isSidebarVisible = true }
        }
        addressFocusRequest += 1
    }

    // MARK: - Privacy

    /// Settings → Privacy: removes a profile's history, site data and/or cache from `since` on.
    func clearBrowsingData(in profile: Profile, since: Date, history: Bool, siteData: Bool, cache: Bool) async {
        if history {
            profile.history.removeEntries(visitedSince: since)
            profile.shortcuts.removeEntries(usedSince: since)
            for closed in profile.closedTabs {
                for store in windowStores { store.tabUndo.removeAllActions(withTarget: closed.token) }
            }
            profile.closedTabs = []
        }
        let cacheTypes: Set<String> = [WKWebsiteDataTypeDiskCache, WKWebsiteDataTypeMemoryCache, WKWebsiteDataTypeFetchCache]
        var types = Set<String>()
        if siteData {
            types.formUnion(WKWebsiteDataStore.allWebsiteDataTypes().subtracting(cacheTypes))
            // What WebKit learned about sites (trackers, HTTP/3); see ChallengePages.
            types.formUnion(ChallengePages.trackingDataTypes)
        }
        if cache { types.formUnion(cacheTypes) }
        guard !types.isEmpty else { return }
        await profile.configuration.websiteDataStore.removeData(ofTypes: types, modifiedSince: since)
    }

    // MARK: - Layout

    func toggleSidebar() {
        withAnimation(.smooth(duration: 0.25)) {
            isSidebarVisible.toggle()
        }
        scheduleSave()
    }

    // MARK: - Session

    /// `lazily`: a change that may come every second (a page's title): saved within a few
    /// seconds, without postponing a save already on its way.
    func scheduleSave(lazily: Bool = false) {
        // Another window's changes are saved with the main window's.
        if let primary { return primary.scheduleSave(lazily: lazily) }
        // A private window keeps nothing.
        guard !isPrivate else { return }
        if lazily, saveTask != nil { return }
        saveTask?.cancel()
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: lazily ? .seconds(4) : .milliseconds(400))
            guard !Task.isCancelled else { return }
            self?.saveNow()
        }
    }

    /// `waiting`: the file is written before this returns (quitting).
    func saveNow(waiting: Bool = false) {
        if let primary { return primary.saveNow(waiting: waiting) }
        guard !isPrivate else { return }
        saveTask?.cancel()
        saveTask = nil
        let snapshot = SessionSnapshot(
            profiles: profiles.map { profile in
                SavedProfile(
                    id: profile.id, name: profile.name, symbol: profile.symbol, tint: profile.tint,
                    glass: profile.glass,
                    colorStrength: profile.colorStrength,
                    blur: profile.blur,
                    usesDefaultDataStore: profile.usesDefaultDataStore,
                    tabs: profile.tabs.map {
                        SavedTab(id: $0.id, url: $0.url, title: $0.title, faviconURL: $0.faviconURL, bookmarkID: $0.bookmarkID,
                                 bookmarkLandingURL: $0.bookmarkLandingURL)
                    },
                    selectedTabID: selectedTabID(in: profile),
                    favorites: profile.favorites.map { BookmarkItem.bookmark($0).saved },
                    bookmarks: profile.bookmarks.map(\.saved),
                    languages: profile.languages.isEmpty ? nil : profile.languages,
                    sitePermissions: profile.savedSitePermissions,
                    appLinks: profile.allowedAppLinks.isEmpty ? nil : profile.allowedAppLinks.mapValues { $0.sorted() }
                )
            },
            activeProfileID: activeProfileID,
            isSidebarVisible: isSidebarVisible,
            windows: windowStores.filter { $0 !== self && $0.window != nil }.map(\.savedWindow)
        )
        session.save(snapshot, waiting: waiting)
        // History and shortcuts save themselves a second after a change; only what is still
        // waiting is written here (quitting).
        for profile in profiles {
            profile.history.flushPendingSave()
            profile.shortcuts.flushPendingSave()
        }
    }

    /// This window's state, for the next session.
    private var savedWindow: SavedWindow {
        SavedWindow(
            id: windowID, activeProfileID: activeProfileID,
            selections: Dictionary(uniqueKeysWithValues: selections.map { ($0.key.uuidString, $0.value) }),
            isSidebarVisible: isSidebarVisible
        )
    }

    /// The other windows open when Yuri last quit (reopened by the main window at launch).
    var windowsToReopen: [UUID] {
        Array(savedWindows.keys)
    }

    private func restore() {
        guard let snapshot = session.load() else { return }
        isSidebarVisible = snapshot.isSidebarVisible ?? true
        for window in snapshot.windows ?? [] { savedWindows[window.id] = window }

        if let saved = snapshot.profiles, !saved.isEmpty {
            ownProfiles = saved.map { savedProfile in
                let profile = Profile(
                    id: savedProfile.id, name: savedProfile.name, symbol: savedProfile.symbol,
                    tint: savedProfile.tint, usesDefaultDataStore: savedProfile.usesDefaultDataStore
                )
                profile.glass = savedProfile.glass ?? min(1, (savedProfile.transparency ?? 0.5) * 2)
                profile.colorStrength = savedProfile.colorStrength ?? 0.5
                profile.blur = savedProfile.blur ?? 1
                profile.favorites = BookmarkItem.restore(savedProfile.favorites ?? []).compactMap(\.bookmark)
                profile.bookmarks = BookmarkItem.restore(savedProfile.bookmarks ?? [])
                profile.languages = savedProfile.languages ?? []
                profile.restoreSitePermissions(savedProfile.sitePermissions)
                profile.allowedAppLinks = (savedProfile.appLinks ?? [:]).mapValues(Set.init)
                restoreTabs(savedProfile.tabs, selected: savedProfile.selectedTabID, into: profile)
                return profile
            }
            if let active = snapshot.activeProfileID, profiles.contains(where: { $0.id == active }) {
                activeProfileID = active
            } else {
                activeProfileID = profiles[0].id
            }
        } else if let legacyTabs = snapshot.tabs {
            // Migrate the single pre-profile tab list into "Personal".
            restoreTabs(legacyTabs, selected: snapshot.selectedTabID, into: profiles[0])
        }

        // First run with history: seed it from the open tabs so completion works right away.
        for profile in profiles where profile.history.entries.isEmpty && !profile.history.hasSavedFile {
            for tab in profile.tabs {
                profile.history.record(url: tab.url, title: tab.title)
            }
        }
    }

    private func restoreTabs(_ saved: [SavedTab], selected: UUID?, into profile: Profile) {
        let bookmarkIDs = Set(profile.allBookmarks.map(\.id))
        var claimed = Set<UUID>()
        // Empty tabs are not restored: ⌘T no longer creates them.
        profile.tabs = saved.filter { $0.url != nil }.compactMap { savedTab in
            // A bookmark's tab is restored only while the bookmark (and no other tab for it) exists.
            if let bookmarkID = savedTab.bookmarkID {
                guard bookmarkIDs.contains(bookmarkID), claimed.insert(bookmarkID).inserted else { return nil }
            }
            let tab = BrowserTab(
                store: self, profile: profile, id: savedTab.id, url: savedTab.url,
                title: savedTab.title, faviconURL: savedTab.faviconURL
            )
            tab.bookmarkID = savedTab.bookmarkID
            tab.bookmarkLandingURL = savedTab.bookmarkLandingURL
            return tab
        }
        selections[profile.id] = profile.tabs.contains { $0.id == selected }
            ? selected
            : (profile.looseTabs.last ?? profile.tabs.last)?.id
    }
}
