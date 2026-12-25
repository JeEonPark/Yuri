import SwiftUI
import os
import WebKit
import Carbon.HIToolbox

/// Opens Yuri's extra windows from anywhere (shortcuts, menus).
@MainActor
enum WindowOpener {
    /// Provided by a browser window's SwiftUI environment.
    static var openWindow: OpenWindowAction?

    /// ⌘N: another window onto the same profiles and tabs (a window left open last time
    /// comes back with its `id`).
    static func openNewWindow(id: UUID = UUID()) {
        openWindow?(id: "window", value: id)
    }

    /// A page the next private window opens with ("Open Link in Private Window").
    static var pendingPrivateURL: URL?

    /// ⌘⇧N.
    static func openPrivateWindow(url: URL? = nil) {
        pendingPrivateURL = url
        openWindow?(id: "private")
    }

    /// ⌘⌥N, or a link to look at quickly; `profile` (else the main window's current one)
    /// is the profile it opens in.
    static func openMiniWindow(url: URL? = nil, profile: Profile? = nil) {
        MiniBrowser.log.notice("mini requested: \(LogSite.name(url?.host()), privacy: .public); open minis \(MiniBrowser.openWindows.count); opener \(openWindow == nil ? "missing" : "ok", privacy: .public)")
        openWindow?(id: "mini", value: MiniWindowRequest(url: url, profileID: profile?.id))
    }

    /// A page made elsewhere (a mini window's pop-up) in a mini window of its own.
    static func openMiniWindow(with tab: BrowserTab) {
        MiniBrowser.log.notice("mini requested for a pop-up; open minis \(MiniBrowser.openWindows.count); opener \(openWindow == nil ? "missing" : "ok", privacy: .public)")
        TabDragOut.hold(tab)
        openWindow?(id: "mini", value: MiniWindowRequest(detachedTabID: tab.id))
    }

    /// A tab dragged out of the sidebar, page and all, in a mini window where it was dropped.
    static func openMiniWindow(with tab: BrowserTab, at point: CGPoint) {
        TabDragOut.hold(tab)
        openWindow?(id: "mini", value: MiniWindowRequest(detachedTabID: tab.id, dropX: point.x, dropY: point.y))
    }

    static func showMainWindow(of store: BrowserStore) {
        if let window = store.window, window.isVisible {
            window.makeKeyAndOrderFront(nil)
        } else {
            openWindow?(id: "main")
        }
        NSApp.activate()
    }
}

/// What a new mini window should show. The id makes every request open its own window.
struct MiniWindowRequest: Codable, Hashable {
    var id = UUID()
    var url: URL?
    /// A tab dragged out of the sidebar, moving into this window (see TabDragOut).
    var detachedTabID: UUID?
    /// Where it was dropped (screen coordinates): the window's top left goes there.
    var dropX: Double?
    var dropY: Double?
    /// The profile to open in (a mini window's link opens in that window's profile).
    var profileID: UUID?
}

/// A mini window (like Arc's Little Arc): one page in a small window, for a quick look.
/// "Open in Yuri" (⌘O) moves the page, history and all, into the main window as a tab.
@MainActor
@Observable
final class MiniBrowser {
    /// The page; nil once it has moved to the main window.
    private(set) var tab: BrowserTab?
    var addressFocusRequest = 0
    /// Find in this window's page (⌘F).
    let find = FindController()
    /// A short message over the page ("Link copied", "125%").
    private(set) var toast: String?
    @ObservationIgnored private var toastTask: Task<Void, Never>?

    @ObservationIgnored weak var store: BrowserStore?
    /// The profile the page belongs to (the main window's at the time it opened, until
    /// another is picked in the window).
    private(set) weak var profile: Profile?
    @ObservationIgnored weak var window: NSWindow? {
        didSet { if window != nil { Self.live.add(self) } }
    }

    private static let live = NSHashTable<MiniBrowser>.weakObjects()
    /// Mini windows asked for and opened, and where their links went:
    /// `/usr/bin/log show --predicate 'subsystem == "app.yuri.Yuri" && category == "mini"' --last 1h`
    static let log = Logger(subsystem: "app.yuri.Yuri", category: "mini")

    /// The mini windows' browsers.
    static var all: [MiniBrowser] { live.allObjects }

    /// The mini windows on screen.
    static var openWindows: [NSWindow] {
        live.allObjects.compactMap(\.window).filter(\.isVisible)
    }

