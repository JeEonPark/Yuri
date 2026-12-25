import AppKit
import WebKit
import Observation
import CryptoKit

/// One installed extension as the UI sees it.
struct InstalledExtension: Identifiable {
    let id: String
    let context: WKWebExtensionContext
    var isEnabled: Bool

    var name: String { context.webExtension.displayName ?? id }
    var version: String { context.webExtension.displayVersion ?? "" }
    var icon: NSImage? { context.webExtension.icon(for: CGSize(width: 32, height: 32)) }
}

/// Chrome-style web extensions, per profile (as in Chrome): each profile has its own
/// extensions, their settings and their storage. This routes browser events to the
/// right profile's `ProfileExtensions`.
@MainActor
@Observable
final class ExtensionManager {
    /// False for private windows: extensions don't run there (as in Chrome).
    let isEnabled: Bool
    @ObservationIgnored weak var store: BrowserStore?
    private(set) var byProfile: [UUID: ProfileExtensions] = [:]

    static let root = AppPaths.support.appending(path: "Extensions")

    init(isEnabled: Bool = true) {
        self.isEnabled = isEnabled
    }

    func extensions(of profile: Profile) -> ProfileExtensions? {
        byProfile[profile.id]
    }

    /// The active profile's extensions (what the address bar shows).
    var active: ProfileExtensions? {
        store.flatMap { byProfile[$0.activeProfileID] }
    }

    // MARK: - Startup

    /// Gives a profile its own extension controller. Call before any of its web views is created.
    func attach(to profile: Profile) {
        guard isEnabled, byProfile[profile.id] == nil else { return }
        let extensions = ProfileExtensions(profile: profile, store: store)
        byProfile[profile.id] = extensions
        profile.configuration.webExtensionController = extensions.controller
    }

    /// Tells WebKit about existing tabs, then loads each profile's extensions.
    func start() {
        guard isEnabled, let store else { return }
        Self.migrateSharedInstall(to: store.profiles)
        for profile in store.profiles { byProfile[profile.id]?.start() }
    }

    func profileOpened(_ profile: Profile) {
        byProfile[profile.id]?.start()
    }

    /// The profile was deleted: its extensions and their files go with it.
    func profileClosed(_ profile: Profile) {
        byProfile.removeValue(forKey: profile.id)?.close(deletingFiles: true)
    }

    func profileFocused(_ profile: Profile) {}

    // MARK: - Browser events → the tab's profile

    func window(for profile: Profile) -> ProfileExtensionWindow? {
        byProfile[profile.id]?.window
    }

    private func controller(of tab: BrowserTab) -> WKWebExtensionController? {
        tab.profile.flatMap { byProfile[$0.id]?.controller }
    }

    /// Once per tab (a mini window's tab is opened when the window opens, not again when
    /// ⌘O moves it into the main window).
    func tabOpened(_ tab: BrowserTab) {
        guard !tab.isOpenForExtensions else { return }
        tab.isOpenForExtensions = true
        controller(of: tab)?.didOpenTab(tab)
    }

    func tabClosed(_ tab: BrowserTab) {
        guard tab.isOpenForExtensions else { return }
        tab.isOpenForExtensions = false
        controller(of: tab)?.didCloseTab(tab, windowIsClosing: false)
    }

    func tabActivated(_ tab: BrowserTab, previous: BrowserTab?) {
        // Each profile is its own browser: a tab from another profile isn't "previous" here.
        let previous = previous?.profile === tab.profile ? previous : nil
        controller(of: tab)?.didActivateTab(tab, previousActiveTab: previous)
    }

    func tabChanged(_ tab: BrowserTab, _ properties: WKWebExtension.TabChangedProperties) {
        controller(of: tab)?.didChangeTabProperties(properties, for: tab)
    }

    // MARK: - Migration

    /// Before extensions were per profile, they lived in Extensions/<id>/ with one list
    /// (Extensions/extensions.json) for every profile. Each profile gets its own copy.
    private static func migrateSharedInstall(to profiles: [Profile]) {
        let fileManager = FileManager.default
        let legacyList = root.appending(path: "extensions.json")
        guard let data = try? Data(contentsOf: legacyList),
              let records = try? JSONDecoder().decode([ProfileExtensions.Record].self, from: data) else { return }
        for profile in profiles {
            let directory = ProfileExtensions.directory(for: profile.id)
            try? fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            for record in records {
                let source = root.appending(path: record.id)
                let destination = directory.appending(path: record.id)
                if !fileManager.fileExists(atPath: destination.path) {
                    try? fileManager.copyItem(at: source, to: destination)
                }
            }
            try? data.write(to: directory.appending(path: "extensions.json"), options: .atomic)
        }
        for record in records {
            try? fileManager.removeItem(at: root.appending(path: record.id))
        }
        try? fileManager.removeItem(at: legacyList)
    }
}

