import AppKit
import WebKit

/// The page's web view: Yuri's items in the right-click menu, and undo as in Arc.
///
/// Undo (⌘Z, Edit → Undo) takes back the newest thing done: typing in this page, or closing a
/// tab in this window. Each page keeps its own history (WebKit records edits in the view's
/// undo manager), so typing in one tab is never undone from another; closed tabs are in the
/// window's (BrowserStore.tabUndo).
final class YuriWebView: WKWebView {
    /// This page's undo history (read by tests).
    private(set) var pageUndo = UndoManager()
    /// When the page's history last changed (typing, or an undo/redo of it).
    private(set) var pageChanged = Date.distantPast
    private var observers: [NSObjectProtocol] = []

    override init(frame: CGRect, configuration: WKWebViewConfiguration) {
        super.init(frame: frame, configuration: configuration)
        // An edit opens an undo group (its close can come later); undo and redo change it too.
        let names: [Notification.Name] = [
            .NSUndoManagerDidOpenUndoGroup, .NSUndoManagerDidCloseUndoGroup,
            .NSUndoManagerDidUndoChange, .NSUndoManagerDidRedoChange,
        ]
        observers = names.map { name in
            NotificationCenter.default.addObserver(forName: name, object: pageUndo, queue: nil) { [weak self] _ in
                self?.pageChanged = Date()
            }
        }
    }

    required init?(coder: NSCoder) { fatalError("not used") }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
    }

    override var undoManager: UndoManager? { pageUndo }

    /// Claude's right click (NativeInput): the page gets its contextmenu event, but the menu
    /// itself, which would hold the app until dismissed, closes at once.
    var suppressesNextContextMenu = false

    /// Claude's key presses go straight to the page, not through the input method: a Korean or
    /// Japanese input source would turn "j" into its own character (see NativeInput.press).
    private var inputMethodBypassedUntil = Date.distantPast

    func bypassesInputMethod(for duration: Duration) {
        let seconds = Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        inputMethodBypassedUntil = Date().addingTimeInterval(seconds)
    }

    override var inputContext: NSTextInputContext? {
        Date() < inputMethodBypassedUntil ? nil : super.inputContext
    }

    /// Claude stops before the page gets what the person types in a password field, and a page
    /// being replaced for a sign-in gets no more of it (see SignInGuard).
    override func keyDown(with event: NSEvent) {
        guard MainActor.assumeIsolated({ NativeInput.isPressing || SignInGuard.shared.userWillType(event, in: self) }) else { return }
        super.keyDown(with: event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "v", window?.firstResponder === self,
           !MainActor.assumeIsolated({ SignInGuard.shared.userWillType(event, in: self) }) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        guard MainActor.assumeIsolated({ SignInGuard.shared.userMayClick(in: self) }) else { return }
        super.mouseDown(with: event)
    }

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        if suppressesNextContextMenu {
            suppressesNextContextMenu = false
            menu.cancelTrackingWithoutAnimation()
            RunLoop.main.perform(inModes: [.eventTracking, .default]) { menu.cancelTrackingWithoutAnimation() }
            return
        }
        super.willOpenMenu(menu, with: event)
        MainActor.assumeIsolated {
            if let tab = BrowserTab.owner(of: self) { PageContextMenu.customize(menu, for: tab) }
        }
    }

    /// Whether ⌘Z goes to the window's closed tabs rather than the page: only when that is
    /// newer. (A mini window has no closed tabs: always the page.)
    private func prefersTabs(redo: Bool) -> Bool {
        MainActor.assumeIsolated {
            guard let store = BrowserStore.store(for: window) else { return false }
            let tabs = store.tabUndo
            let canTabs = redo ? tabs.canRedo : tabs.canUndo
            let canPage = redo ? pageUndo.canRedo : pageUndo.canUndo
            return canTabs && (!canPage || store.tabUndoChanged > pageChanged)
        }
    }

    @objc func undo(_ sender: Any?) {
        if prefersTabs(redo: false) {
            MainActor.assumeIsolated { BrowserStore.store(for: window)?.tabUndo.undo() }
        } else if pageUndo.canUndo {
            pageUndo.undo()
        }
    }

    @objc func redo(_ sender: Any?) {
        if prefersTabs(redo: true) {
            MainActor.assumeIsolated { BrowserStore.store(for: window)?.tabUndo.redo() }
        } else if pageUndo.canRedo {
            pageUndo.redo()
        }
    }

    override func validateUserInterfaceItem(_ item: any NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case Selector(("undo:")): return pageUndo.canUndo || prefersTabs(redo: false)
        case Selector(("redo:")): return pageUndo.canRedo || prefersTabs(redo: true)
        default: return super.validateUserInterfaceItem(item)
        }
    }
}

