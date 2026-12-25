import AppKit
import WebKit
import JavaScriptCore

struct ToolError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// One Claude session (one connection): the profile it works in, so its next tabs open there
/// too, whatever profile the person looks at meanwhile, and what it knows of Stop.
@MainActor
final class AutomationSession {
    weak var profile: Profile?
    /// The last Stop it was told of (AutomationState.stopCount), and when a call was last refused.
    var heardStops = 0
    var lastRefusal = Date.distantPast
    /// When it last had a call running.
    var lastCall = Date.distantPast
    nonisolated init() {}
}

/// The tools Claude calls (see AutomationCatalog), run against Yuri's windows and tabs.
@MainActor
final class AutomationTools {
    static let shared = AutomationTools()
    /// The session whose call is running.
    @TaskLocal static var session: AutomationSession?
    /// AutomationState.stopCount when the running call began: Stop was pressed since if it differs.
    @TaskLocal static var stopsBeforeCall = 0

    /// The main window's store: profiles and their tabs (set at launch).
    weak var mainStore: BrowserStore?
    private var tabNumbers: [UUID: Int] = [:]
    private var nextTabNumber = 1
    private let state = AutomationState.shared

    private let access = ClaudeAccess.shared
    private let signIn = SignInGuard.shared

    private static let notSharedMessage = """
        The user hasn't shared this tab with you. You only see tabs the user shared (with the ✦ \
        next to a tab in Yuri's sidebar) and tabs you opened yourself. You're free to open as many \
        tabs of your own as you need: tabs_create (or navigate without tabId) opens one, and it's \
        shared with you automatically. Or ask the user to share this one. Don't try to get around this.
        """

    private static let localFileMessage = "Yuri doesn't open or show you files on this Mac. Ask the user if you need one."

    private static let certificateMessage = """
        This page warns that the site's certificate can't be trusted. Only the user can decide to visit it anyway: tell \
        them, and don't try another way. You can still go back or open another page.
        """

    private static let stoppedMessage = """
        The user pressed Stop in Yuri. Stop what you're doing, don't retry, and wait for the user's next instruction.
        """

    func call(_ name: String, arguments: [String: Any]) async -> ToolResult {
        guard access.isEnabled else { return .error(AutomationCatalog.turnedOffMessage) }
        let session = Self.session ?? AutomationSession()
        guard state.admitsCall(from: session) else { return stopped(session) }
        session.lastCall = Date()
        defer { session.lastCall = Date() }
        let stops = state.stopCount
        let result = await Self.$stopsBeforeCall.withValue(stops) { await run(name, arguments: arguments) }
        // Whatever the call ended with (it may have finished anyway, or failed in its own words).
        return state.stopCount == stops ? result : stopped(session)
    }

    private func stopped(_ session: AutomationSession) -> ToolResult {
        state.noteRefusal(to: session)
        return .error(Self.stoppedMessage)
    }

    private func run(_ name: String, arguments: [String: Any]) async -> ToolResult {
        do {
            switch name {
            case "tabs_context": return tabsContext()
            case "bookmarks": return bookmarks(arguments)
            case "tabs_create": return try await createTab(arguments)
            case "tabs_close": return try closeTab(arguments)
            case "navigate": return try await navigate(arguments)
            case "computer": return try await computer(arguments)
            case "read_page": return try await readPage(arguments)
            case "find": return try await find(arguments)
            case "form_input": return try await formInput(arguments)
            case "get_page_text": return try await pageText(arguments)
            case "javascript_tool": return try await runJavaScript(arguments)
            case "read_console_messages": return try consoleMessages(arguments)
            case "read_network_requests": return try networkRequests(arguments)
            case "resize_window": return try await resizeWindow(arguments)
            case "file_upload": return try await uploadFiles(arguments)
            case "handle_dialog": return try handleDialog(arguments)
            default: return .error("Yuri has no tool named \(name).")
            }
        } catch let error as ToolError {
            return .error(error.message)
        } catch is CancellationError {
            return .error("Cancelled.")
        } catch {
            return .error(Self.describe(error))
        }
    }

    // MARK: - Tabs

    private var stores: [BrowserStore] { BrowserStore.allStores }

    /// Every profile with open tabs: the shared ones of the main window (and its ⌘N windows)
    /// and each private window's own.
    private var profiles: [(profile: Profile, isPrivate: Bool)] {
        var seen = Set<ObjectIdentifier>()
        var result: [(Profile, Bool)] = []
        for store in [mainStore].compactMap({ $0 }) + stores {
            for profile in store.profiles where seen.insert(ObjectIdentifier(profile)).inserted {
                result.append((profile, store.isPrivate))
            }
        }
        return result
    }

    /// The profiles Claude may open tabs in (not private windows).
    private var visibleProfiles: [Profile] {
        profiles.map(\.profile).filter { !$0.isEphemeral }
    }

    private func number(of tab: BrowserTab) -> Int {
        if let number = tabNumbers[tab.id] { return number }
        let number = nextTabNumber
        nextTabNumber += 1
        tabNumbers[tab.id] = number
        return number
    }

    private func tab(numbered number: Int) -> BrowserTab? {
        guard let id = tabNumbers.first(where: { $0.value == number })?.key else { return nil }
        return visibleProfiles.lazy.flatMap(\.tabs).first { $0.id == id }
    }

    /// The browser window in front (of Yuri's windows).
    private var frontStore: BrowserStore? {
        for window in NSApp.orderedWindows where window.isVisible {
            if let store = BrowserStore.store(for: window) { return store }
        }
        return mainStore
    }

    private func targetTab(_ arguments: [String: Any]) throws -> BrowserTab {
        if let number = Self.int(arguments["tabId"]) {
            guard let tab = tab(numbered: number) else {
                throw ToolError("There's no tab \(number) now. Call tabs_context for the current tabs.")
            }
            guard access.canSee(tab) else { throw ToolError(tab.showsLocalFile ? Self.localFileMessage : Self.notSharedMessage) }
            try signIn.admit(tab)
            return tab
        }
        guard let tab = frontStore?.selectedTab else {
            throw ToolError("The window in front has no tab open. Use tabs_create to open one.")
        }
        guard access.canSee(tab) else {
            throw ToolError("The tab the user is looking at isn't shared with you. " + Self.notSharedMessage)
        }
        try signIn.admit(tab)
        return tab
    }

    /// The window to show a tab in: one showing it already, else the frontmost one with its
    /// profile.
    private func store(for tab: BrowserTab) -> BrowserStore? {
        let candidates = stores.filter { store in store.profiles.contains { $0 === tab.profile } }
        if let showing = candidates.first(where: { $0.selectedTab === tab && $0.window?.isVisible == true }) { return showing }
        let ordered = NSApp.orderedWindows.compactMap { BrowserStore.store(for: $0) }
        return ordered.first { store in candidates.contains { $0 === store } } ?? tab.store ?? candidates.first
    }