    static func browser(for window: NSWindow?) -> MiniBrowser? {
        guard let window else { return nil }
        return live.allObjects.first { $0.window === window }
    }

    @ObservationIgnored private let request: (url: URL?, detachedTabID: UUID?, profileID: UUID?)
    /// The page the window was opened for (or the address typed into it since): what another
    /// profile opens, not wherever the page has wandered (a sign-in page it redirected to).
    @ObservationIgnored private var homeURL: URL?
    @ObservationIgnored private var isStarted = false

    /// Uses the main window's current profile, so the page is signed in as usual; or takes
    /// over a tab dragged out of the sidebar, page and all. With `start: false` nothing
    /// happens until `start()` (the window's view: SwiftUI may make it more than once).
    init(store: BrowserStore, url: URL?, detachedTabID: UUID? = nil, profileID: UUID? = nil, start: Bool = true) {
        self.store = store
        request = (url, detachedTabID, profileID)
        find.page = { [weak self] in self?.tab?.loadedWebView }
        if start { self.start() }
    }

    /// Makes (or takes over) the page. Once.
    func start() {
        guard !isStarted, let store else { return }
        isStarted = true
        Self.log.notice("mini window opened: \(self.request.url.map { LogSite.name($0.host()) } ?? (self.request.detachedTabID != nil ? "handed-over page" : "empty"), privacy: .public); open minis \(Self.openWindows.count)")
        if let detachedTabID = request.detachedTabID, let tab = TabDragOut.take(detachedTabID) {
            profile = tab.profile ?? store.activeProfile
            self.tab = tab
            homeURL = tab.url
            store.extensions.tabOpened(tab)
            return
        }
        let profile = store.profiles.first { $0.id == request.profileID } ?? store.activeProfile
        self.profile = profile
        let tab = BrowserTab(store: store, profile: profile, url: request.url)
        self.tab = tab
        homeURL = request.url
        // Extensions run in the page too; they must know its tab, or their page scripts
        // can't reach them ("Tab not found").
        store.extensions.tabOpened(tab)
    }

    /// Shows the page as another profile: its cookies and logins are separate, so the page the
    /// window was opened for opens afresh in that profile (not the sign-in page or whatever the
    /// page went to since: switching back and forth would otherwise land on a login URL).
    func switchProfile(to newProfile: Profile) {
        guard let store, newProfile !== profile else { return }
        let url = homeURL ?? tab?.url
        find.tabDidChange()
        if let tab {
            store.extensions.tabClosed(tab)
            tab.tearDown()
        }
        profile = newProfile
        let tab = BrowserTab(store: store, profile: newProfile, url: url)
        self.tab = tab
        store.extensions.tabOpened(tab)
        if url == nil { addressFocusRequest += 1 }
    }

    /// A shortcut the page let through (see PageShortcutBridge): page actions act on this
    /// page; the main window's (bookmarks, reopening tabs) don't apply here.
    func perform(_ shortcut: PageShortcut) {
        guard let store, let tab else { return }
        switch shortcut {
        case .copyLink:
            store.copyCurrentLink(tab: tab)
            showToast("Link copied")
        case .save: store.savePage(tab: tab)
        case .print: store.printPage(tab: tab)
        case .zoomIn, .zoomInShifted, .zoomOut, .actualSize:
            store.zoom(by: shortcut == .actualSize ? 0 : shortcut == .zoomOut ? -1 : 1, tab: tab)
            if let zoom = tab.loadedWebView?.pageZoom { showToast("\(Int((zoom * 100).rounded()))%") }
        case .back, .backArrow: tab.goBack()
        case .forward, .forwardArrow: tab.goForward()
        case .inspectElement: store.showWebInspector(.inspectElement, tab: tab)
        case .find: find.show()
        case .findNext: find.next()
        case .findPrevious: find.previous()
        case .useSelectionForFind: Task { await find.useSelection() }
        case .bookmark: break
        }
    }

