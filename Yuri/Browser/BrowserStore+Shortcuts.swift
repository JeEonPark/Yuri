import SwiftUI
import WebKit
import UniformTypeIdentifiers

/// What undo actions for one closed tab are registered with (so ⇧⌘T can withdraw them).
final class ClosedTabToken {}

/// A closed tab, kept so ⌘⇧T (or ⌘Z) can bring it back with its history.
struct ClosedTab {
    let token = ClosedTabToken()
    let url: URL
    let title: String
    let faviconURL: URL?
    /// Where it sat in the profile's tabs.
    let index: Int
    let bookmarkID: UUID?
    /// The web view's back/forward list and scroll position.
    let interactionState: Any?
}

/// The standard browser shortcuts (Chrome/Safari): reopen closed tab, find, zoom, print…
extension BrowserStore {
    static let closedTabLimit = 25
    static let zoomSteps: [Double] = [0.5, 0.67, 0.75, 0.8, 0.9, 1, 1.1, 1.25, 1.5, 1.75, 2, 2.5, 3]

    // MARK: - Closed tabs

    /// Remembers a tab that is being closed (called before its web view goes away).
    func rememberClosedTab(_ tab: BrowserTab, at index: Int, in profile: Profile) {
        guard tab.hasContent, let url = tab.url else { return }
        let closed = ClosedTab(
            url: url, title: tab.title, faviconURL: tab.faviconURL, index: index,
            bookmarkID: tab.bookmarkID, interactionState: tab.loadedWebView?.interactionState
        )
        profile.closedTabs.append(closed)
        if profile.closedTabs.count > Self.closedTabLimit {
            let dropped = profile.closedTabs.prefix(profile.closedTabs.count - Self.closedTabLimit)
            for old in dropped { tabUndo.removeAllActions(withTarget: old.token) }
            profile.closedTabs.removeFirst(dropped.count)
        }
        // ⌘Z brings it back (Arc): newest first, along with whatever else was done.
        keepUndoTarget(closed.token)
        tabUndo.registerUndo(withTarget: closed.token) { [weak self, weak profile] _ in
            MainActor.assumeIsolated {
                guard let self, let profile else { return }
                self.reopen(closed, in: profile)
            }
        }
        tabUndo.setActionName("Close Tab")
        tabUndoChanged = Date()
    }

    /// Keeps an undo target alive while `tabUndo` may still use it; the oldest go (with their
    /// actions) past a couple hundred.
    private func keepUndoTarget(_ token: ClosedTabToken) {
        if !tabUndoTargets.contains(where: { $0 === token }) { tabUndoTargets.append(token) }
        let excess = tabUndoTargets.count - 200
        if excess > 0 {
            for old in tabUndoTargets.prefix(excess) { tabUndo.removeAllActions(withTarget: old) }
            tabUndoTargets.removeFirst(excess)
        }
    }

    /// ⌘⇧T: reopens the active profile's most recently closed tab where it was, with its history.
    /// A bookmark's tab goes back to its bookmark if that still exists.
    @discardableResult
    func reopenClosedTab() -> Bool {
        guard let closed = activeProfile.closedTabs.last else { return false }
        // Its ⌘Z is used up, in whichever window it was closed.
        for store in windowStores { store.tabUndo.removeAllActions(withTarget: closed.token) }
        return reopen(closed, in: activeProfile)
    }

    /// Reopens one closed tab (⇧⌘T, or ⌘Z of its closing). Undoing that (⇧⌘Z) closes it again.
    @discardableResult
    func reopen(_ closed: ClosedTab, in profile: Profile) -> Bool {
        guard let index = profile.closedTabs.lastIndex(where: { $0.token === closed.token }) else { return false }
        profile.closedTabs.remove(at: index)
        let tab = BrowserTab(store: self, profile: profile, url: closed.url, title: closed.title, faviconURL: closed.faviconURL)
        if tabUndo.isUndoing {
            // ⇧⌘Z closes this very tab again.
            keepUndoTarget(closed.token)
            tabUndo.registerUndo(withTarget: closed.token) { [weak self, weak tab] _ in
                MainActor.assumeIsolated {
                    guard let self, let tab, tab.profile?.tabs.contains(where: { $0 === tab }) == true else { return }
                    self.close(tab, force: true)
                }
            }
            tabUndo.setActionName("Close Tab")
        }
        tabUndoChanged = Date()
        if let bookmarkID = closed.bookmarkID, profile.bookmark(withID: bookmarkID) != nil,
           profile.liveTab(for: bookmarkID) == nil {
            tab.bookmarkID = bookmarkID
        }
        tab.pendingInteractionState = closed.interactionState
        profile.tabs.insert(tab, at: min(closed.index, profile.tabs.count))
        extensions.tabOpened(tab)
        select(tab)
        return true
    }