/// One profile's extensions, run through WebKit's WKWebExtension API with a controller of
/// their own. To them, the profile is a browser window holding its tabs.
/// Installed extensions live in ~/Library/Application Support/Yuri/Extensions/<profile id>/<id>/.
@MainActor
@Observable
final class ProfileExtensions: NSObject {
    private(set) var installed: [InstalledExtension] = []
    private(set) var isInstalling = false
    var lastError: String?
    /// Bumped when an extension's action (icon, badge, enabled state) changes.
    private(set) var actionRevision = 0

    @ObservationIgnored let controller: WKWebExtensionController
    @ObservationIgnored let window: ProfileExtensionWindow
    @ObservationIgnored private(set) weak var profile: Profile?
    @ObservationIgnored weak var store: BrowserStore?
    /// Toolbar buttons that action popups anchor to, by extension id (one per window).
    @ObservationIgnored private var popupAnchors: [String: NSHashTable<NSView>] = [:]
    /// Running native messaging hosts, by the port (or one-shot request) they serve.
    @ObservationIgnored private var nativeHosts: [ObjectIdentifier: RunningHost] = [:]

    private struct RunningHost {
        let host: NativeMessagingHost
        /// The extension it serves (its hosts stop when it is turned off or removed).
        let extensionID: String
        let port: WKWebExtension.MessagePort?
    }
    @ObservationIgnored private var isStarted = false
    /// The latest on/off choice per extension (a slow "on" mustn't undo a later "off").
    @ObservationIgnored private var wantedEnabled: [String: Bool] = [:]
    /// Invisible pages keeping extension backgrounds running, by extension id.
    @ObservationIgnored private var keepAlivePages: [String: WKWebView] = [:]
    /// When each held background is let go again, by extension id.
    @ObservationIgnored private var keepAliveReleases: [String: DispatchWorkItem] = [:]
    @ObservationIgnored private let directory: URL
    /// Sites where an ad blocker is off (see ExtensionAllowRules).
    @ObservationIgnored let allowRules: ExtensionAllowRules

    struct Record: Codable {
        var id: String
        var isEnabled: Bool
        var webStoreID: String?
    }

    static func directory(for profileID: UUID) -> URL {
        ExtensionManager.root.appending(path: profileID.uuidString)
    }

    private var registryURL: URL { directory.appending(path: "extensions.json") }

    /// The controller from before extensions were per profile; the first profile keeps it,
    /// so its extensions keep their storage (settings, sign-ins).
    private static let legacyControllerID = UUID(uuidString: "6A1D2B38-4E1B-4C55-9B8E-0E2A9C7F5D11")!

    init(profile: Profile, store: BrowserStore?) {
        self.profile = profile
        self.store = store
        directory = Self.directory(for: profile.id)
        allowRules = ExtensionAllowRules(directory: directory)
        window = ProfileExtensionWindow(profile: profile, store: store)
        let configuration = WKWebExtensionController.Configuration(
            identifier: profile.usesDefaultDataStore ? Self.legacyControllerID : profile.id
        )
        // Without this WebKit gives extensions the default (first profile's) cookies and
        // sign-ins, whatever profile they are installed in.
        configuration.defaultWebsiteDataStore = profile.configuration.websiteDataStore
        controller = WKWebExtensionController(configuration: configuration)
        super.init()
        controller.delegate = self
    }

    var profileName: String { profile?.name ?? "" }

    // MARK: - Startup

    /// Tells WebKit about the profile's window and tabs, then loads its extensions.
    func start() {
        guard !isStarted, let profile else { return }
        isStarted = true
        controller.didOpenWindow(window)
        for tab in profile.tabs where !tab.isOpenForExtensions {
            tab.isOpenForExtensions = true
            controller.didOpenTab(tab)
        }
        controller.didFocusWindow(window)
        Task { await loadInstalled() }
    }