/// Chrome's page menu on top of WebKit's: links open in a new tab (or a mini or private
/// window), images can be opened, copied by address and searched with Google Lens, selected
/// text is searched with Yuri's search engine, and the page can be translated, saved,
/// printed, or opened in the Web Inspector.
@MainActor
enum PageContextMenu {
    /// What the right-click landed on, sent by the page as the menu opens.
    struct Target {
        var link: URL?
        var image: URL?
        var selection: String
        var time: Date
    }

    static let world = WKContentWorld.world(name: "YuriContextMenu")
    static let handlerName = "yuriContextMenu"

    /// Every frame reports what was right-clicked, before WebKit shows its menu (both travel
    /// over the same connection, in order).
    /// Events the page makes up don't count: they could show another address than the link's.
    static let userScript = WKUserScript(source: #"""
    addEventListener('contextmenu', event => {
      if (!event.isTrusted) return;
      const target = event.target instanceof Element ? event.target : event.target.parentElement;
      const link = target && target.closest('a[href]');
      const image = target && target.closest('img');
      webkit.messageHandlers.yuriContextMenu.postMessage({
        link: link ? link.href : '',
        image: image ? (image.currentSrc || image.src || '') : '',
        selection: String(getSelection() || '').trim().slice(0, 1000),
      });
    }, true);
    // The link under the pointer, for the address preview at the bottom left. Not while the
    // page scrolls: the content moving under a still pointer would change it every frame
    // (which made scrolling stutter); it is checked again once scrolling stops.
    let hovered = '', scrolling = null, pointer = null;
    const hover = href => {
      if (href === hovered) return;
      hovered = href;
      webkit.messageHandlers.yuriContextMenu.postMessage({ hover: href });
    };
    const linkAt = target => {
      const element = target instanceof Element ? target : null;
      const link = element && element.closest('a[href]');
      return link ? link.href : '';
    };
    addEventListener('mouseover', event => {
      if (!event.isTrusted || scrolling) return;
      hover(linkAt(event.target));
    }, true);
    addEventListener('mousemove', event => { if (event.isTrusted) pointer = [event.clientX, event.clientY]; }, { capture: true, passive: true });
    addEventListener('scroll', event => {
      if (!event.isTrusted) return;
      hover('');
      clearTimeout(scrolling);
      scrolling = setTimeout(() => {
        scrolling = null;
        if (pointer) hover(linkAt(document.elementFromPoint(pointer[0], pointer[1])));
      }, 200);
    }, { capture: true, passive: true });
    document.addEventListener('mouseleave', event => { if (event.isTrusted) { pointer = null; hover(''); } }, true);
    addEventListener('blur', event => { if (event.isTrusted) hover(''); });
    """#, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)

    final class Messages: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            MainActor.assumeIsolated {
                guard let webView = message.webView, let tab = BrowserTab.owner(of: webView),
                      let body = message.body as? [String: Any] else { return }
                if let hover = body["hover"] as? String {
                    let url = hover.isEmpty ? nil : URL(string: hover)
                    if tab.hoveredLink != url { tab.hoveredLink = url }
                    return
                }
                let url = { (key: String) -> URL? in
                    (body[key] as? String).flatMap { $0.isEmpty ? nil : URL(string: $0) }
                }
                tab.contextMenuTarget = Target(
                    link: url("link"), image: url("image"),
                    selection: body["selection"] as? String ?? "", time: .now
                )
            }
        }
    }

    // MARK: - Building the menu

    private enum ID {
        static let openLink = "WKMenuItemIdentifierOpenLinkInNewWindow"
        static let copyLink = "WKMenuItemIdentifierCopyLink"
        static let openImage = "WKMenuItemIdentifierOpenImageInNewWindow"
        static let copyImage = "WKMenuItemIdentifierCopyImage"
        static let openMedia = "WKMenuItemIdentifierOpenMediaInNewWindow"
        static let openFrame = "WKMenuItemIdentifierOpenFrameInNewWindow"
        static let searchWeb = "WKMenuItemIdentifierSearchWeb"
        static let reload = "WKMenuItemIdentifierReload"
        static let goBack = "WKMenuItemIdentifierGoBack"
        static let inspect = "WKMenuItemIdentifierInspectElement"
    }

    static func customize(_ menu: NSMenu, for tab: BrowserTab) {
        // Only trust a report from this very click.
        let target = tab.contextMenuTarget.flatMap { Date.now.timeIntervalSince($0.time) < 2 ? $0 : nil }
        let ids = Set(menu.items.compactMap { $0.identifier?.rawValue })

        if ids.contains(ID.openLink), let link = target?.link {
            replace(ID.openLink, in: menu, with: linkItems(link, tab: tab))
        }
        if ids.contains(ID.openImage), let image = target?.image {
            replace(ID.openImage, in: menu, with: [item("Open Image in New Tab") { openInNewTab(image, from: tab) }])
            if let copy = index(of: ID.copyImage, in: menu) {
                insert(imageExtras(image, tab: tab), into: menu, at: copy + 1)
            }
        }
        // WebKit's "Open Video in New Window" and "Open Frame in New Window" go to a new tab too.
        for id in [ID.openMedia, ID.openFrame] {
            if let item = menu.items.first(where: { $0.identifier?.rawValue == id }) {
                item.title = item.title.replacingOccurrences(of: "New Window", with: "New Tab")
            }
        }
        if ids.contains(ID.searchWeb), let text = target?.selection, !text.isEmpty {
            replace(ID.searchWeb, in: menu, with: [searchItem(for: text, tab: tab)])
        }
        // The page itself (not a link, an image or selected text).
        let isPage = (ids.contains(ID.reload) || ids.contains(ID.goBack))
            && !ids.contains(ID.openLink) && !ids.contains(ID.openImage) && (target?.selection ?? "").isEmpty
        if isPage {
            addPageItems(to: menu, for: tab)
        }
    }

    private static func linkItems(_ link: URL, tab: BrowserTab) -> [NSMenuItem] {
        var items = [
            item("Open Link in New Tab") { openInNewTab(link, from: tab, select: false) },
        ]
        // Mini windows use the normal profile: a private page's links stay private.
        if tab.profile?.isEphemeral != true {
            items.append(item("Open Link in Mini Window") {
                guard let store = tab.store, let profile = tab.profile else { return }
                WindowOpener.openMiniWindow(with: BrowserTab(store: store, profile: profile, url: link,
                                                             link: BrowserTab.linkRequest(link, from: tab.committedURL)))
            })
            items.append(item("Open Link in Private Window") { WindowOpener.openPrivateWindow(url: link) })
        }
        items.append(.separator())
        return items
    }

    private static func imageExtras(_ image: URL, tab: BrowserTab) -> [NSMenuItem] {
        var items = [item("Copy Image Address") { copy(image.absoluteString) }]
        if let scheme = image.scheme, ["http", "https"].contains(scheme),
           let encoded = image.absoluteString.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
           let lens = URL(string: "https://lens.google.com/uploadbyurl?url=\(encoded)") {
            items.append(item("Search Image with Google") { openInNewTab(lens, from: tab) })
        }
        return items
    }

    private static func searchItem(for text: String, tab: BrowserTab) -> NSMenuItem {
        let engine = tab.store?.settings.searchEngine ?? .google
        let shown = text.count > 30 ? String(text.prefix(30)) + "…" : text
        return item("Search \(engine.name) for “\(shown.replacingOccurrences(of: "\n", with: " "))”") {
            if let url = engine.searchURL(for: text) { openInNewTab(url, from: tab) }
        }
    }

    private static func addPageItems(to menu: NSMenu, for tab: BrowserTab) {
        guard tab.hasContent, let url = tab.url, ["http", "https", "file"].contains(url.scheme ?? "") else { return }
        let translator = tab.translator
        var items: [NSMenuItem] = [.separator()]
        // Save and Print work on the window's current tab (not a mini window's page).
        if let store = tab.store, store.selectedTab === tab {
            items.append(item("Save Page As…") { store.savePage() }.shortcut("s"))
            items.append(item("Print…") { store.printPage() }.shortcut("p"))
        }
        items.append(item("Copy Page Link") { copy(url.absoluteString) }.shortcut("c", [.command, .shift]))
        items.append(item("Share…") { share(url, from: tab) })
        if tab.canTogglePictureInPicture {
            items.append(item("Picture in Picture") { tab.togglePictureInPicture() }.shortcut("p", [.command, .option]))
        }
        if let favorites = tab.store, tab.bookmarkID == nil, tab.profile?.isEphemeral != true {
            items.append(item("Add to Favorites") { favorites.pin(tab, to: .favorites) })
        }
        // What Claude may see (see ClaudeAccess); private windows and local files are always hidden.
        let access = ClaudeAccess.shared
        if access.isEnabled, !tab.showsLocalFile, tab.profile?.isEphemeral != true {
            items.append(access.canSee(tab)
                ? item("Stop Sharing with Claude") { access.setShared(false, tab: tab) }
                : item("Share This Tab with Claude") { access.setShared(true, tab: tab) })
        }
        // Translation in a group of its own, under Share.
        items.append(.separator())
        if translator.isActive {
            items.append(item("Show Original") { translator.showOriginal() })
        } else if translator.isForeign, translator.isSupported != false {
            items.append(item("Translate to \(languageName(translator.target))") { translator.translate() })
        } else {
            items.append(item("Translate Page…") { translator.popoverRequest += 1 })
        }
        items.append(.separator())
        items.append(item("View Page Source") { inspector(of: tab, "showResources") })
        if index(of: ID.inspect, in: menu) == nil {
            items.append(item("Inspect") { inspector(of: tab, "show") }.shortcut("i", [.command, .option]))
        }
        // Before WebKit's "Inspect Element", which stays last, next to "View Page Source".
        insert(items, into: menu, at: index(of: ID.inspect, in: menu) ?? menu.items.count)
    }

    // MARK: - Actions

    private static func openInNewTab(_ url: URL, from tab: BrowserTab?, select: Bool = true) {
        guard let store = tab?.store ?? BrowserStore.liveStores.first(where: { !$0.isPrivate }) else { return }
        // A mini window's tab isn't in the sidebar; its links open after the current tab.
        let anchor = tab.flatMap { tab in tab.profile?.tabs.contains { $0 === tab } == true ? tab : nil }
        // In the page's own profile (a mini window may be on another one than the window).
        store.newTab(url: url, select: select, after: anchor, in: tab?.profile,
                     link: tab.flatMap { BrowserTab.linkRequest(url, from: $0.committedURL) })
    }

    /// macOS's share menu (Messages, AirDrop, Notes, …) where the pointer is.
    static func share(_ url: URL, from tab: BrowserTab) {
        guard let webView = tab.loadedWebView, let window = webView.window else { return }
        let point = webView.convert(window.convertPoint(fromScreen: NSEvent.mouseLocation), from: nil)
        NSSharingServicePicker(items: [url]).show(relativeTo: NSRect(origin: point, size: CGSize(width: 1, height: 1)),
                                                  of: webView, preferredEdge: .minY)
    }

    private static func copy(_ string: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(string, forType: .string)
    }

    /// Opens WebKit's Web Inspector at a pane (`show`, `showConsole`, `showResources`).
    static func inspector(of tab: BrowserTab, _ selector: String) {
        guard let webView = tab.loadedWebView,
              webView.responds(to: NSSelectorFromString("_inspector")),
              let inspector = webView.value(forKey: "_inspector") as? NSObject,
              inspector.responds(to: NSSelectorFromString(selector)) else { return }
        inspector.perform(NSSelectorFromString(selector))
    }

    private static func languageName(_ language: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: language.maximalIdentifier)
            ?? language.languageCode.flatMap { Locale.current.localizedString(forLanguageCode: $0.identifier) }
            ?? language.minimalIdentifier
    }

    // MARK: - Menu helpers

    private static func item(_ title: String, action: @escaping () -> Void) -> NSMenuItem {
        ClosureMenuItem(title: title, action: action)
    }

    private static func index(of id: String, in menu: NSMenu) -> Int? {
        menu.items.firstIndex { $0.identifier?.rawValue == id }
    }

    private static func replace(_ id: String, in menu: NSMenu, with items: [NSMenuItem]) {
        guard let position = index(of: id, in: menu) else { return }
        menu.removeItem(at: position)
        insert(items, into: menu, at: position)
    }

    private static func insert(_ items: [NSMenuItem], into menu: NSMenu, at position: Int) {
        for (offset, item) in items.enumerated() {
            menu.insertItem(item, at: min(position + offset, menu.items.count))
        }
    }
}

/// A menu item that runs a closure.
extension NSMenuItem {
    /// Shows the item's keyboard shortcut beside it (the same key as the menu bar's).
    @discardableResult
    func shortcut(_ key: String, _ modifiers: NSEvent.ModifierFlags = .command) -> NSMenuItem {
        keyEquivalent = key
        keyEquivalentModifierMask = modifiers
        return self
    }
}

final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(title: String, action handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(run), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func run() {
        MainActor.assumeIsolated { handler() }
    }
}