    func showToast(_ text: String) {
        withAnimation(.smooth(duration: 0.15)) { toast = text }
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.15)) { self?.toast = nil }
        }
    }

    /// A pop-up or a target=_blank link from this page: another mini window, in the same
    /// profile (WebKit needs the page made now, with its configuration, so it is handed over).
    func openPopup(configuration: WKWebViewConfiguration, from opener: BrowserTab) -> WKWebView? {
        guard let store, let profile = opener.profile ?? profile else { return nil }
        let popup = BrowserTab(store: store, profile: profile, configuration: configuration)
        popup.opener = opener
        WindowOpener.openMiniWindow(with: popup)
        return popup.webView
    }

    /// ⌃1…⌃8 picks that profile, ⌃9 the last one (like the main window).
    func switchProfile(atPosition position: Int) {
        guard let profiles = store?.profiles, !profiles.isEmpty else { return }
        let index = position == 9 ? profiles.count - 1 : position - 1
        guard profiles.indices.contains(index) else { return }
        switchProfile(to: profiles[index])
    }

    /// Runs what was typed in the address field.
    func submit(_ input: String) {
        guard let tab else { return }
        switch AddressResolver.suggestion(for: input) {
        case .open(let url): tab.load(url, typed: true); homeURL = url
        case .search(_, let url): tab.load(url); homeURL = url
        case nil: return
        }
        if let webView = tab.loadedWebView { window?.makeFirstResponder(webView) }
    }

    /// ⌘O: the page becomes a tab in the main window; this window closes.
    func openInMainWindow() {
        guard let tab, tab.hasContent, let store else { return }
        guard let profile = tab.profile, store.profiles.contains(where: { $0 === profile }) else {
            // Its profile was deleted meanwhile: the address opens in the current profile.
            if let url = tab.url { store.newTab(url: url) }
            window?.close()
            WindowOpener.showMainWindow(of: store)
            return
        }
        find.tabDidChange()
        store.adopt(tab)
        WindowOpener.showMainWindow(of: store)
        moveIntoMainWindow(tab, store: store, triesLeft: 20)
    }

    /// The page goes straight from this window into the main window's page area; only then
    /// does this window let go of it and close. (Letting go first left it in no window for a
    /// moment: a gray page in the main window.) A main window still being shown (it was off
    /// screen or closed) gets a moment to make its page area.
    private func moveIntoMainWindow(_ tab: BrowserTab, store: BrowserStore, triesLeft: Int) {
        if let webView = tab.loadedWebView, let container = WebContainerView.container(in: store.window),
           container.window?.isVisible == true {
            container.show(webView, isPainted: tab.hasPainted)
        } else if triesLeft > 0 {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                self?.moveIntoMainWindow(tab, store: store, triesLeft: triesLeft - 1)
            }
            return
        } else {
            WebContainerView.log.notice("⌘O: the main window showed no page area in time; the page is attached when it does")
        }
        self.tab = nil
        window?.close()
    }

    /// The window closed without moving the page: it goes away.
    func windowClosed() {
        if let tab { store?.extensions.tabClosed(tab) }
        tab?.tearDown()
        tab = nil
    }

    /// Keys for the mini window (the page would swallow them otherwise).
    func handle(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        switch (flags, ShortcutRouter.keyCode(of: event)) {
        case (.command, kVK_ANSI_L): addressFocusRequest += 1
        case (.command, kVK_ANSI_R): tab?.reload()
        case (.command, kVK_ANSI_O): openInMainWindow()
        case (.command, kVK_ANSI_N): WindowOpener.openNewWindow()
        case ([.command, .shift], kVK_ANSI_N): WindowOpener.openPrivateWindow()
        case ([.command, .option], kVK_ANSI_N): WindowOpener.openMiniWindow()
        case (.control, let code) where ShortcutRouter.digitKeyCodes[code] != nil:
            // ⌃1…⌃9, as in the main window: the page moves to that profile.
            switchProfile(atPosition: ShortcutRouter.digitKeyCodes[code] ?? 1)
        default: return false
        }
        return true
    }
}

/// The mini window, built from the same pieces as the main window: the tinted glass,
/// a glass capsule for the controls (beside the traffic lights) and the rounded page card.
struct MiniWindowView: View {
    @State private var browser: MiniBrowser
    @State private var window: NSWindow?
    @State private var trafficLights: TrafficLightPositioner?
    @State private var windowCornerRadius = WindowMetrics.fallbackCornerRadius
    /// The window has been placed; later moves are remembered.
    @State private var isSettled = false

    /// Room for the traffic lights, left of the capsule.
    private static let trafficLightsWidth: CGFloat = 78
    /// The traffic lights sit lower than in the main window, on the capsule's middle line
    /// (capsule: 34pt tall, one gutter from the top).
    private static let trafficLightOffset = CGSize(width: 6, height: 10)

    private static let frameKey = "miniWindowFrame"
    /// Before the position was remembered too: only the size.
    private static let sizeKey = "miniWindowSize"