    // MARK: - Focus

    /// The page has keyboard focus (so page-first shortcuts go to it).
    func webViewHasFocus(in window: NSWindow?) -> Bool {
        guard let view = window?.firstResponder as? NSView, let webView = selectedTab?.loadedWebView else { return false }
        return view === webView || view.isDescendant(of: webView)
    }

    /// A native text field (address bar, palette, find, rename) is being edited.
    func textFieldHasFocus(in window: NSWindow?) -> Bool {
        window?.firstResponder is NSText
    }

    // MARK: - Page-first shortcuts

    /// Runs a shortcut the page let through (or that was pressed outside the page).
    @discardableResult
    func perform(_ shortcut: PageShortcut, editingText: Bool) -> Bool {
        switch shortcut {
        case .find:
            // Neither may keep the keyboard (or cover the find bar).
            dismissCommandBar()
            dismissHistory()
            find.show()
        case .findNext: find.next()
        case .findPrevious: find.previous()
        case .useSelectionForFind: Task { await find.useSelection() }
        case .save: savePage()
        case .print: printPage()
        case .zoomIn, .zoomInShifted: zoom(by: 1)
        case .zoomOut: zoom(by: -1)
        case .actualSize: zoom(by: 0)
        case .bookmark: toggleBookmarkForSelectedTab()
        case .back, .backArrow: selectedTab?.goBack()
        case .forward, .forwardArrow: selectedTab?.goForward()
        case .copyLink: copyCurrentLink()
        case .inspectElement: showWebInspector(.inspectElement)
        }
        return true
    }

    /// A shortcut in a tab that isn't on show (see AutomationStage). Finding, printing, saving and
    /// the inspector need a window the person sees: not there.
    func performOffScreen(_ shortcut: PageShortcut, tab: BrowserTab) {
        switch shortcut {
        case .zoomIn, .zoomInShifted: zoom(by: 1, tab: tab)
        case .zoomOut: zoom(by: -1, tab: tab)
        case .actualSize: zoom(by: 0, tab: tab)
        case .bookmark: toggleBookmark(for: tab)
        case .back, .backArrow: tab.goBack()
        case .forward, .forwardArrow: tab.goForward()
        case .copyLink: copyCurrentLink(tab: tab)
        case .find, .findNext, .findPrevious, .useSelectionForFind, .save, .print, .inspectElement: break
        }
    }

    // MARK: - Page actions

    // The page actions below act on the window's current tab, or on `tab` (a mini window's).

    /// ⌘⇧R: reload without using the cache.
    func reloadIgnoringCache(tab: BrowserTab? = nil) {
        (tab ?? selectedTab)?.loadedWebView?.reloadFromOrigin()
    }

    /// ⌘.: stop loading.
    func stopLoading(tab: BrowserTab? = nil) {
        (tab ?? selectedTab)?.loadedWebView?.stopLoading()
    }