    func close(deletingFiles: Bool) {
        keepAlivePages = [:]
        for id in Set(nativeHosts.values.map(\.extensionID)) { stopHosts(of: id) }
        if deletingFiles {
            // The extensions' own storage (settings, sign-in tokens) goes with the profile.
            let controller = controller
            let types = WKWebExtensionController.allExtensionDataTypes
            controller.fetchDataRecords(ofTypes: types) { records in
                controller.removeData(ofTypes: types, from: records) {}
            }
        }
        for entry in installed where entry.context.isLoaded {
            try? controller.unload(entry.context)
        }
        installed = []
        if let profile {
            for tab in profile.tabs { controller.didCloseTab(tab, windowIsClosing: true) }
        }
        controller.didCloseWindow(window)
        if deletingFiles { try? FileManager.default.removeItem(at: directory) }
    }

    private func loadInstalled() async {
        for record in loadRecords() {
            do {
                if record.isEnabled {
                    try await load(id: record.id, enabled: true)
                } else {
                    try await listDisabled(id: record.id)
                }
            } catch {
                NSLog("Yuri: failed to load extension \(record.id): \(error)")
            }
        }
    }

    /// Listed (to turn back on or remove), not running.
    private func listDisabled(id: String) async throws {
        let webExtension = try await WKWebExtension(resourceBaseURL: directory.appending(path: id))
        let context = WKWebExtensionContext(for: webExtension)
        context.uniqueIdentifier = id
        let entry = InstalledExtension(id: id, context: context, isEnabled: false)
        if let index = installed.firstIndex(where: { $0.id == id }) { installed[index] = entry } else { installed.append(entry) }
    }

    // MARK: - Install / remove

    /// Installs from a Chrome Web Store link or extension ID.
    func installFromWebStore(_ input: String) async {
        guard let webStoreID = CRXInstaller.extensionID(from: input) else {
            lastError = CRXInstaller.InstallError.invalidInput.localizedDescription
            return
        }
        isInstalling = true
        lastError = nil
        defer { isInstalling = false }
        // Downloaded next to the installed copy first: a failed download (offline, a bad
        // file) leaves the installed extension as it was.
        let download = directory.appending(path: ".download-\(webStoreID)-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: download) }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await CRXInstaller.install(id: webStoreID, into: download)
            // Checks it reads as an extension before replacing anything.
            let webExtension = try await WKWebExtension(resourceBaseURL: download)
            // Everything its manifest asks for is granted when it loads: the person sees it first.
            guard askUser("Add “\(Self.shortName(webExtension))” to Yuri?", detail: "It will be able to:",
                          permissions: webExtension.requestedPermissions, sites: webExtension.allRequestedMatchPatterns.map(\.description),
                          allow: "Add", deny: "Cancel") else { return }
            let previous = installed.first { $0.id == webStoreID }
            let isEnabled = previous?.isEnabled ?? true
            let destination = directory.appending(path: webStoreID)
            // The installed copy is set aside, not deleted, until the new one has loaded.
            let setAside = directory.appending(path: ".previous-\(webStoreID)-\(UUID().uuidString)")
            if let previous {
                keepAlivePages[webStoreID] = nil
                stopHosts(of: webStoreID)
                if previous.context.isLoaded { try? controller.unload(previous.context) }
                installed.removeAll { $0.id == webStoreID }
            }
            let hadCopy = FileManager.default.fileExists(atPath: destination.path)
            if hadCopy { try FileManager.default.moveItem(at: destination, to: setAside) }
            do {
                try FileManager.default.moveItem(at: download, to: destination)
                if isEnabled {
                    try await load(id: webStoreID, enabled: true)
                } else {
                    try await listDisabled(id: webStoreID)
                }
            } catch {
                // Back to the copy that worked.
                try? FileManager.default.removeItem(at: destination)
                if hadCopy {
                    try? FileManager.default.moveItem(at: setAside, to: destination)
                    if isEnabled { try? await load(id: webStoreID, enabled: true) } else { try? await listDisabled(id: webStoreID) }
                }
                throw error
            }
            try? FileManager.default.removeItem(at: setAside)
            saveRecord(Record(id: webStoreID, isEnabled: isEnabled, webStoreID: webStoreID))
        } catch {
            lastError = error.localizedDescription
        }
    }