    /// The tab's page, ready for screenshots and events. A tab on screen is used where it is;
    /// any other tab is worked in off screen (AutomationStage), never switched to: the person
    /// keeps looking at what they chose.
    private func show(_ tab: BrowserTab) async throws -> WKWebView {
        guard tab.hasContent else {
            throw ToolError("This tab is empty (Yuri's start page). Use navigate to open a page in it.")
        }
        if let webView = tab.loadedWebView, let window = webView.window, window.isVisible, !window.isMiniaturized {
            startRecordingRequests(tab)
            return webView
        }
        // Selected in a window on screen (a tab Claude just opened): its page arrives there.
        if stores.contains(where: { $0.selectedTab === tab && $0.window?.isVisible == true && $0.window?.isMiniaturized == false }) {
            for _ in 0..<60 {
                if let webView = tab.loadedWebView, webView.window != nil {
                    startRecordingRequests(tab)
                    return webView
                }
                try await pause(milliseconds: 50)
            }
        }
        let webView = tab.webView
        let size = WebContainerView.container(in: store(for: tab)?.window)?.bounds.size ?? CGSize(width: 1280, height: 800)
        AutomationStage.host(webView, size: size)
        startRecordingRequests(tab)
        return webView
    }

    /// The tab's page for reading, without bringing it on screen.
    private func page(of tab: BrowserTab) async throws -> WKWebView {
        guard tab.hasContent else {
            throw ToolError("This tab is empty (Yuri's start page). Use navigate to open a page in it.")
        }
        let webView = tab.webView
        startRecordingRequests(tab)
        if webView.isLoading { try await waitForLoad(tab, upTo: 10) }
        return webView
    }

    /// Runs an action in a tab, marked as Claude's on screen. A tab not shared with Claude (also
    /// one the user stops sharing while the action runs) gives nothing back.
    /// Cut off when the user starts signing in there (SignInGuard).
    private func working<T>(in tab: BrowserTab, _ what: String, _ body: @escaping @MainActor () async throws -> T) async throws -> T {
        guard access.canSee(tab) else { throw ToolError(Self.notSharedMessage) }
        if let dialog = state.dialogs[tab.id] {
            throw ToolError("""
                \(dialog.kind.article.prefix(1).uppercased() + dialog.kind.article.dropFirst()) dialog is open in this tab: \(Self.quoted(dialog.message)). \
                Answer it with handle_dialog first.
                """)
        }
        state.begin(tab, what)
        defer { state.finish(tab) }
        Self.session?.profile = tab.profile
        startRecordingRequests(tab)
        // (A page about to be left needn't answer first.)
        if what != "Opening" { try await signIn.inspect(tab) }
        let result = try await signIn.run(in: tab, typing: what == "Typing", body)
        guard !tab.showsLocalFile else { throw ToolError(Self.localFileMessage) }
        guard access.canSee(tab) else {
            throw ToolError("The user just stopped sharing this tab with you, so there's nothing to show. Stop working in it.")
        }
        return result
    }

    private func tabsContext() -> ToolResult {
        let front = frontStore
        var lines: [String] = []
        var count = 0
        var notShared = 0
        for profile in visibleProfiles {
            let all = profile.tabs.filter { $0.hasContent || $0.bookmarkID == nil }
            let open = all.filter { access.canSee($0) }
            notShared += all.count - open.count
            var heading = "Profile \(Self.quoted(profile.name))"
            var notes: [String] = []
            if front?.activeProfile === profile { notes.append("the user is looking at this profile") }
            if Self.session?.profile === profile { notes.append("you're working in this one") }
            if !notes.isEmpty { heading += " (\(notes.joined(separator: "; ")))" }
            let sites = keptSites(of: profile)
            if !sites.isEmpty { heading += ", sites kept here: \(sites.joined(separator: ", "))" }
            guard !open.isEmpty else {
                lines.append("\(heading): no tabs shared with you")
                continue
            }
            lines.append(heading + ":")
            for tab in open {
                count += 1
                var marks: [String] = []
                if front?.selectedTab === tab { marks.append("user is looking at this tab") }
                else if stores.contains(where: { $0.selectedTab === tab && $0.window?.isVisible == true }) { marks.append("on screen in another window") }
                if state.isActive(tab) { marks.append("you're working here") }
                if signIn.holds(tab) { marks.append("the user is signing in here: you're paused in this tab") }
                if tab.isLoading { marks.append("loading") }
                if tab.bookmarkID != nil { marks.append("favorite") }
                // (While the user signs in, no more than the site: a form can put the password in the address.)
                let url = !tab.hasContent ? "(empty tab)" : signIn.holds(tab) ? tab.url?.host() ?? "" : tab.url?.absoluteString ?? ""
                let title = tab.hasContent ? tab.displayTitle : "New Tab"
                lines.append("  [\(number(of: tab))] \(title) — \(url)\(marks.isEmpty ? "" : "  (\(marks.joined(separator: ", ")))")")
            }
        }
        notShared += profiles.filter { $0.profile.isEphemeral }.reduce(0) { $0 + $1.profile.tabs.count }
        if let selected = front?.selectedTab, !access.canSee(selected) {
            lines.append("The tab the user is looking at isn't shared with you.")
        }
        if notShared > 0 {
            lines.append("(\(notShared) other tab\(notShared == 1 ? " isn't" : "s aren't") shared with you. The user shares a tab with the ✦ next to it in Yuri's sidebar.)")
        }
        // Forget numbers of tabs that closed.
        let live = Set(profiles.flatMap(\.profile.tabs).map(\.id))
        tabNumbers = tabNumbers.filter { live.contains($0.key) }
        access.forgetAllBut(live.union(profiles.flatMap { $0.profile.allBookmarks.map(\.id) }))
        consoleLogs = consoleLogs.filter { live.contains($0.key) }
        requestLogs = requestLogs.filter { live.contains($0.key) }
        if visibleProfiles.count > 1 {
            lines.append("Each profile has its own sign-ins. Open a tab in the profile the task belongs to (tabs_create with profile), not just the one the user is looking at.")
        }
        guard count > 0 else {
            return .text("No tabs are shared with you yet. Use tabs_create to open your own, or ask the user to share one.\n" + lines.joined(separator: "\n"))
        }
        return .text("Tabs shared with you (ids are for tabId):\n" + lines.joined(separator: "\n"))
    }

    /// The user's favorites and bookmarks (not a private window's), optionally only those
    /// matching words in their title, URL or folder.
    private func bookmarks(_ arguments: [String: Any]) -> ToolResult {
        let words = ((arguments["query"] as? String) ?? "").lowercased().split(separator: " ").map(String.init)
        func matches(_ bookmark: Bookmark, path: [String]) -> Bool {
            guard !words.isEmpty else { return true }
            let text = ([bookmark.title, bookmark.url.absoluteString] + path).joined(separator: " ").lowercased()
            return words.allSatisfy(text.contains)
        }
        func line(_ bookmark: Bookmark, indent: String) -> String {
            "\(indent)- \(bookmark.title) — \(bookmark.url.absoluteString)"
        }
        func tree(_ items: [BookmarkItem], path: [String], indent: String) -> [String] {
            items.flatMap { item -> [String] in
                switch item {
                case .bookmark(let bookmark):
                    return matches(bookmark, path: path) ? [line(bookmark, indent: indent)] : []
                case .folder(let folder):
                    let inside = tree(folder.items, path: path + [folder.title], indent: indent + "  ")
                    return inside.isEmpty ? [] : ["\(indent)\(folder.title)/"] + inside
                }
            }
        }
        var lines: [String] = []
        for profile in visibleProfiles {
            let favorites = profile.favorites.filter { matches($0, path: ["favorites"]) }.map { line($0, indent: "    ") }
            let marks = tree(profile.bookmarks, path: [], indent: "    ")
            guard !favorites.isEmpty || !marks.isEmpty else { continue }
            lines.append("Profile \(Self.quoted(profile.name)):")
            if !favorites.isEmpty { lines += ["  Favorites:"] + favorites }
            if !marks.isEmpty { lines += ["  Bookmarks:"] + marks }
        }
        guard !lines.isEmpty else {
            return .text(words.isEmpty ? "The user has no bookmarks." : "No bookmarks match \(Self.quoted(words.joined(separator: " "))). Try other words, or no query.")
        }
        return .text(lines.joined(separator: "\n") + "\n\nOpen one with tabs_create: its url, and the profile it's listed under (where the user is signed in).")
    }