    /// Opens where and at the size the last mini window was left. A second mini window
    /// opening while the first is still there steps down and right, so neither hides the other.
    private static func restoreFrame(of window: NSWindow) {
        var frame = window.frame
        if let saved = UserDefaults.standard.string(forKey: frameKey).map(NSRectFromString),
           saved.width >= 360, saved.height >= 300 {
            frame = saved
        } else if let saved = UserDefaults.standard.string(forKey: sizeKey).map(NSSizeFromString),
                  saved.width >= 360, saved.height >= 300 {
            let top = frame.maxY
            frame.size = window.frameRect(forContentRect: NSRect(origin: .zero, size: saved)).size
            frame.origin.y = top - frame.height
        } else {
            return
        }
        let others = MiniBrowser.openWindows.filter { $0 !== window }
        while others.contains(where: { abs($0.frame.minX - frame.minX) < 4 && abs($0.frame.maxY - frame.maxY) < 4 }) {
            frame.origin.x += 24
            frame.origin.y -= 24
        }
        // Keep it on a screen that is still there (a display may have been unplugged).
        let screen = NSScreen.screens.first { $0.visibleFrame.intersects(frame) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            frame.size.width = min(frame.width, visible.width)
            frame.size.height = min(frame.height, visible.height)
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        window.setFrame(frame, display: true)
    }

    /// Puts the window's top left corner at a point (where a tab was dropped), on screen.
    private static func place(_ window: NSWindow, topLeftAt point: CGPoint) {
        var frame = window.frame
        frame.origin = CGPoint(x: point.x - 40, y: point.y - frame.height + 20)
        let screen = NSScreen.screens.first { $0.frame.contains(point) } ?? NSScreen.main
        if let visible = screen?.visibleFrame {
            frame.origin.x = min(max(frame.minX, visible.minX), visible.maxX - frame.width)
            frame.origin.y = min(max(frame.minY, visible.minY), visible.maxY - frame.height)
        }
        window.setFrame(frame, display: true)
    }

    private static func rememberFrame(of window: NSWindow) {
        UserDefaults.standard.set(NSStringFromRect(window.frame), forKey: frameKey)
    }

    init(request: MiniWindowRequest, store: BrowserStore) {
        _browser = State(initialValue: MiniBrowser(
            store: store, url: request.url, detachedTabID: request.detachedTabID, profileID: request.profileID,
            start: false
        ))
        if let x = request.dropX, let y = request.dropY {
            _dropPoint = State(initialValue: CGPoint(x: x, y: y))
        }
    }

    /// Where a dragged-out tab was dropped: the window opens there.
    @State private var dropPoint: CGPoint?

    var body: some View {
        let tint = browser.profile?.tint.color ?? .clear
        VStack(spacing: BrowserWindow.gutter) {
            MiniTopBar(browser: browser, tint: tint)
                .padding(.leading, Self.trafficLightsWidth)
            MiniPageCard(browser: browser)
                .background(WindowDragBlocker())
        }
        .padding(BrowserWindow.gutter)
        .background {
            ZStack {
                GlassWindowBackground(tint: tint, glass: browser.profile?.glass ?? 1, colorStrength: browser.profile?.colorStrength ?? 0.5, blur: browser.profile?.blur ?? 1)
                // The gutters and the strip by the traffic lights move the window.
                WindowDragArea()
            }
        }
        .containerShape(.rect(cornerRadius: windowCornerRadius, style: .continuous))
        .background(WindowAccessor { window = $0 })
        // Where it opens is set before it shows: no jump from macOS's default spot.
        .background(WindowPlacer { [dropPoint] window in
            Self.restoreFrame(of: window)
            if let dropPoint { Self.place(window, topLeftAt: dropPoint) }
        })
        .ignoresSafeArea()
        .frame(minWidth: 360, minHeight: 300)
        // Where and how big the person last left a mini window is where the next one opens.
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEndLiveResizeNotification)) { note in
            guard let window, isSettled, note.object as? NSWindow === window else { return }
            Self.rememberFrame(of: window)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didMoveNotification)) { note in
            guard let window, isSettled, note.object as? NSWindow === window else { return }
            Self.rememberFrame(of: window)
        }
        .onChange(of: window) {
            guard let window else { return }
            browser.window = window
            // Moves from here on are the person's (not macOS placing the new window).
            DispatchQueue.main.async { isSettled = true }
            trafficLights = TrafficLightPositioner(window: window, offset: Self.trafficLightOffset)
            windowCornerRadius = WindowMetrics.cornerRadius(of: window)
            if browser.tab?.hasContent == true {
                DispatchQueue.main.async { window.makeFirstResponder(browser.tab?.loadedWebView) }
            } else {
                browser.addressFocusRequest += 1
            }
        }
        // Closed (not minimized): the page goes.
        .onDisappear { if window?.isMiniaturized != true { browser.windowClosed() } }
        .onAppear { browser.start() }
    }
}