    /// Installs an unpacked extension folder (copied, so the original can move).
    func installFromFolder(_ folder: URL) async {
        let id = "local-" + UUID().uuidString.lowercased()
        isInstalling = true
        lastError = nil
        defer { isInstalling = false }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: folder, to: directory.appending(path: id))
            try await load(id: id, enabled: true)
            saveRecord(Record(id: id, isEnabled: true, webStoreID: nil))
        } catch {
            try? FileManager.default.removeItem(at: directory.appending(path: id))
            lastError = error.localizedDescription
        }
    }

    func setEnabled(_ enabled: Bool, id: String) async {
        wantedEnabled[id] = enabled
        do {
            if enabled {
                try await load(id: id, enabled: true)
                // Turned off again while it was loading: the later choice stands.
                if wantedEnabled[id] == false { return await setEnabled(false, id: id) }
            } else if let index = installed.firstIndex(where: { $0.id == id }) {
                keepAlivePages[id] = nil
                stopHosts(of: id)
                if installed[index].context.isLoaded {
                    try controller.unload(installed[index].context)
                }
                installed[index].isEnabled = false
            }
            var records = loadRecords()
            if let index = records.firstIndex(where: { $0.id == id }) {
                records[index].isEnabled = enabled
                saveRecords(records)
            }
        } catch {
            lastError = error.localizedDescription
        }
    }

    func remove(id: String) throws {
        if let entry = installed.first(where: { $0.id == id }), entry.context.isLoaded {
            try controller.unload(entry.context)
        }
        installed.removeAll { $0.id == id }
        popupAnchors[id] = nil
        keepAlivePages[id] = nil
        stopHosts(of: id)
        allowRules.forget(id)
        try? FileManager.default.removeItem(at: directory.appending(path: id))
        saveRecords(loadRecords().filter { $0.id != id })
    }

    private func load(id: String, enabled: Bool) async throws {
        let folder = directory.appending(path: id)
        ExtensionCompatibility.prepare(folder)
        let webExtension = try await WKWebExtension(resourceBaseURL: folder)
        let context = WKWebExtensionContext(for: webExtension)
        // A stable identifier keeps the extension's storage between launches.
        context.uniqueIdentifier = id
        context.isInspectable = true
        // The same address every time (WebKit makes a new one up otherwise): an extension's
        // page left open in a tab opens again after a relaunch.
        if let base = URL(string: "webkit-extension://\(stableHost(for: id))/") { context.baseURL = base }
        grantRequestedPermissions(to: context)
        allowRules.extensionStarts(id)
        try controller.load(context)
        // Started once (its startup work, its blocking rules); after that WebKit stops an
        // idle background and starts it for the next event, as Chrome does. Kept running for
        // good, the ad blockers' backgrounds held about a quarter of a gigabyte each.
        if webExtension.hasBackgroundContent {
            context.loadBackgroundContent { error in
                if let error { NSLog("Yuri: background content for \(id) failed: \(error)") }
            }
        }

        let entry = InstalledExtension(id: id, context: context, isEnabled: enabled)
        if let index = installed.firstIndex(where: { $0.id == id }) {
            installed[index] = entry
        } else {
            installed.append(entry)
        }
        // Its pages in tabs that were waiting for it (opened before it had started).
        for tab in profile?.tabs ?? [] { tab.extensionStarted(at: context.baseURL) }
    }

    private func stableHost(for id: String) -> String {
        let digest = Array(SHA256.hash(data: Data("\(profile?.id.uuidString ?? "")|\(id)".utf8)))
        return digest.withUnsafeBytes { UUID(uuid: $0.loadUnaligned(as: uuid_t.self)) }.uuidString.lowercased()
    }

    /// The running extension a page belongs to.
    func context(forPage url: URL) -> WKWebExtensionContext? {
        guard url.scheme == "webkit-extension" else { return nil }
        return installed.first { $0.context.isLoaded && $0.context.baseURL.host() == url.host() }?.context
    }

    /// How long a background stays up after its toolbar button was used.
    private static let keepAliveAfterUse: TimeInterval = 3 * 60

    /// Holds the extension's background open for a while (see
    /// ExtensionCompatibility.keepAlivePage): an invisible extension page, let go again
    /// `keepAliveAfterUse` after the last use.
    private func keepAlive(_ context: WKWebExtensionContext, id: String) {
        if keepAlivePages[id] == nil, let configuration = context.webViewConfiguration {
            let page = WKWebView(frame: .zero, configuration: configuration)
            page.load(URLRequest(url: context.baseURL.appending(path: ExtensionCompatibility.keepAlivePage)))
            keepAlivePages[id] = page
        }
        keepAliveReleases[id]?.cancel()
        let release = DispatchWorkItem { [weak self] in
            self?.keepAlivePages[id] = nil
            self?.keepAliveReleases[id] = nil
        }
        keepAliveReleases[id] = release
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keepAliveAfterUse, execute: release)
    }

    /// The user chose to install the extension, so what its manifest asks for is granted,
    /// as Chrome does at install time. Optional permissions are still prompted for at runtime.
    private func grantRequestedPermissions(to context: WKWebExtensionContext) {
        let webExtension = context.webExtension
        for permission in webExtension.requestedPermissions {
            context.setPermissionStatus(.grantedExplicitly, for: permission)
        }
        for pattern in webExtension.allRequestedMatchPatterns {
            context.setPermissionStatus(.grantedExplicitly, for: pattern)
        }
        for pattern in Self.closedToExtensions {
            context.setPermissionStatus(.deniedExplicitly, for: pattern)
        }
        if let pattern = Self.extensionPages { context.setPermissionStatus(.deniedExplicitly, for: pattern) }
        // Sites where Cloudflare's check failed with Yuri's changes on (see ChallengePages).
        if let profile {
            for pattern in ChallengePages.plainPatterns(for: profile.id) {
                context.setPermissionStatus(.deniedExplicitly, for: pattern)
            }
        }
    }

    /// Pages no extension may run scripts in, whatever it was granted. Cloudflare's "verify
    /// you are human" frame failed every time with ad blockers installed (AdBlock puts its
    /// scripts into the page's own world in every frame) and passed without them.
    static let closedToExtensions: [WKWebExtension.MatchPattern] = [
        "*://challenges.cloudflare.com/*",
    ].compactMap { try? WKWebExtension.MatchPattern(string: $0) }

    /// Every extension's own pages (a password manager's list in a page, its popup in a tab).
    /// "Every website" covers them in WebKit, so one extension could run scripts in another's
    /// pages with all of that one's access. An extension's own pages stay open to itself.
    static let extensionPages: WKWebExtension.MatchPattern? = {
        WKWebExtension.MatchPattern.registerCustomURLScheme("webkit-extension")
        return try? WKWebExtension.MatchPattern(string: "webkit-extension://*/*")
    }()

    // MARK: - Records

    private func loadRecords() -> [Record] {
        guard let data = try? Data(contentsOf: registryURL) else { return [] }
        return (try? JSONDecoder().decode([Record].self, from: data)) ?? []
    }

    private func saveRecord(_ record: Record) {
        var records = loadRecords().filter { $0.id != record.id }
        records.append(record)
        saveRecords(records)
    }

    private func saveRecords(_ records: [Record]) {
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try JSONEncoder().encode(records).write(to: registryURL, options: .atomic)
        } catch {
            NSLog("Yuri: failed to save extensions: \(error)")
        }
    }

    // MARK: - Actions

    /// `tab`: the tab of the window whose toolbar asks (else the window in front's).
    func action(for entry: InstalledExtension, tab: BrowserTab? = nil) -> WKWebExtension.Action? {
        guard entry.context.isLoaded else { return nil }
        return entry.context.action(for: tab ?? activeTab)
    }

    /// Toolbar click: runs the extension's action, which may present its popup. A sleeping
    /// background is woken first and the popup opens once it runs: started by the popup's
    /// own request, it came up slower than the popup waited ("Oops, the menu had trouble
    /// loading" in AdBlock). It then stays up a while for the next clicks.
    func performAction(for entry: InstalledExtension, tab: BrowserTab? = nil) {
        let context = entry.context
        let target = tab ?? activeTab
        let webExtension = context.webExtension
        guard webExtension.hasBackgroundContent, !webExtension.hasPersistentBackgroundContent else {
            context.performAction(for: target)
            return
        }
        keepAlive(context, id: entry.id)
        context.loadBackgroundContent { [weak context, weak target] _ in
            DispatchQueue.main.async { context?.performAction(for: target) }
        }
    }

    /// The profile's tab in the window in front (what "the active tab" means to extensions).
    var activeTab: BrowserTab? {
        guard let profile else { return nil }
        return store?.frontWindowStore.selectedTab(in: profile)
    }

    /// Opens a page (an extension's options) as a tab of this profile.
    func openTab(_ url: URL, select: Bool = true) -> BrowserTab? {
        guard let main = store, let profile else { return nil }
        // The window in front (a ⌘N window may be on this profile while the main one isn't).
        let store = main.frontWindowStore
        let tab = store.newTab(url: url, select: select, after: store.selectedTab(in: profile), in: profile)
        if select, profile.id != store.activeProfileID {
            store.activateProfile(profile.id)
        }
        return tab
    }

    // MARK: - Popup anchors

    /// The toolbar button of an extension in a window (each window has its own).
    func registerPopupAnchor(_ view: NSView, for id: String) {
        let anchors = popupAnchors[id] ?? .weakObjects()
        anchors.add(view)
        popupAnchors[id] = anchors
    }

    /// The button in the window being used, else any still on screen.
    private func popupAnchor(for id: String) -> NSView? {
        let views = popupAnchors[id]?.allObjects.filter { $0.window != nil } ?? []
        return views.first { $0.window?.isKeyWindow == true } ?? views.first
    }

    // MARK: - Native hosts

    /// Stops an extension's companion app connections (it was turned off or removed).
    private func stopHosts(of extensionID: String) {
        for (key, running) in nativeHosts where running.extensionID == extensionID {
            nativeHosts[key] = nil
            running.host.stop()
            running.port?.messageHandler = nil
            running.port?.disconnectHandler = nil
            running.port?.disconnect()
        }
    }
}