    // MARK: - Profiles

    /// The sites a profile's favorites and bookmarks are on, favorites first: what it's for.
    private func keptSites(of profile: Profile) -> [String] {
        var seen = Set<String>()
        return Array(profile.allBookmarks.compactMap { Self.site(of: $0.url) }.filter { seen.insert($0).inserted }.prefix(10))
    }

    private static func site(of url: URL) -> String? {
        guard let host = url.host()?.lowercased() else { return nil }
        return host.hasPrefix("www.") ? String(host.dropFirst(4)) : host
    }

    /// The profiles that keep the site `text` opens (not for a search).
    private func profilesKeeping(_ text: String?) -> [Profile] {
        guard let text, case .open(let url)? = AddressResolver.suggestion(for: text), let site = Self.site(of: url) else { return [] }
        return visibleProfiles.filter { $0.allBookmarks.contains { Self.site(of: $0.url) == site } }
    }

    /// Where a new tab of Claude's opens. The profile it names; else the only one that keeps
    /// the site; else the one this session works in; else the one on show.
    private func placeForNewTab(_ name: String?, opening text: String?) throws -> (store: BrowserStore, profile: Profile, why: String) {
        let names = visibleProfiles.map { Self.quoted($0.name) }.joined(separator: ", ")
        let profile: Profile
        let why: String
        if let name = name?.trimmingCharacters(in: .whitespaces), !name.isEmpty {
            let exact = visibleProfiles.filter { $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame }
            let close = visibleProfiles.filter { $0.name.localizedCaseInsensitiveContains(name) }
            guard let match = exact.first ?? (close.count == 1 ? close.first : nil) else {
                throw ToolError("No profile named \(Self.quoted(name)) that you can use. Profiles: \(names).")
            }
            (profile, why) = (match, "")
        } else {
            let keeping = profilesKeeping(text)
            let working = visibleProfiles.first { $0 === Self.session?.profile }
            let onShow = visibleProfiles.first { $0 === frontStore?.activeProfile }
                ?? visibleProfiles.first { $0 === mainStore?.activeProfile }
            if keeping.count == 1 {
                (profile, why) = (keeping[0], "the user keeps this site there")
            } else if let working {
                (profile, why) = (working, "where you've been working")
            } else if let onShow {
                (profile, why) = (onShow, "the one the user is looking at")
            } else {
                throw ToolError("Yuri has no window you can use. Pass profile, one of: \(names).")
            }
        }
        // A window showing the profile already, so no window has to change profile.
        let ordered = NSApp.orderedWindows.filter(\.isVisible).compactMap { BrowserStore.store(for: $0) }
        let holding = (ordered + [mainStore].compactMap { $0 } + stores).filter { store in store.profiles.contains { $0 === profile } }
        guard let store = holding.first(where: { $0.activeProfile === profile && $0.window?.isVisible == true }) ?? holding.first else {
            throw ToolError("Yuri has no window open.")
        }
        return (store, profile, why)
    }

    /// Opens a tab of Claude's own. The window turns to the tab's profile the first time; once
    /// the session works there and the person went to another profile, it stays with them.
    /// The note says where the tab is, for Claude to judge.
    private func openOwnTab(url: URL?, at place: (store: BrowserStore, profile: Profile, why: String)) -> (tab: BrowserTab, note: String) {
        let (store, profile, why) = place
        // Never over a tab the user is typing a password in: the rest of it would go to this one.
        let isSigningIn = signIn.isPaused(store.selectedTab)
        let tab = store.newTab(url: url, select: !isSigningIn || profile.id != store.activeProfileID, in: profile)
        // Claude's own tabs are shared with it.
        access.setShared(true, tab: tab)
        var note = "in profile \(Self.quoted(profile.name))"
        if !why.isEmpty, visibleProfiles.count > 1 { note += " (\(why); for another profile's sign-ins, pass profile to tabs_create)" }
        if store.activeProfileID != profile.id {
            if Self.session?.profile === profile || isSigningIn {
                note += ", in the background: the user is looking at another profile"
            } else {
                store.activateProfile(profile.id)
            }
        }
        Self.session?.profile = profile
        return (tab, note)
    }

    private func createTab(_ arguments: [String: Any]) async throws -> ToolResult {
        let text = arguments["url"] as? String
        let place = try placeForNewTab(arguments["profile"] as? String, opening: text)
        let url = try text.flatMap { $0.isEmpty ? nil : try Self.url(from: $0, store: place.store) }
        let (tab, note) = openOwnTab(url: url, at: place)
        guard url != nil else {
            return .text("Opened an empty tab [\(number(of: tab))] \(note). Use navigate with tabId \(number(of: tab)) to open a page.")
        }
        return try await working(in: tab, "Opening") { [self] in
            _ = try await show(tab)
            try await waitForLoad(tab, upTo: 20)
            return .text("Opened tab [\(number(of: tab))] \(note): \(describePage(tab))")
        }
    }

    private func closeTab(_ arguments: [String: Any]) throws -> ToolResult {
        guard Self.int(arguments["tabId"]) != nil else { throw ToolError("Say which tab to close (tabId).") }
        let tab = try targetTab(arguments)
        guard let store = store(for: tab) else { throw ToolError("Yuri has no window for this tab.") }
        let number = number(of: tab)
        store.close(tab, force: true)
        return .text("Closed tab [\(number)].")
    }

    private func navigate(_ arguments: [String: Any]) async throws -> ToolResult {
        guard let target = (arguments["url"] as? String)?.trimmingCharacters(in: .whitespaces), !target.isEmpty else {
            throw ToolError("Give a url (or back, forward, reload).")
        }
        // Before a tab is opened for it.
        if case .open(let url)? = AddressResolver.suggestion(for: target), url.scheme?.lowercased() == "file" { throw ToolError(Self.localFileMessage) }
        let tab: BrowserTab
        var note = ""
        // No tab given and the user's tab isn't Claude's to use: Claude gets a tab of its own.
        if Self.int(arguments["tabId"]) == nil, !["back", "forward", "reload", "refresh"].contains(target.lowercased()),
           frontStore?.selectedTab.map(access.canSee) != true {
            let own = openOwnTab(url: nil, at: try placeForNewTab(nil, opening: target))
            tab = own.tab
            note = "Opened in a new tab of yours [\(number(of: tab))] (the user's tab isn't shared with you) \(own.note): "
        } else {
            tab = try targetTab(arguments)
            // The site's sign-in is likely in another profile.
            let keeping = profilesKeeping(target)
            if !keeping.isEmpty, !keeping.contains(where: { $0 === tab.profile }) {
                note = "(This tab is in profile \(Self.quoted(tab.profile?.name ?? "")), but the user keeps this site in \(keeping.map { Self.quoted($0.name) }.joined(separator: ", ")): if it isn't signed in here, open it there with tabs_create.) "
            }
        }
        return try await working(in: tab, "Opening") { [self] in
            switch target.lowercased() {
            case "back":
                guard tab.canGoBack else { throw ToolError("This tab has no page to go back to.") }
                tab.goBack()
            case "forward":
                guard tab.canGoForward else { throw ToolError("This tab has no page to go forward to.") }
                tab.goForward()
            case "reload", "refresh":
                tab.reload()
            default:
                guard let store = store(for: tab) else { throw ToolError("Yuri has no window for this tab.") }
                tab.load(try Self.url(from: target, store: store))
            }
            _ = try await show(tab)
            try await pause(milliseconds: 150)
            try await waitForLoad(tab, upTo: 20)
            return .text(note + describePage(tab))
        }
    }