/// The mini window's controls in the same glass capsule as the main address bar.
private struct MiniTopBar: View {
    let browser: MiniBrowser
    let tint: Color
    @State private var address = ""
    @FocusState private var isEditing: Bool

    var body: some View {
        let tab = browser.tab
        HStack(spacing: 7) {
            HStack(spacing: 0) {
                MiniProfileMenu(browser: browser)
                IconButton(systemName: "chevron.left", help: "Back (⌘[)") { tab?.goBack() }
                    .disabled(!(tab?.canGoBack ?? false))
                IconButton(systemName: "chevron.right", help: "Forward (⌘])") { tab?.goForward() }
                    .disabled(!(tab?.canGoForward ?? false))
                IconButton(systemName: tab?.isLoading == true ? "xmark" : "arrow.clockwise", help: "Reload (⌘R)") {
                    tab?.reload()
                }
                .disabled(tab?.hasContent != true)
            }
            Divider()
                .frame(height: 16)
                .padding(.horizontal, 3)
                .allowsHitTesting(false)
            Image(systemName: symbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 14)
                .allowsHitTesting(false)
            TextField("Search or enter address", text: $address)
                .textFieldStyle(.plain)
                .font(.system(size: 13))
                .focused($isEditing)
                .onSubmit {
                    browser.submit(address)
                    isEditing = false
                }
                .onExitCommand { isEditing = false }
            OpenInYuriButton { browser.openInMainWindow() }
                .disabled(tab?.hasContent != true)
        }
        .padding(.horizontal, 4)
        .frame(height: 34)
        .background {
            LoadingGlow(progress: tab?.estimatedProgress ?? 0, isLoading: tab?.isLoading ?? false, tint: tint)
                .clipShape(.windowConcentric)
        }
        .containerShape(WindowMetrics.paneContainer)
        .background {
            // Only the buttons and the address field take clicks; the rest moves the window.
            ZStack {
                GlassSurface(tint: tint, strength: browser.profile?.colorStrength ?? 0.5)
                WindowDragArea()
            }
        }
        .onAppear { address = displayText }
        // Full address while editing, just the site otherwise (like the main window).
        .onChange(of: isEditing) { _, editing in
            address = editing ? (tab?.url?.absoluteString ?? "") : displayText
        }
        .onChange(of: tab?.url) { if !isEditing { address = displayText } }
        .onChange(of: browser.addressFocusRequest) { isEditing = true }
    }

    /// The whole address while not editing, as in the main window.
    private var displayText: String {
        browser.tab?.url.map { AddressField<EmptyView>.displayAddress($0) } ?? ""
    }

    private var symbol: String {
        guard !isEditing, let url = browser.tab?.url else { return "magnifyingglass" }
        return url.scheme == "https" ? "lock.fill" : "globe"
    }
}

/// The page's profile, first in the capsule: its icon in its colour; the menu moves the
/// page to another profile.
private struct MiniProfileMenu: View {
    let browser: MiniBrowser
    @State private var isHovering = false

    var body: some View {
        if let store = browser.store, let current = browser.profile {
            Menu {
                ForEach(store.profiles) { profile in
                    let item = Toggle(isOn: Binding(
                        get: { profile === current },
                        set: { if $0 { browser.switchProfile(to: profile) } }
                    )) {
                        Label(profile.name, systemImage: profile.symbol)
                    }
                    if let digit = Profile.shortcutDigit(of: profile, in: store.profiles) {
                        item.keyboardShortcut(KeyEquivalent(Character("\(digit)")), modifiers: .control)
                    } else {
                        item
                    }
                }
            } label: {
                Image(systemName: current.symbol)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(current.tint.color)
                    .frame(width: 26, height: 26)
                    .background {
                        Circle().fill(current.tint.color.opacity(isHovering ? 0.3 : 0.2))
                    }
                    .contentShape(.circle)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Profile: \(current.name) — ⌃1, ⌃2… to switch")
            .onHover { isHovering = $0 }
        }
    }
}

/// "Open in Yuri" inside the capsule, styled like its icon buttons.
private struct OpenInYuriButton: View {
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.forward")
                    .font(.system(size: 10, weight: .semibold))
                Text("Open in Yuri")
                    .font(.system(size: 12, weight: .medium))
            }
            .padding(.horizontal, 8)
            .frame(height: 26)
            .background {
                ConcentricRectangle.concentric(minimum: 6)
                    .fill(.primary.opacity(isHovering && isEnabled ? 0.08 : 0))
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? .secondary : .quaternary)
        .help("Open in Yuri (⌘O)")
        .onHover { isHovering = $0 }
    }
}