// MARK: - WKWebExtensionControllerDelegate

extension ProfileExtensions: WKWebExtensionControllerDelegate {
    func webExtensionController(
        _ controller: WKWebExtensionController,
        openWindowsFor extensionContext: WKWebExtensionContext
    ) -> [any WKWebExtensionWindow] {
        [window]
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        focusedWindowFor extensionContext: WKWebExtensionContext
    ) -> (any WKWebExtensionWindow)? {
        window
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openNewTabUsing configuration: WKWebExtension.TabConfiguration,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionTab)?, (any Error)?) -> Void
    ) {
        guard let url = configuration.url else {
            return completionHandler(openTab(URL(string: "about:blank")!, select: configuration.shouldBeActive), nil)
        }
        completionHandler(openTab(url, select: configuration.shouldBeActive), nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openNewWindowUsing configuration: WKWebExtension.WindowConfiguration,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any WKWebExtensionWindow)?, (any Error)?) -> Void
    ) {
        // The profile is one window; a "new window" becomes new tabs in it.
        for url in configuration.tabURLs {
            _ = openTab(url)
        }
        completionHandler(window, nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        openOptionsPageFor extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        if let url = extensionContext.optionsPageURL {
            _ = openTab(url)
        }
        completionHandler(nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissions permissions: Set<WKWebExtension.Permission>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.Permission>, Date?) -> Void
    ) {
        let allowed = askUser(extensionContext, permissions: permissions)
        completionHandler(allowed ? permissions : [], nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionToAccess urls: Set<URL>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<URL>, Date?) -> Void
    ) {
        let allowed = askUser(extensionContext, sites: urls.map { $0.host() ?? $0.absoluteString })
        completionHandler(allowed ? urls : [], nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        promptForPermissionMatchPatterns matchPatterns: Set<WKWebExtension.MatchPattern>,
        in tab: (any WKWebExtensionTab)?,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping (Set<WKWebExtension.MatchPattern>, Date?) -> Void
    ) {
        let allowed = askUser(extensionContext, sites: matchPatterns.map(\.description))
        completionHandler(allowed ? matchPatterns : [], nil)
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        didUpdate action: WKWebExtension.Action,
        forExtensionContext context: WKWebExtensionContext
    ) {
        actionRevision += 1
    }

    func webExtensionController(
        _ controller: WKWebExtensionController,
        presentActionPopup action: WKWebExtension.Action,
        for context: WKWebExtensionContext,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        guard let popover = action.popupPopover else { return completionHandler(nil) }
        let anchor = popupAnchor(for: context.uniqueIdentifier)
            ?? NSApp.keyWindow?.contentView
        guard let anchor else { return completionHandler(nil) }
        popover.behavior = .transient
        popover.show(relativeTo: anchor.bounds, of: anchor, preferredEdge: .minY)
        completionHandler(nil)
    }

    // MARK: Native messaging

    /// runtime.connectNative(): a long-lived connection to a companion app's host.
    func webExtensionController(
        _ controller: WKWebExtensionController,
        connectUsing port: WKWebExtension.MessagePort,
        for extensionContext: WKWebExtensionContext,
        completionHandler: @escaping ((any Error)?) -> Void
    ) {
        let key = ObjectIdentifier(port)
        do {
            let host = try launchHost(port.applicationIdentifier, for: extensionContext)
            nativeHosts[key] = RunningHost(host: host, extensionID: extensionContext.uniqueIdentifier, port: port)
            // Weak both ways: the port and the host must not keep each other alive.
            port.messageHandler = { [weak host] message, _ in host?.send(message) }
            port.disconnectHandler = { [weak self, weak host] _ in
                host?.stop()
                self?.nativeHosts[key] = nil
            }
            host.start(
                onMessage: { [weak port] message in port?.sendMessage(message, completionHandler: nil) },
                onExit: { [weak self, weak port] in
                    port?.disconnect()
                    self?.nativeHosts[key] = nil
                }
            )
            completionHandler(nil)
        } catch {
            NSLog("Yuri: native messaging connect failed: \(error.localizedDescription)")
            completionHandler(error)
        }
    }

    /// runtime.sendNativeMessage(): one request, one reply, then the host is stopped.
    func webExtensionController(
        _ controller: WKWebExtensionController,
        sendMessage message: Any,
        toApplicationWithIdentifier applicationIdentifier: String?,
        for extensionContext: WKWebExtensionContext,
        replyHandler: @escaping (Any?, (any Error)?) -> Void
    ) {
        if applicationIdentifier == ExtensionAllowRules.applicationID {
            return replyHandler(allowRules.handle(message, from: extensionContext.uniqueIdentifier), nil)
        }
        do {
            let host = try launchHost(applicationIdentifier, for: extensionContext)
            let key = ObjectIdentifier(host)
            nativeHosts[key] = RunningHost(host: host, extensionID: extensionContext.uniqueIdentifier, port: nil)
            var replied = false
            let finish: (Any?, (any Error)?) -> Void = { [weak self, weak host] reply, error in
                guard !replied else { return }
                replied = true
                host?.stop()
                self?.nativeHosts[key] = nil
                replyHandler(reply, error)
            }
            host.start(onMessage: { finish($0, nil) }, onExit: { finish(nil, nil) })
            host.send(message)
            Task { @MainActor in
                try? await Task.sleep(for: .seconds(10))
                finish(nil, NativeMessaging.NativeError.launchFailed("timed out"))
            }
        } catch {
            replyHandler(nil, error)
        }
    }

    private func launchHost(_ name: String?, for context: WKWebExtensionContext) throws -> NativeMessagingHost {
        // Yuri gave it this permission only to talk to Yuri.
        guard let name, context.webExtension.manifest[ExtensionCompatibility.addedMessagingKey] == nil else {
            throw NativeMessaging.NativeError.hostNotFound(name ?? "(none)")
        }
        let origin = NativeMessaging.origin(for: context)
        let manifest = try NativeMessaging.manifest(named: name, origin: origin)
        return try NativeMessagingHost(manifest: manifest, origin: origin)
    }

    /// A plain confirmation for permissions an extension asks for while running.
    private func askUser(_ context: WKWebExtensionContext, permissions: Set<WKWebExtension.Permission> = [], sites: [String] = []) -> Bool {
        askUser("“\(Self.shortName(context.webExtension))” wants more access", detail: nil,
                permissions: permissions, sites: sites, allow: "Allow", deny: "Don’t Allow")
    }

    /// Lists what an extension gets, and asks. Nothing is granted unless the person agrees.
    private func askUser(_ title: String, detail: String?, permissions: Set<WKWebExtension.Permission>, sites: [String],
                         allow: String, deny: String) -> Bool {
        let alert = NSAlert()
        alert.messageText = title
        let lines = Self.accessLines(permissions: permissions.map(\.rawValue), sites: sites)
        alert.informativeText = lines.isEmpty ? "It doesn’t ask for any access."
            : ((detail.map { [$0] } ?? []) + lines.map { "• " + $0 }).joined(separator: "\n")
        alert.addButton(withTitle: allow)
        alert.addButton(withTitle: deny)
        return alert.runModal() == .alertFirstButtonReturn
    }

    /// The extension's own name, on one line and not long enough to push the rest away.
    private static func shortName(_ webExtension: WKWebExtension) -> String {
        let name = (webExtension.displayName ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
        guard !name.isEmpty else { return "An extension" }
        return name.count > 60 ? name.prefix(60) + "…" : name
    }

    /// Permissions in words, the most far-reaching first.
    private nonisolated static let permissionPhrases: [(names: Set<String>, phrase: String)] = [
        (["nativeMessaging"], "Talk to apps on your Mac"),
        (["cookies"], "Read and change cookies, which keep you signed in"),
        (["tabs", "webNavigation"], "See the pages you open"),
        (["webRequest", "webRequestBlocking", "declarativeNetRequestFeedback", "declarativeNetRequestWithHostAccess"], "See or change what pages load"),
        (["declarativeNetRequest"], "Block content on pages"),
        (["clipboardWrite"], "Change what you copied"),
    ]

    /// What an extension asks for, a line each. Every site comes first, and nothing is left out
    /// without saying so: a long list must not hide it.
    nonisolated static func accessLines(permissions: [String], sites: [String]) -> [String] {
        var lines: [String] = []
        if sites.contains(where: { $0 == "<all_urls>" || $0.contains("://*/") }) {
            lines.append("Read and change every website you visit")
        } else if !sites.isEmpty {
            // "*://*.example.com/*" reads as "*.example.com".
            let hosts = Set(sites.map { site in
                String((site.range(of: "://").map { site[$0.upperBound...] } ?? site[...]).prefix { $0 != "/" })
            }).sorted()
            lines.append("Read and change " + hosts.prefix(5).joined(separator: ", ") + (hosts.count > 5 ? " and \(hosts.count - 5) more sites" : ""))
        }
        var rest = Set(permissions)
        for (names, phrase) in permissionPhrases where !rest.isDisjoint(with: names) {
            lines.append(phrase)
            rest.subtract(names)
        }
        if !rest.isEmpty { lines.append("Also: " + rest.sorted().joined(separator: ", ")) }
        return lines
    }
}

// MARK: - Profiles as extension windows

/// How a profile appears to its extensions: a normal window containing the profile's tabs.
@MainActor
final class ProfileExtensionWindow: NSObject, WKWebExtensionWindow {
    weak var profile: Profile?
    weak var store: BrowserStore?

    init(profile: Profile, store: BrowserStore?) {
        self.profile = profile
        self.store = store
    }

    func tabs(for context: WKWebExtensionContext) -> [any WKWebExtensionTab] {
        profile?.tabs ?? []
    }

    func activeTab(for context: WKWebExtensionContext) -> (any WKWebExtensionTab)? {
        guard let profile else { return nil }
        return store?.frontWindowStore.selectedTab(in: profile)
    }

    func windowType(for context: WKWebExtensionContext) -> WKWebExtension.WindowType {
        .normal
    }

    func windowState(for context: WKWebExtensionContext) -> WKWebExtension.WindowState {
        .normal
    }

    func isPrivate(for context: WKWebExtensionContext) -> Bool {
        false
    }

    func frame(for context: WKWebExtensionContext) -> CGRect {
        store?.window?.frame ?? NSApp.mainWindow?.frame ?? .zero
    }

    func screenFrame(for context: WKWebExtensionContext) -> CGRect {
        store?.window?.screen?.frame ?? NSScreen.main?.frame ?? .zero
    }

    func focus(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if let profile { store?.activateProfile(profile.id) }
        NSApp.activate()
        completionHandler(nil)
    }
}

// MARK: - Tabs

extension BrowserTab: WKWebExtensionTab {
    func window(for context: WKWebExtensionContext) -> (any WKWebExtensionWindow)? {
        guard let profile, let store else { return nil }
        return store.extensions.window(for: profile)
    }

    func indexInWindow(for context: WKWebExtensionContext) -> Int {
        profile?.tabs.firstIndex { $0 === self } ?? 0
    }

    func webView(for context: WKWebExtensionContext) -> WKWebView? {
        loadedWebView
    }

    func title(for context: WKWebExtensionContext) -> String? {
        displayTitle
    }

    func url(for context: WKWebExtensionContext) -> URL? {
        url
    }

    func isLoadingComplete(for context: WKWebExtensionContext) -> Bool {
        !isLoading
    }

    func isSelected(for context: WKWebExtensionContext) -> Bool {
        guard let profile, let store else { return false }
        return store.frontWindowStore.selectedTabID(in: profile) == id
    }

    func activate(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if profile?.tabs.contains(where: { $0 === self }) == true {
            store?.select(self)
        } else {
            // A mini window's page: bring its window forward.
            loadedWebView?.window?.makeKeyAndOrderFront(nil)
        }
        completionHandler(nil)
    }

    func loadURL(_ url: URL, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        load(url)
        completionHandler(nil)
    }

    func reload(fromOrigin: Bool, for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if fromOrigin { loadedWebView?.reloadFromOrigin() } else { loadedWebView?.reload() }
        completionHandler(nil)
    }

    func goBack(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        goBack()
        completionHandler(nil)
    }

    func goForward(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        goForward()
        completionHandler(nil)
    }

    func close(for context: WKWebExtensionContext, completionHandler: @escaping ((any Error)?) -> Void) {
        if profile?.tabs.contains(where: { $0 === self }) == true {
            store?.close(self)
        } else {
            // A mini window's page: its window closes with it.
            loadedWebView?.window?.performClose(nil)
        }
        completionHandler(nil)
    }
}