    /// "Visit This Site Anyway" is for the person alone: nothing that could press it runs there.
    /// (What was already running when the warning came up: see BrowserTab.handleErrorPageAction.)
    private func refuseOnCertificateWarning(_ tab: BrowserTab) throws {
        if case .certificate = tab.errorPage?.kind { throw ToolError(Self.certificateMessage) }
    }

    // MARK: - Mouse, keyboard, screen

    private func computer(_ arguments: [String: Any]) async throws -> ToolResult {
        guard let action = arguments["action"] as? String else { throw ToolError("Say which action.") }
        let tab = try targetTab(arguments)
        let label = switch action {
        case "screenshot", "zoom": "Looking"
        case "type", "key": "Typing"
        case "scroll", "scroll_to": "Scrolling"
        case "wait": "Waiting"
        default: "Clicking"
        }
        if !["screenshot", "zoom", "scroll", "wait"].contains(action) { try refuseOnCertificateWarning(tab) }
        return try await working(in: tab, label) { [self] in
            let webView = try await show(tab)
            switch action {
            case "screenshot":
                return try await screenshot(of: tab, webView)
            case "left_click", "right_click", "double_click", "triple_click":
                let count = ["double_click": 2, "triple_click": 3][action] ?? 1
                return try await click(tab, webView, arguments, button: action == "right_click" ? .right : .left, count: count)
            case "hover":
                let (point, _) = try await point(arguments, in: webView)
                state.moveCursor(in: tab, to: point)
                NativeInput.move(webView, to: point)
                let css = cssPoint(point, in: webView)
                let what = try await PageAgent.string("hover", [css.x, css.y], in: webView)
                return .text("Pointer over \(what).")
            case "type":
                return try await type(arguments["text"] as? String ?? "", in: tab, webView)
            case "key":
                guard let keys = arguments["text"] as? String, !keys.isEmpty else { throw ToolError("Say which keys (text), e.g. \"Enter\" or \"cmd+a\".") }
                let unknown = await NativeInput.press(keys, in: webView)
                guard unknown.isEmpty else {
                    throw ToolError("Unknown key \(unknown.map(Self.quoted).joined(separator: ", ")). Use names like Enter, Tab, Escape, Backspace, ArrowDown, PageDown, F5, or cmd+a.")
                }
                try await settle(tab)
                return .text("Pressed \(keys).")
            case "scroll":
                return try await scroll(tab, webView, arguments)
            case "scroll_to":
                guard let ref = arguments["ref"] as? String else { throw ToolError("Say which element (ref).") }
                let what = try await PageAgent.string("scrollTo", [ref], in: webView)
                try await pause(milliseconds: 100)
                return .text("Scrolled \(what) into view.")
            case "left_click_drag":
                return try await drag(tab, webView, arguments)
            case "zoom":
                return try await zoom(webView, arguments)
            case "wait":
                let seconds = min(10, max(0, Self.double(arguments["duration"]) ?? 1))
                try await pause(milliseconds: Int(seconds * 1000))
                return .text("Waited \(seconds.formatted()) s.")
            default:
                throw ToolError("Unknown action \(Self.quoted(action)).")
            }
        }
    }

    /// Screenshot pixels per web view point: the view at its own size, made smaller to stay
    /// within what images are read at (1568 pixels on the long side, about 1.15 megapixels).
    private func screenshotScale(_ webView: WKWebView) -> CGFloat {
        let size = webView.bounds.size
        guard size.width > 0, size.height > 0 else { return 1 }
        var scale = min(1, 1568 / max(size.width, size.height))
        let area = size.width * size.height * scale * scale
        if area > 1_150_000 { scale *= sqrt(1_150_000 / area) }
        return scale
    }

    private func screenshot(of tab: BrowserTab, _ webView: WKWebView) async throws -> ToolResult {
        if webView.isLoading || !tab.hasPainted { try await waitForLoad(tab, upTo: 5) }
        let scale = screenshotScale(webView)
        let size = webView.bounds.size
        let image = try await capture(webView, rect: nil, pixelSize: CGSize(width: size.width * scale, height: size.height * scale))
        let scroll = try? await PageAgent.call("scrollState", [], in: webView) as? [String: Any]
        var text = "\(describePage(tab))\nScreenshot \(Int((size.width * scale).rounded()))×\(Int((size.height * scale).rounded())) px"
        if let y = Self.int(scroll?["y"]), let height = Self.int(scroll?["height"]), let view = Self.int(scroll?["view"]), height > view + 1 {
            text += "; scrolled \(y) of \(height - view) CSS px"
        }
        return ToolResult(content: [.text(text), .jpeg(image)])
    }