/// The page, on the same rounded card as in the main window.
private struct MiniPageCard: View {
    let browser: MiniBrowser

    var body: some View {
        ZStack {
            if let tab = browser.tab, tab.hasContent {
                WebContainer(tab: tab)
            } else {
                Text("Yuri")
                    .font(.system(size: 34, weight: .light, design: .rounded))
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .overlay(alignment: .topTrailing) {
            if browser.find.isVisible, browser.tab?.hasContent == true {
                FindBar(find: browser.find)
                    .padding(10)
            }
        }
        .permissionPrompt(for: browser.tab)
        .overlay(alignment: .bottomLeading) { LinkStatusBubble(tab: browser.tab) }
        .overlay(alignment: .top) {
            if let toast = browser.toast {
                ToastView(text: toast)
                    .padding(.top, 12)
                    .transition(.opacity.combined(with: .scale(scale: 0.95)))
            }
        }
        .pageTranslation(for: browser.tab)
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(.windowConcentric)
    }
}

/// Another window onto the main window's profiles and tabs (⌘N).
struct SecondaryWindowRoot: View {
    let windowID: UUID
    let primary: BrowserStore
    @State private var store: BrowserStore?

    var body: some View {
        Group {
            if let store {
                BrowserWindow()
                    .environment(store)
            } else {
                Color.clear
            }
        }
        .frame(minWidth: 720, minHeight: 480)
        .onAppear {
            guard store == nil else { return }
            let isNew = primary.savedWindows[windowID] == nil
            let store = BrowserStore(sharing: primary, windowID: windowID)
            // A new window starts ready to type, like ⌘T.
            if isNew { store.isCommandBarPresented = true }
            self.store = store
        }
        .onDisappear {
            // Its pages may now show in the other windows. (Not when only minimized.)
            guard let store, store.window?.isMiniaturized != true else { return }
            // A call or video on screen here keeps going in its floating window.
            store.handOffPictureInPicture(from: store.selectedTab, to: nil)
            for tab in store.profiles.flatMap(\.tabs) where tab.displayWindowID == store.windowID {
                tab.displayWindowID = nil
            }
            // Saved as closed (not to reopen at the next launch).
            store.window = nil
            store.saveNow()
        }
    }
}

/// A private window: a full Yuri window whose store keeps everything in memory.
struct PrivateWindowRoot: View {
    @State private var store: BrowserStore?

    var body: some View {
        Group {
            if let store {
                BrowserWindow()
                    .environment(store)
            } else {
                Color.clear
            }
        }
        .frame(minWidth: 720, minHeight: 480)
        .preferredColorScheme(.dark)
        .onAppear {
            guard store == nil else { return }
            let store = BrowserStore(isPrivate: true)
            if let url = WindowOpener.pendingPrivateURL {
                WindowOpener.pendingPrivateURL = nil
                store.newTab(url: url)
            } else {
                // Start ready to type, like a new incognito window.
                store.isCommandBarPresented = true
            }
            self.store = store
        }
        .onDisappear {
            // Everything from the window goes now: pages (and their sound, camera, a call
            // floating in its own window) don't outlive it. (Not when only minimized.)
            guard let store, store.window?.isMiniaturized != true else { return }
            for tab in store.profiles.flatMap(\.tabs) { tab.tearDown() }
            store.profiles.forEach { $0.tabs = [] }
            self.store = nil
            DispatchQueue.main.async { DownloadManager.shared.pruneEndedPrivateDownloads() }
        }
    }
}

/// Replaces the profile switcher in a private window.
struct PrivateBadge: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "eye.slash.fill")
            Text("Private")
            Spacer(minLength: 0)
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 8)
        .frame(height: 30)
        .help("Nothing from this window is kept: its history, cookies and site data are deleted when you close it.")
    }
}