    /// ⌘+ / ⌘− / ⌘0. Zoom is remembered per site, like Chrome, and applies to its open tabs.
    func zoom(by direction: Int, tab: BrowserTab? = nil) {
        let isOwnTab = tab == nil
        guard let tab = tab ?? selectedTab, let webView = tab.loadedWebView, let host = tab.url?.host() else { return }
        // ⌘0 also undoes a trackpad pinch (or smart zoom): that zoom enlarges the page as a
        // picture, which leaves canvas-drawn pages (Google Sheets, maps) blurry.
        if direction == 0, abs(webView.magnification - 1) > 0.001 {
            webView.setMagnification(1, centeredAt: NSPoint(x: webView.bounds.midX, y: webView.bounds.midY))
        }
        let current = webView.pageZoom
        let level: Double = switch direction {
        case 0: settings.pageZoom
        case 1...: Self.zoomSteps.first { $0 > current + 0.001 } ?? Self.zoomSteps[Self.zoomSteps.count - 1]
        default: Self.zoomSteps.last { $0 < current - 0.001 } ?? Self.zoomSteps[0]
        }
        settings.setZoom(level, forHost: host)
        webView.pageZoom = level
        for other in profiles.flatMap(\.tabs) where other.url?.host() == host {
            other.loadedWebView?.pageZoom = level
        }
        if isOwnTab { showToast("\(Int((level * 100).rounded()))%") }
    }

    /// ⌘⇧C: copies the page's address (Arc).
    func copyCurrentLink(tab: BrowserTab? = nil) {
        guard let url = (tab ?? selectedTab)?.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        if tab == nil { showToast("Link copied") }
    }

    /// ⌘P.
    func printPage(tab: BrowserTab? = nil) {
        guard let webView = (tab ?? selectedTab)?.loadedWebView, let window = webView.window else { return }
        let operation = webView.printOperation(with: NSPrintInfo.shared)
        // Without a frame WebKit prints blank pages.
        operation.view?.frame = webView.bounds
        operation.runModal(for: window, delegate: nil, didRun: nil, contextInfo: nil)
    }

    /// ⌘S: saves the page as a web archive.
    func savePage(tab: BrowserTab? = nil) {
        guard let tab = tab ?? selectedTab, let webView = tab.loadedWebView, let window = webView.window else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.webArchive]
        let name = tab.displayTitle.replacingOccurrences(of: "/", with: "-").replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = String(name.prefix(120))
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            webView.createWebArchiveData { result in
                if case .success(let data) = result {
                    try? data.write(to: url, options: .atomic)
                }
            }
        }
    }

    enum InspectorPane {
        case inspector, console, inspectElement
    }

    /// ⌘⌥I / ⌘⌥J / ⌘⌥C: Web Inspector (the page is inspectable).
    func showWebInspector(_ pane: InspectorPane, tab: BrowserTab? = nil) {
        // WKWebView has no public API to open its inspector; this is WebKit's own entry point,
        // guarded so a missing method does nothing.
        guard let webView = (tab ?? selectedTab)?.loadedWebView,
              webView.responds(to: NSSelectorFromString("_inspector")),
              let inspector = webView.value(forKey: "_inspector") as? NSObject else { return }
        let selector = switch pane {
        case .inspector: "show"
        case .console: "showConsole"
        case .inspectElement: "show"
        }
        if inspector.responds(to: NSSelectorFromString(selector)) {
            inspector.perform(NSSelectorFromString(selector))
        }
        if pane == .inspectElement, inspector.responds(to: NSSelectorFromString("toggleElementSelection")) {
            inspector.perform(NSSelectorFromString("toggleElementSelection"))
        }
    }

    /// ⌘⇧⌫ (Chrome: Clear Browsing Data): opens Settings → Privacy.
    func openPrivacySettings() {
        // Settings belong to the main window's store; a private window has nothing kept to
        // clear, so it opens the pane on the main window's profile.
        let main = isPrivate ? BrowserStore.liveStores.first { !$0.isPrivate && $0.primary == nil } : (primary ?? self)
        guard let main else { return }
        main.settings.pane = .privacy
        if !isPrivate { main.settings.privacyProfileRequest = activeProfileID }
        (openSettings ?? main.openSettings)?()
    }

    // MARK: - Toast

    /// A short message over the page ("Link copied", "125%").
    func showToast(_ text: String) {
        withAnimation(.smooth(duration: 0.15)) { toast = text }
        toastTask?.cancel()
        toastTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1.2))
            guard !Task.isCancelled else { return }
            withAnimation(.smooth(duration: 0.15)) { self?.toast = nil }
        }
    }
}