    private func capture(_ webView: WKWebView, rect: CGRect?, pixelSize: CGSize) async throws -> Data {
        let configuration = WKSnapshotConfiguration()
        if let rect { configuration.rect = rect }
        configuration.snapshotWidth = NSNumber(value: Double(pixelSize.width))
        let image = try await webView.takeSnapshot(configuration: configuration)
        let width = max(1, Int(pixelSize.width.rounded()))
        let height = max(1, Int(pixelSize.height.rounded()))
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { throw ToolError("Couldn't make the screenshot.") }
        bitmap.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        NSColor.white.setFill()
        NSRect(x: 0, y: 0, width: width, height: height).fill()
        image.draw(in: NSRect(x: 0, y: 0, width: width, height: height))
        NSGraphicsContext.restoreGraphicsState()
        guard let jpeg = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.8]) else {
            throw ToolError("Couldn't make the screenshot.")
        }
        return jpeg
    }

    /// Where an action lands, in web view points: `coordinate` (screenshot pixels) or `ref`.
    private func point(_ arguments: [String: Any], in webView: WKWebView, key: String = "coordinate") async throws -> (CGPoint, String?) {
        if key == "coordinate", let ref = arguments["ref"] as? String, !ref.isEmpty {
            guard let info = try await PageAgent.call("pointOf", [ref], in: webView) as? [String: Any],
                  let x = Self.double(info["x"]), let y = Self.double(info["y"]), let width = Self.double(info["width"]), width > 0
            else { throw ToolError("Couldn't find \(ref).") }
            let factor = webView.bounds.width / width
            var note: String?
            if let covered = info["covered"] as? String { note = "it's covered by \(covered) there" }
            return (CGPoint(x: x * factor, y: y * factor), note)
        }
        guard let pair = arguments[key] as? [Any], pair.count == 2, let x = Self.double(pair[0]), let y = Self.double(pair[1]) else {
            throw ToolError(key == "coordinate" ? "Give coordinate [x, y] (screenshot pixels) or ref." : "Give \(key) [x, y].")
        }
        let scale = screenshotScale(webView)
        let point = CGPoint(x: x / scale, y: y / scale)
        let bounds = webView.bounds
        guard bounds.contains(point) else {
            let size = "\(Int(bounds.width * scale))×\(Int(bounds.height * scale))"
            throw ToolError("[\(Int(x)), \(Int(y))] is outside the page (\(size) px). Take a new screenshot.")
        }
        return (point, nil)
    }

    private func cssPoint(_ point: CGPoint, in webView: WKWebView) -> CGPoint {
        let zoom = webView.pageZoom * webView.magnification
        return CGPoint(x: point.x / zoom, y: point.y / zoom)
    }

    private func screenshotPoint(_ point: CGPoint, in webView: WKWebView) -> String {
        let scale = screenshotScale(webView)
        return "(\(Int((point.x * scale).rounded())), \(Int((point.y * scale).rounded())))"
    }

    private func click(_ tab: BrowserTab, _ webView: WKWebView, _ arguments: [String: Any],
                       button: NativeInput.Button, count: Int) async throws -> ToolResult {
        let (point, note) = try await point(arguments, in: webView)
        let css = cssPoint(point, in: webView)
        let what = (try? await PageAgent.string("describeAt", [css.x, css.y], in: webView)) ?? "the page"
        state.moveCursor(in: tab, to: point)
        // The cursor glides there first, so the user sees where Claude is about to click.
        try await pause(milliseconds: 140)
        state.click(in: tab, at: point)
        let modifiers = Self.modifiers(arguments["modifiers"] as? String)
        await NativeInput.click(webView, at: point, button: button, count: count, modifiers: modifiers)
        let before = webView.url
        try await settle(tab)
        let verb = ["left_click": "Clicked", "right_click": "Right-clicked", "double_click": "Double-clicked", "triple_click": "Triple-clicked"][arguments["action"] as? String ?? ""] ?? "Clicked"
        var text = "\(verb) \(what) at \(screenshotPoint(point, in: webView))"
        if let note { text += " (\(note))" }
        if webView.url != before { text += ". Now on \(describePage(tab))" }
        if let dialog = state.dialogs[tab.id] {
            text += ". The page opened \(dialog.kind.article) dialog: \(Self.quoted(dialog.message)). Answer it with handle_dialog."
        }
        return .text(text)
    }

    private func type(_ text: String, in tab: BrowserTab, _ webView: WKWebView) async throws -> ToolResult {
        guard !text.isEmpty else { throw ToolError("Give the text to type.") }
        let focus = try? await PageAgent.call("focusInfo", [], in: webView) as? [String: Any]
        guard let focus, focus["editable"] as? Bool == true else {
            let what = (focus?["what"] as? String).map { "Focus is on \($0), which doesn't take text." } ?? "Nothing on the page has focus."
            throw ToolError("\(what) Click the text field first, then type.")
        }
        let lines = text.components(separatedBy: "\n")
        for (index, line) in lines.enumerated() {
            guard !state.shouldHalt, access.canSee(tab) else { throw CancellationError() }
            if index > 0 { await NativeInput.press("Enter", in: webView) }
            if !line.isEmpty { NativeInput.insert(line, into: webView) }
        }
        try await settle(tab)
        return .text("Typed \(text.count) characters into \(focus["what"] as? String ?? "the field").")
    }

    private func scroll(_ tab: BrowserTab, _ webView: WKWebView, _ arguments: [String: Any]) async throws -> ToolResult {
        let bounds = webView.bounds
        var point = CGPoint(x: bounds.midX, y: bounds.midY)
        if arguments["coordinate"] != nil || arguments["ref"] != nil {
            point = try await self.point(arguments, in: webView).0
        }
        let amount = CGFloat(max(1, min(30, Self.int(arguments["scroll_amount"]) ?? 3))) * 100
        let (dx, dy): (CGFloat, CGFloat) = switch arguments["scroll_direction"] as? String ?? "down" {
        case "up": (0, -amount)
        case "left": (-amount, 0)
        case "right": (amount, 0)
        default: (0, amount)
        }
        state.moveCursor(in: tab, to: point)
        NativeInput.move(webView, to: point)
        NativeInput.scroll(webView, at: point, dx: dx, dy: dy)
        try await pause(milliseconds: 300)
        return try await screenshot(of: tab, webView)
    }

    private func drag(_ tab: BrowserTab, _ webView: WKWebView, _ arguments: [String: Any]) async throws -> ToolResult {
        let (start, _) = try await point(arguments, in: webView, key: "start_coordinate")
        let (end, _) = try await point(arguments, in: webView, key: "coordinate")
        state.moveCursor(in: tab, to: start)
        try await pause(milliseconds: 140)
        let from = cssPoint(start, in: webView)
        let to = cssPoint(end, in: webView)
        let draggable = (try? await PageAgent.call("isDraggable", [from.x, from.y], in: webView)) as? Bool ?? false
        var text: String
        if draggable {
            state.moveCursor(in: tab, to: end)
            let what = try await PageAgent.string("dragAndDrop", [from.x, from.y, to.x, to.y], in: webView)
            text = "Dragged \(what)"
        } else {
            state.moveCursor(in: tab, to: end)
            await NativeInput.drag(webView, from: start, to: end)
            text = "Dragged from \(screenshotPoint(start, in: webView)) to \(screenshotPoint(end, in: webView))"
        }
        try await settle(tab)
        text += "."
        return .text(text)
    }

    private func zoom(_ webView: WKWebView, _ arguments: [String: Any]) async throws -> ToolResult {
        guard let region = arguments["region"] as? [Any], region.count == 4 else {
            throw ToolError("Give region [x0, y0, x1, y1] in screenshot pixels.")
        }
        let values = region.compactMap(Self.double)
        guard values.count == 4 else { throw ToolError("region needs four numbers.") }
        let scale = screenshotScale(webView)
        let rect = CGRect(x: min(values[0], values[2]) / scale, y: min(values[1], values[3]) / scale,
                          width: abs(values[2] - values[0]) / scale, height: abs(values[3] - values[1]) / scale)
            .intersection(webView.bounds)
        guard rect.width >= 4, rect.height >= 4 else { throw ToolError("That region is empty or outside the page.") }
        // Sharp: up to the screen's own pixels, within the size limit.
        let density = min(webView.window?.backingScaleFactor ?? 2, 1568 / max(rect.width, rect.height))
        let image = try await capture(webView, rect: rect, pixelSize: CGSize(width: rect.width * density, height: rect.height * density))
        return ToolResult(content: [.text("Zoomed into [\(values.map { String(Int($0)) }.joined(separator: ", "))]."), .jpeg(image)])
    }

    // MARK: - Reading the page

    /// Screenshot pixels per CSS pixel, or 0 when the page isn't on screen.
    private func factor(_ webView: WKWebView) -> Double {
        guard webView.window != nil, webView.bounds.width > 0 else { return 0 }
        return Double(webView.pageZoom * webView.magnification * screenshotScale(webView))
    }

    private func readPage(_ arguments: [String: Any]) async throws -> ToolResult {
        let tab = try targetTab(arguments)
        return try await working(in: tab, "Reading") { [self] in
            let webView = try await page(of: tab)
            let tree = try await PageAgent.string("readPage", [
                arguments["filter"] as? String ?? "all", arguments["ref_id"] as? String ?? "",
                Self.int(arguments["depth"]) ?? 30, Self.int(arguments["max_chars"]) ?? 30000, factor(webView),
            ], in: webView)
            return .text("\(describePage(tab))\(positionsNote(webView))\n\(tree)")
        }
    }

    private func positionsNote(_ webView: WKWebView) -> String {
        webView.window == nil ? "\n(The tab isn't on screen, so positions are left out; use computer once to get them.)" : ""
    }

    private func find(_ arguments: [String: Any]) async throws -> ToolResult {
        guard let query = arguments["query"] as? String, !query.isEmpty else { throw ToolError("Say what to find (query).") }
        let tab = try targetTab(arguments)
        return try await working(in: tab, "Reading") { [self] in
            let webView = try await page(of: tab)
            let found = try await PageAgent.string("find", [query, factor(webView)], in: webView)
            return .text(found + positionsNote(webView))
        }
    }

    private func formInput(_ arguments: [String: Any]) async throws -> ToolResult {
        guard let ref = arguments["ref"] as? String else { throw ToolError("Say which field (ref).") }
        guard let value = arguments["value"] else { throw ToolError("Give the value.") }
        let tab = try targetTab(arguments)
        try refuseOnCertificateWarning(tab)
        return try await working(in: tab, "Typing") { [self] in
            let webView = try await show(tab)
            if let info = try? await PageAgent.call("pointOf", [ref], in: webView) as? [String: Any],
               let x = Self.double(info["x"]), let y = Self.double(info["y"]), let width = Self.double(info["width"]), width > 0 {
                let factor = webView.bounds.width / width
                state.moveCursor(in: tab, to: CGPoint(x: x * factor, y: y * factor))
            }
            let done = try await PageAgent.string("setValue", [ref, value], in: webView)
            return .text(done + ".")
        }
    }

    private func pageText(_ arguments: [String: Any]) async throws -> ToolResult {
        let tab = try targetTab(arguments)
        return try await working(in: tab, "Reading") { [self] in
            let webView = try await page(of: tab)
            let text = try await PageAgent.string("pageText", [Self.int(arguments["max_chars"]) ?? 30000], in: webView)
            return .text("\(describePage(tab))\n\n\(text)")
        }
    }

    private func runJavaScript(_ arguments: [String: Any]) async throws -> ToolResult {
        guard let code = arguments["text"] as? String, !code.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw ToolError("Give the code (text).")
        }
        let tab = try targetTab(arguments)
        try refuseOnCertificateWarning(tab)
        return try await working(in: tab, "Running script") { [self] in
            let webView = try await page(of: tab)
            let body = try JavaScriptBody.make(from: code)
            let gate = try await signIn.gateForScript(in: tab)
            do {
                let value = try await webView.callAsyncJavaScript(JavaScriptBody.gated(body, by: gate), arguments: [:], in: nil, contentWorld: .page)
                let text = value as? String ?? "undefined"
                return .text(text.count > 30000 ? String(text.prefix(30000)) + "\n… (cut short)" : text)
            } catch {
                if Self.describe(error).contains(gate) {
                    try await signIn.inspect(tab)
                    throw ToolError("The page changed just before the script ran, so it didn't. Look at the page and try again.")
                }
                throw ToolError("The script threw: \(Self.describe(error))")
            }
        }
    }

    // MARK: - Console and network

    struct ConsoleEntry { let time: Date; let message: String }
    struct RequestEntry {
        let id: UInt64
        let method: String
        let url: String
        let type: String
        let start: Date
        var status: Int?
        var end: Date?
        var error: String?
    }

    private var consoleLogs: [UUID: [ConsoleEntry]] = [:]
    private var requestLogs: [UUID: [RequestEntry]] = [:]
    private var requestRecorders: [UUID: RequestRecorder] = [:]

    /// Every tab's console, so messages from before Claude looked are there too.
    func recordConsole(_ message: String, in tab: BrowserTab) {
        // Nothing is kept from tabs not shared with Claude, or while the user signs in.
        guard access.canSee(tab), !signIn.holds(tab) else { return }
        var log = consoleLogs[tab.id] ?? []
        log.append(ConsoleEntry(time: Date(), message: message))
        if log.count > 1000 { log.removeFirst(log.count - 1000) }
        consoleLogs[tab.id] = log
    }

    /// Requests are recorded once Claude works in a tab (WebKit reports them only to a page
    /// that asks: not public API, `_setResourceLoadDelegate:`).
    private func startRecordingRequests(_ tab: BrowserTab) {
        guard let webView = tab.loadedWebView else { return }
        let recorder = requestRecorders[tab.id] ?? RequestRecorder(tabID: tab.id)
        requestRecorders[tab.id] = recorder
        let getter = NSSelectorFromString("_resourceLoadDelegate")
        let setter = NSSelectorFromString("_setResourceLoadDelegate:")
        guard webView.responds(to: setter) else { return }
        if webView.responds(to: getter), webView.perform(getter)?.takeUnretainedValue() === recorder { return }
        webView.perform(setter, with: recorder)
    }

    fileprivate func recordRequest(_ tabID: UUID, update: (inout [RequestEntry]) -> Void) {
        var log = requestLogs[tabID] ?? []
        update(&log)
        if log.count > 1000 { log.removeFirst(log.count - 1000) }
        requestLogs[tabID] = log
    }

    private func consoleMessages(_ arguments: [String: Any]) throws -> ToolResult {
        let tab = try targetTab(arguments)
        var entries = consoleLogs[tab.id] ?? []
        if let pattern = arguments["pattern"] as? String, !pattern.isEmpty {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                throw ToolError("pattern isn't a valid regular expression.")
            }
            entries = entries.filter { regex.firstMatch(in: $0.message, range: NSRange($0.message.startIndex..., in: $0.message)) != nil }
        }
        let limit = max(1, Self.int(arguments["limit"]) ?? 100)
        let shown = entries.suffix(limit)
        if arguments["clear"] as? Bool == true { consoleLogs[tab.id] = [] }
        guard !shown.isEmpty else { return .text("No console messages\(arguments["pattern"] != nil ? " match" : " yet").") }
        let formatter = Self.timeFormatter
        let lines = shown.map { "[\(formatter.string(from: $0.time))] \($0.message.count > 2000 ? String($0.message.prefix(2000)) + "…" : $0.message)" }
        let skipped = entries.count - shown.count
        return .text((skipped > 0 ? "(\(skipped) older messages not shown)\n" : "") + lines.joined(separator: "\n"))
    }

    private func networkRequests(_ arguments: [String: Any]) throws -> ToolResult {
        let tab = try targetTab(arguments)
        startRecordingRequests(tab)
        var entries = requestLogs[tab.id] ?? []
        if let pattern = arguments["url_pattern"] as? String, !pattern.isEmpty {
            entries = entries.filter { $0.url.localizedCaseInsensitiveContains(pattern) }
        }
        let limit = max(1, Self.int(arguments["limit"]) ?? 100)
        let shown = entries.suffix(limit)
        if arguments["clear"] as? Bool == true { requestLogs[tab.id] = [] }
        guard !shown.isEmpty else {
            return .text("No requests recorded\(arguments["url_pattern"] != nil ? " match" : " yet"). Recording starts when you first act in a tab; reload to see the page's own.")
        }
        let lines = shown.map { entry -> String in
            let outcome = entry.error.map { "failed (\($0))" } ?? entry.status.map(String.init) ?? "pending"
            let duration = entry.end.map { " \(Int($0.timeIntervalSince(entry.start) * 1000)) ms" } ?? ""
            let url = entry.url.count > 300 ? String(entry.url.prefix(300)) + "…" : entry.url
            return "\(entry.method) \(url) — \(entry.type), \(outcome)\(duration)"
        }
        let skipped = entries.count - shown.count
        return .text((skipped > 0 ? "(\(skipped) older requests not shown)\n" : "") + lines.joined(separator: "\n"))
    }

    // MARK: - Window, files, dialogs

    private func resizeWindow(_ arguments: [String: Any]) async throws -> ToolResult {
        guard let width = Self.int(arguments["width"]), let height = Self.int(arguments["height"]), width >= 300, height >= 200 else {
            throw ToolError("Give width and height (at least 300 × 200).")
        }
        let tab = try targetTab(arguments)
        return try await working(in: tab, "Resizing") { [self] in
            let webView = try await show(tab)
            guard let window = webView.window else { throw ToolError("This tab has no window.") }
            var frame = window.frame
            frame.origin.y += frame.height - CGFloat(height)
            frame.size = CGSize(width: width, height: height)
            window.setFrame(frame, display: true, animate: false)
            try await pause(milliseconds: 200)
            let size = webView.bounds.size
            return .text("Window is \(width)×\(height); the page area is \(Int(size.width))×\(Int(size.height)) points.")
        }
    }

    private func uploadFiles(_ arguments: [String: Any]) async throws -> ToolResult {
        guard let paths = arguments["paths"] as? [String], !paths.isEmpty else { throw ToolError("Give the files (paths).") }
        let urls = paths.map { URL(fileURLWithPath: ($0 as NSString).expandingTildeInPath) }
        if let missing = urls.first(where: { !FileManager.default.isReadableFile(atPath: $0.path) }) {
            throw ToolError("Can't read \(missing.path).")
        }
        let tab = try targetTab(arguments)
        try refuseOnCertificateWarning(tab)
        return try await working(in: tab, "Choosing files") { [self] in
            let webView = try await show(tab)
            let (point, _) = try await point(arguments, in: webView)
            var answered = false
            state.pendingUploads[tab.id] = urls
            state.uploadAnswered[tab.id] = { answered = true }
            defer {
                state.pendingUploads[tab.id] = nil
                state.uploadAnswered[tab.id] = nil
            }
            state.click(in: tab, at: point)
            await NativeInput.click(webView, at: point)
            for _ in 0..<30 where !answered { try await pause(milliseconds: 100) }
            guard answered else {
                throw ToolError("Clicking there didn't open a file chooser. Point at the file input or its upload button.")
            }
            try await settle(tab)
            return .text("Chose \(urls.map(\.lastPathComponent).joined(separator: ", ")).")
        }
    }

    private func handleDialog(_ arguments: [String: Any]) throws -> ToolResult {
        let tab = try targetTab(arguments)
        guard let dialog = state.dialogs[tab.id] else { throw ToolError("No dialog is open in this tab.") }
        let accept = (arguments["action"] as? String) != "dismiss"
        dialog.answer(accept, arguments["text"] as? String)
        state.dialogs[tab.id] = nil
        return .text("\(accept ? "Accepted" : "Dismissed") the \(dialog.kind.rawValue) dialog.")
    }

    // MARK: - Waiting

    /// Throws once the user pressed Stop or the call was cancelled.
    private func pause(milliseconds: Int) async throws {
        var remaining = milliseconds
        repeat {
            let step = min(remaining, 100)
            try await Task.sleep(for: .milliseconds(step))
            if state.shouldHalt { throw CancellationError() }
            remaining -= step
        } while remaining > 0
    }

    /// Waits for the page to load and, the first time, to draw. (The web view's own flag: the
    /// tab's copy follows it a moment later.)
    private func waitForLoad(_ tab: BrowserTab, upTo seconds: Double) async throws {
        guard let webView = tab.loadedWebView else { return }
        let deadline = Date().addingTimeInterval(seconds)
        while webView.isLoading, Date() < deadline {
            try await pause(milliseconds: 100)
        }
        let paintDeadline = Date().addingTimeInterval(1.5)
        while !tab.hasPainted, webView.window != nil, Date() < paintDeadline {
            try await pause(milliseconds: 50)
        }
    }

    /// After an action: a moment for the page to react, longer if it started loading a page.
    private func settle(_ tab: BrowserTab) async throws {
        try await pause(milliseconds: 150)
        if tab.loadedWebView?.isLoading == true { try await waitForLoad(tab, upTo: 8) }
    }

    private func describePage(_ tab: BrowserTab) -> String {
        if !access.canSee(tab) { return "a tab that isn't shared with you" }
        var text = "\(Self.quoted(tab.displayTitle)) — \(tab.url?.absoluteString ?? "")"
        if tab.isLoading { text += " (still loading)" }
        if let error = tab.errorPage { text += " — couldn't open: \(error.url.absoluteString)" }
        return text
    }

    // MARK: - Helpers

    /// What the address bar would open for the text: a URL, or a search.
    private static func url(from text: String, store: BrowserStore) throws -> URL {
        switch AddressResolver.suggestion(for: text) {
        case .open(let url):
            guard url.scheme?.lowercased() != "file" else { throw ToolError(localFileMessage) }
            return url
        case .search(_, let url): return url
        case nil: throw ToolError("Couldn't make a URL of \(quoted(text)).")
        }
    }

    private static func modifiers(_ text: String?) -> NSEvent.ModifierFlags {
        var flags: NSEvent.ModifierFlags = []
        for part in (text ?? "").lowercased().split(whereSeparator: { "+ ,".contains($0) }) {
            switch part {
            case "cmd", "command", "meta": flags.insert(.command)
            case "shift": flags.insert(.shift)
            case "alt", "option", "opt": flags.insert(.option)
            case "ctrl", "control": flags.insert(.control)
            default: break
            }
        }
        return flags
    }

    static func int(_ value: Any?) -> Int? {
        switch value {
        case let number as NSNumber: number.intValue
        case let text as String: Int(text)
        default: nil
        }
    }

    static func double(_ value: Any?) -> Double? {
        switch value {
        case let number as NSNumber: number.doubleValue
        case let text as String: Double(text)
        default: nil
        }
    }

    static func quoted(_ text: String) -> String { "“\(text)”" }

    private static let timeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    /// A script error's own message rather than WebKit's "A JavaScript exception occurred".
    static func describe(_ error: Error) -> String {
        let info = (error as NSError).userInfo
        if let message = info["WKJavaScriptExceptionMessage"] as? String {
            return message
        }
        return error.localizedDescription
    }
}

/// Receives the page's requests from WebKit for one tab (not public API: _WKResourceLoadDelegate).
final class RequestRecorder: NSObject {
    let tabID: UUID
    init(tabID: UUID) { self.tabID = tabID }

    private static let types = [0: "manifest", 1: "beacon", 2: "csp-report", 3: "document", 4: "image", 5: "fetch",
                                6: "font", 7: "media", 8: "object", 9: "ping", 10: "script", 11: "stylesheet",
                                12: "xhr", 13: "xslt"]

    private static func loadID(_ load: NSObject) -> UInt64 {
        (load.value(forKey: "resourceLoadID") as? NSNumber)?.uint64Value ?? 0
    }

    @objc(webView:resourceLoad:didSendRequest:)
    func didSend(_ webView: WKWebView, resourceLoad: NSObject, request: URLRequest) {
        let id = Self.loadID(resourceLoad)
        let type = Self.types[(resourceLoad.value(forKey: "resourceType") as? NSNumber)?.intValue ?? -1] ?? "other"
        let entry = AutomationTools.RequestEntry(id: id, method: request.httpMethod ?? "GET",
                                                 url: request.url?.absoluteString ?? "", type: type, start: Date())
        let tabID = self.tabID
        MainActor.assumeIsolated {
            // Nothing is kept from tabs not shared with Claude, or while the user signs in.
            if let tab = BrowserTab.owner(of: webView), !ClaudeAccess.shared.canSee(tab) || SignInGuard.shared.holds(tab) { return }
            AutomationTools.shared.recordRequest(tabID) { $0.append(entry) }
        }
    }

    @objc(webView:resourceLoad:didReceiveResponse:)
    func didReceive(_ webView: WKWebView, resourceLoad: NSObject, response: URLResponse) {
        let id = Self.loadID(resourceLoad)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 200
        let tabID = self.tabID
        MainActor.assumeIsolated {
            AutomationTools.shared.recordRequest(tabID) { log in
                if let index = log.lastIndex(where: { $0.id == id }) { log[index].status = status }
            }
        }
    }

    @objc(webView:resourceLoad:didCompleteWithError:response:)
    func didComplete(_ webView: WKWebView, resourceLoad: NSObject, error: NSError?, response: URLResponse?) {
        let id = Self.loadID(resourceLoad)
        let status = (response as? HTTPURLResponse)?.statusCode
        let failure = error?.localizedDescription
        let tabID = self.tabID
        MainActor.assumeIsolated {
            AutomationTools.shared.recordRequest(tabID) { log in
                guard let index = log.lastIndex(where: { $0.id == id }) else { return }
                log[index].end = Date()
                if let status { log[index].status = status }
                log[index].error = failure
            }
        }
    }
}

/// Turns Claude's snippet into the body of an async function: the last expression's value is
/// returned (awaited), as in a console. Syntax is checked here with JavaScriptCore before
/// anything runs in the page, so a wrong guess never runs code twice.
enum JavaScriptBody {
    static func make(from code: String) throws -> String {
        let candidates = bodies(for: code)
        guard let body = candidates.first(where: isValidAsyncBody) else {
            let message = syntaxError(in: "(async () => {\n\(code)\n})") ?? "syntax error"
            throw ToolError("The code doesn't parse: \(message)")
        }
        return wrapper(body)
    }

    /// The script asks as it starts whether it may run (see SignInScript.arm): not if a password
    /// was filled in since Yuri looked, and not on another page than the one Yuri looked at.
    static func gated(_ body: String, by gate: String) -> String {
        "if (EventTarget.prototype.dispatchEvent.call(document, new CustomEvent('\(gate)', { cancelable: true }))) throw new Error('\(gate)');\n" + body
    }

    /// Ways to return the last expression, most likely first.
    private static func bodies(for code: String) -> [String] {
        // A trailing semicolon would end the returned expression early.
        var code = code
        while let last = code.last, last.isWhitespace || last == ";" { code.removeLast() }
        var result = ["return (\n\(code)\n);"]
        for split in topLevelStatementStarts(in: code).reversed() {
            let head = String(code[..<split])
            let tail = String(code[split...])
            guard !tail.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { continue }
            result.append("\(head)\nreturn (\n\(tail)\n);")
        }
        result.append(code)
        return result
    }

    /// Positions after `;` or a newline outside brackets, strings and comments.
    private static func topLevelStatementStarts(in code: String) -> [String.Index] {
        var starts: [String.Index] = []
        var depth = 0
        var index = code.startIndex
        var quote: Character?
        var lineComment = false
        var blockComment = false
        var previous: Character = " "
        while index < code.endIndex {
            let character = code[index]
            let next = code.index(after: index)
            if lineComment {
                if character == "\n" { lineComment = false; if depth == 0 { starts.append(next) } }
            } else if blockComment {
                if previous == "*" && character == "/" { blockComment = false }
            } else if let open = quote {
                if character == "\\" { index = next < code.endIndex ? code.index(after: next) : next; previous = " "; continue }
                if character == open { quote = nil }
            } else {
                switch character {
                case "\"", "'", "`": quote = character
                case "/" where previous == "/": lineComment = true
                case "*" where previous == "/": blockComment = true
                case "(", "[", "{": depth += 1
                case ")", "]", "}": depth = max(0, depth - 1)
                case ";", "\n": if depth == 0 { starts.append(next) }
                default: break
                }
            }
            previous = character
            index = next
        }
        return starts
    }

    private static func isValidAsyncBody(_ body: String) -> Bool {
        syntaxError(in: "(async () => {\n\(body)\n})") == nil
    }

    private static func syntaxError(in script: String) -> String? {
        let context = JSGlobalContextCreate(nil)
        defer { JSGlobalContextRelease(context) }
        let source = JSStringCreateWithCFString(script as CFString)
        defer { JSStringRelease(source) }
        var exception: JSValueRef?
        if JSCheckScriptSyntax(context, source, nil, 1, &exception) { return nil }
        guard let exception, let text = JSValueToStringCopy(context, exception, nil) else { return "syntax error" }
        defer { JSStringRelease(text) }
        return JSStringCopyCFString(nil, text) as String
    }

    /// Runs the body, then turns its value into readable text inside the page.
    private static func wrapper(_ body: String) -> String {
        """
        const __yuriValue = await (async () => {
        \(body)
        })();
        const __yuriText = (value) => {
          if (value === undefined) return 'undefined';
          if (typeof value === 'string') return value;
          if (typeof value === 'function') return 'function ' + (value.name || '(anonymous)');
          if (typeof value === 'symbol' || typeof value === 'bigint') return String(value);
          if (value instanceof Element) {
            const html = value.outerHTML;
            return html.length > 2000 ? html.slice(0, 2000) + '…' : html;
          }
          if (value instanceof NodeList || value instanceof HTMLCollection) value = Array.from(value);
          const seen = new WeakSet();
          try {
            return JSON.stringify(value, (key, item) => {
              if (typeof item === 'bigint') return String(item);
              if (typeof item === 'function') return '[function]';
              if (item instanceof Element) return '<' + item.tagName.toLowerCase() + (item.id ? '#' + item.id : '') + '>';
              if (item && typeof item === 'object') { if (seen.has(item)) return '[circular]'; seen.add(item); }
              return item;
            }, 2) ?? String(value);
          } catch (error) { return String(value); }
        };
        return __yuriText(__yuriValue);
        """
    }
}
