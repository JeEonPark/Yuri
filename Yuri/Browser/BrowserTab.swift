import AppKit
import WebKit
import Observation

@MainActor
@Observable
final class BrowserTab: NSObject, Identifiable {
    let id: UUID
    var title: String
    var url: URL?
    var faviconURL: URL?
    var isLoading = false
    var estimatedProgress: Double = 0
    var canGoBack = false
    var canGoForward = false
    /// True once the tab has something to show (otherwise the start page is shown).
    var hasContent: Bool
    /// The favorite or bookmark this tab belongs to; such tabs live with their bookmark,
    /// not in the tab list.
    var bookmarkID: UUID?
    /// Where the bookmark's page landed after redirects (e.g. a sign-in hop), so only
    /// real navigation away from it counts as leaving the bookmark.
    var bookmarkLandingURL: URL?
    /// Sites asking for the camera, microphone, location or screen; the first is shown over the page.
    var permissionRequests: [PermissionRequest] = []
    /// The page wants to open another app: "Open “Slack”?" over the page.
    var appLinkRequest: AppLinkRequest?
    /// App links turned down on this page; it isn't asked again until it changes.
    @ObservationIgnored var declinedAppSchemes: Set<String> = []
    var cameraState: WKMediaCaptureState = .none
    var microphoneState: WKMediaCaptureState = .none
    var isPlayingAudio = false
    var isMuted = false
    /// The page couldn't be opened: its error page is on show (see PageErrors).
    var errorPage: ErrorPage?
    /// Pop-ups the page tried to open without a click, blocked (see `allowsPopup`).
    var blockedPopups: [URL] = []
    /// The page has a media session handler for "enterpictureinpicture": it opens its own
    /// picture-in-picture window (Document Picture-in-Picture, see DocumentPiP).
    var hasAutomaticPictureInPicture = false
    /// One of the page's videos floats in its own window, whoever floated it.
    @ObservationIgnored var isPictureInPictureActive = false
    /// The page asked for a picture-in-picture window; its window.open is on the way.
    @ObservationIgnored var pendingPictureInPicture: DocumentPiP.Request?
    /// When Yuri last ran the page's "enterpictureinpicture" handler.
    @ObservationIgnored var automaticPictureInPictureStarted: Date?
    /// The link under the pointer, shown at the bottom left of the page.
    var hoveredLink: URL?
    /// The page's process died while the tab was in the background: reload when shown.
    @ObservationIgnored var needsReloadAfterCrash = false
    /// The page has drawn something since its web view was made (see `whenPainted`).
    @ObservationIgnored private(set) var hasPainted = false
    @ObservationIgnored fileprivate var paintWaiters: [() -> Void] = []
    /// Extensions have been told about this tab (didOpenTab), once.
    @ObservationIgnored var isOpenForExtensions = false
    /// The error page itself is being loaded (so it isn't treated as a new page).
    @ObservationIgnored var isLoadingErrorPage = false
    @ObservationIgnored var errorNavigation: WKNavigation?
    /// Closing waits for the page's "Leave this page?" answer (see `askBeforeClosing`).
    @ObservationIgnored var isTryingToClose = false
    @ObservationIgnored var isAskingToLeave = false
    /// What the last right-click in the page landed on (for the page menu).
    @ObservationIgnored var contextMenuTarget: PageContextMenu.Target?
    /// Page translation (Apple's on-device Translation).
    @ObservationIgnored private(set) lazy var translator = PageTranslator(tab: self)

    /// The window store the tab was made in.
    @ObservationIgnored weak var homeStore: BrowserStore? {
        didSet { if let homeStore { mainStore = homeStore.primary ?? homeStore } }
    }
    /// The main window's store (or the private window's own): still there when the window
    /// the tab was made in (a ⌘N window) has closed.
    @ObservationIgnored private weak var mainStore: BrowserStore?
    /// The store of the window the page is in (tabs are shared by the windows), else the
    /// one it was made in, else the main window's.
    var store: BrowserStore? {
        get { (loadedWebView?.window).flatMap(BrowserStore.store(for:)) ?? homeStore ?? mainStore }
        set { homeStore = newValue }
    }
    /// Pages that keep crashing aren't reloaded forever (see `contentProcessDidTerminate`).
    @ObservationIgnored var lastCrash: Date?
    /// The page made too many alert/confirm/prompt dialogs and the person turned them off.
    @ObservationIgnored var suppressesDialogs = false
    /// Opened by a page (window.open, target=_blank): it has an opener to talk to. Its
    /// navigations are never loaded again by Yuri (see `requestWithProfileLanguages`).
    @ObservationIgnored private(set) var isPopup = false
    /// The tab whose page opened this one; the first of the line (itself, if none did). Their
    /// pages can reach into each other (see SignInGuard).
    @ObservationIgnored weak var opener: BrowserTab?
    var openerRoot: BrowserTab { opener?.openerRoot ?? self }
    /// Downloads this page started, and whether it may start more without asking.
    @ObservationIgnored var downloadsOnPage = 0
    @ObservationIgnored var allowsMultipleDownloads = false
    /// The window showing the page (a web view can be in one window at a time).
    var displayWindowID: UUID?
    /// The profile this tab lives in: decides its cookies/data store and where history goes.
    @ObservationIgnored weak var profile: Profile?
    @ObservationIgnored private var _webView: WKWebView?
    @ObservationIgnored private var pendingURL: URL?
    /// The link this tab was opened from, to go out as the page's and not as typed (see `linkRequest`).
    @ObservationIgnored private var pendingLink: URLRequest?
    @ObservationIgnored private var observations: [NSKeyValueObservation] = []
    @ObservationIgnored private var audioObservation: KeyPathObserver?
    /// The current navigation started from the address bar.
    @ObservationIgnored private var isTypedNavigation = false
    /// The load Yuri itself started (typed, a bookmark…), until its page arrives: only its
    /// address is shown before that (see `shownURL`).
    @ObservationIgnored private var ownNavigation: WKNavigation?
    /// The current navigation opens the bookmark's own page; its result is the landing URL.
    @ObservationIgnored var isLoadingBookmarkPage = false
    /// The site's agent changed for the page on its way in (see `setSiteUserAgent`).
    @ObservationIgnored fileprivate var changedUserAgent = false
    /// A reopened tab's saved history and scroll position, restored when its web view is made.
    @ObservationIgnored var pendingInteractionState: Any?

    /// The extension whose page this is: WebKit opens those only in a web view made for that
    /// extension ("Can't open this page" in any other).
    @ObservationIgnored private weak var extensionContext: WKWebExtensionContext?
    /// Bumped when the tab gets another web view, so the window shows that one.
    private var webViewGeneration = 0

    private func extensionContext(of url: URL) -> WKWebExtensionContext? {
        guard let profile else { return nil }
        return store?.extensions.extensions(of: profile)?.context(forPage: url)
    }

    /// The extension of a page this tab waits for is running now.
    func extensionStarted(at base: URL) {
        guard extensionContext == nil, _webView != nil, let url = pendingURL ?? url,
              url.scheme == "webkit-extension", url.host() == base.host() else { return }
        load(url)
    }

    /// The web view if it has been created, without creating it.
    var loadedWebView: WKWebView? { _webView }

    var displayTitle: String {
        if !title.isEmpty { return title }
        if let host = url?.host() { return host }
        return "New Tab"
    }

    /// The tab has navigated away from its bookmark's page (ignoring query and fragment,
    /// which single-page apps change all the time).
    func hasLeft(_ bookmark: Bookmark) -> Bool {
        guard let url else { return false }
        let home = bookmarkLandingURL ?? bookmark.url
        return url.host() != home.host() || url.path() != home.path()
    }

    /// Created lazily so restored tabs cost nothing until they are opened.
    var webView: WKWebView {
        _ = webViewGeneration
        if let _webView { return _webView }
        let page = pendingURL ?? url
        let context = page.flatMap { extensionContext(of: $0) }
        extensionContext = context
        let webView = makeWebView(configuration: context?.webViewConfiguration ?? profile?.configuration ?? WKWebViewConfiguration())
        // The page of an extension that hasn't started yet: `extensionStarted` opens it.
        if context == nil, page?.scheme == "webkit-extension" { return webView }
        if let pendingInteractionState {
            webView.interactionState = pendingInteractionState
            self.pendingInteractionState = nil
            pendingURL = nil
        } else if let pendingURL {
            if var link = pendingLink, link.url == pendingURL, context == nil {
                if let acceptLanguage = languageHeader(for: pendingURL) { link.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language") }
                ownNavigation = webView.load(link)
            } else {
                open(pendingURL, in: webView)
            }
            self.pendingURL = nil
            pendingLink = nil
        }
        return webView
    }

    /// Loads a page: a local file (an HTML document opened in Finder) may read the files
    /// next to it; a web page goes out with the profile's website languages.
    private func open(_ url: URL, in webView: WKWebView) {
        if url.isFileURL {
            ownNavigation = webView.loadFileURL(url, allowingReadAccessTo: url.deletingLastPathComponent())
        } else {
            ownNavigation = webView.load(request(for: url))
        }
    }

    /// A page's link, for a tab of its own. Loaded as if typed, it would take along cookies the
    /// site keeps from other sites' links (SameSite=Strict). `action`: the click, with all the
    /// page would send; without it (the page menu), at least where it came from. (Not public
    /// API: the property WebKit itself reads.)
    static func linkRequest(_ url: URL, from page: URL?, action: WKNavigationAction? = nil) -> URLRequest? {
        guard ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return nil }
        if let action { return action.request }
        let request = NSMutableURLRequest(url: url)
        URLProtocol.setProperty(page ?? URL(string: "about:blank")!, forKey: "_kCFHTTPCookiePolicyPropertySiteForCookies", in: request)
        return request as URLRequest
    }

    /// A page request carrying the profile's website languages.
    private func request(for url: URL) -> URLRequest {
        var request = URLRequest(url: url)
        if let acceptLanguage = languageHeader(for: url) {
            request.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        }
        return request
    }

    /// The header Yuri puts on its own loads: none where the profile's rule does it (see
    /// LanguageRule), nor on sites shown plain (see ChallengePages).
    private func languageHeader(for url: URL) -> String? {
        guard let profile, !profile.languageRule.setsLanguages else { return nil }
        if let host = url.host()?.lowercased(), ChallengePages.plainHosts(for: profile.id).contains(host) { return nil }
        return profile.acceptLanguage
    }

    /// Only without the profile's rule (see LanguageRule), which needs none of this.
    /// Navigations WebKit starts itself (links, forms, redirects, popups) go out with WebKit's
    /// app-wide language. For a profile with its own languages, such a navigation is reissued
    /// with the profile's header. Only top-level GETs: posting a form twice must never happen,
    /// and back/forward and in-page jumps are left alone.
    private func requestWithProfileLanguages(for action: WKNavigationAction, in webView: WKWebView) -> URLRequest? {
        // A pop-up is never loaded again: WebKit takes a load Yuri starts as the person's own,
        // and going to another site that way cuts the pop-up off from the page that opened it
        // (measured). Sign-in pop-ups (Google on Metabase…) then stay blank, waiting for it.
        // The same profile languages as WebKit's own need no reload either.
        guard !isPopup, profile?.languageRule.setsLanguages != true, profile?.languages != WebsiteLanguages.webKitLanguages,
              let acceptLanguage = profile?.acceptLanguage,
              action.targetFrame?.isMainFrame == true,
              !action.shouldPerformDownload,
              action.navigationType != .backForward,
              (action.request.httpMethod ?? "GET").uppercased() == "GET",
              let url = action.request.url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https",
              action.request.value(forHTTPHeaderField: "Accept-Language") != acceptLanguage else { return nil }
        // Sites shown plain (Cloudflare's check failed there) keep WebKit's own header.
        if let host = url.host()?.lowercased(), let profile,
           ChallengePages.plainHosts(for: profile.id).contains(host) { return nil }
        if url.fragment() != nil, let current = webView.url, Self.withoutFragment(current) == Self.withoutFragment(url) {
            return nil
        }
        // A page's own script or meta refresh (location.replace…) is left alone: loading it
        // again would add a history entry, and Back would land on the redirecting page again.
        // Server redirects and the first load still get the header, and so does Yuri's own load
        // that went out without it because the rule was expected and then couldn't be made.
        if action.navigationType == .other, ownNavigation == nil, webView.backForwardList.currentItem != nil, !Self.isServerRedirect(action) {
            return nil
        }
        var request = action.request
        request.setValue(acceptLanguage, forHTTPHeaderField: "Accept-Language")
        return request
    }

    /// Not public API (`WKNavigationAction._isRedirect`); without it, treated as not one.
    fileprivate static func isServerRedirect(_ action: WKNavigationAction) -> Bool {
        let selector = NSSelectorFromString("_isRedirect")
        guard action.responds(to: selector) else { return false }
        return (action.value(forKey: "_isRedirect") as? Bool) ?? false
    }

    private static func withoutFragment(_ url: URL) -> String {
        url.absoluteString.split(separator: "#", maxSplits: 1).first.map(String.init) ?? url.absoluteString
    }

    init(store: BrowserStore, profile: Profile, id: UUID = UUID(), url: URL?, title: String = "", faviconURL: URL? = nil,
         link: URLRequest? = nil) {
        self.id = id
        homeStore = store
        mainStore = store.primary ?? store
        self.profile = profile
        self.url = url
        self.title = title
        self.faviconURL = faviconURL
        self.pendingURL = url
        self.pendingLink = link
        self.hasContent = url != nil
        super.init()
    }

    /// Popup tab: WebKit requires us to use the configuration it hands over.
    init(store: BrowserStore, profile: Profile, configuration: WKWebViewConfiguration) {
        self.id = UUID()
        homeStore = store
        mainStore = store.primary ?? store
        self.profile = profile
        self.title = ""
        self.hasContent = true
        isPopup = true
        super.init()
        _ = makeWebView(configuration: configuration)
    }

    private func makeWebView(configuration: WKWebViewConfiguration) -> WKWebView {
        let webView = YuriWebView(frame: .zero, configuration: configuration)
        webView.navigationDelegate = self
        webView.uiDelegate = self
        webView.allowsBackForwardNavigationGestures = true
        webView.allowsMagnification = true
        webView.isInspectable = true
        // WebKit stops drawing a page whose window it takes as covered by another window, and
        // could keep it that way after the cover went (a page moved in from a mini window over
        // the main one stayed gray until the windows were switched). A page in a window that is
        // on screen keeps drawing; minimized or hidden windows still stop it. (Not public API.)
        let occlusion = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        if webView.responds(to: occlusion) {
            typealias SetEnabled = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(webView.method(for: occlusion), to: SetEnabled.self)(webView, occlusion, false)
        }
        webView.pageZoom = store?.settings.zoom(forHost: url?.host()) ?? 1
        _webView = webView
        Self.owners.setObject(self, forKey: webView)
        observe(webView)
        return webView
    }

    /// Which tab a web view belongs to (for messages from its page).
    private static let owners = NSMapTable<WKWebView, BrowserTab>.weakToWeakObjects()

    static func owner(of webView: WKWebView) -> BrowserTab? {
        owners.object(forKey: webView)
    }

    // MARK: - Navigation

    func load(_ url: URL, typed: Bool = false) {
        self.url = url
        isLoadingErrorPage = false
        hasContent = true
        isTypedNavigation = typed
        // From a site to an extension's page or back: another web view.
        if _webView != nil, extensionContext(of: url) !== extensionContext {
            tearDown()
            errorPage = nil
            pendingInteractionState = nil
            webViewGeneration += 1
        }
        if let _webView {
            open(url, in: _webView)
        } else {
            pendingURL = url
        }
    }

    func goBack() { _webView?.goBack() }
    func goForward() { _webView?.goForward() }

    func reload() {
        guard let _webView else { return }
        // Reload on an error page tries the page that failed again.
        if let errorPage, !_webView.isLoading {
            load(errorPage.url)
            return
        }
        if _webView.isLoading {
            _webView.stopLoading()
        } else {
            _webView.reload()
        }
    }

    func tearDown() {
        if CallWindow.shared.tab === self { CallWindow.shared.putBack() }
        DocumentPiPWindow.shared.tabClosed(self)
        SignInGuard.shared.forget(self)
        observations.removeAll()
        audioObservation = nil
        dismissPermissionRequests()
        cameraState = .none
        microphoneState = .none
        isPlayingAudio = false
        isMuted = false
        if let webView = _webView {
            // Let go of the camera and microphone now. Dropping our reference is not enough:
            // anything else still holding the web view (extensions, a pending script call)
            // would keep the page — and the camera light — alive.
            webView.setCameraCaptureState(.none)
            webView.setMicrophoneCaptureState(.none)
            webView.pauseAllMediaPlayback()
            webView.closeAllMediaPresentations()
            // Not public API: closes the page itself, as Safari does when a tab closes.
            let close = NSSelectorFromString("_close")
            if webView.responds(to: close) { webView.perform(close) }
        }
        _webView?.stopLoading()
        _webView?.navigationDelegate = nil
        _webView?.uiDelegate = nil
        _webView?.removeFromSuperview()
        _webView = nil
        isPictureInPictureActive = false
        hasPainted = false
        paintWaiters = []
    }

    // MARK: - State sync

    private func observe(_ webView: WKWebView) {
        let sync: (WKWebView) -> Void = { [weak self] _ in
            Task { @MainActor in self?.syncState() }
        }
        observations = [
            webView.observe(\.title) { webView, _ in sync(webView) },
            webView.observe(\.url) { webView, _ in sync(webView) },
            webView.observe(\.isLoading) { webView, _ in sync(webView) },
            webView.observe(\.estimatedProgress) { webView, _ in sync(webView) },
            webView.observe(\.canGoBack) { webView, _ in sync(webView) },
            webView.observe(\.canGoForward) { webView, _ in sync(webView) },
            webView.observe(\.cameraCaptureState) { webView, _ in sync(webView) },
            webView.observe(\.microphoneCaptureState) { webView, _ in sync(webView) },
        ]
        // Not public API: WebKit's own "page is playing sound" flag, for the speaker icon.
        audioObservation = KeyPathObserver(webView, keyPath: "_isPlayingAudio") { [weak self] in
            Task { @MainActor in self?.syncState() }
        }
    }

    private func syncState() {
        guard let webView = _webView else { return }
        var changed: WKWebExtension.TabChangedProperties = []
        if let newTitle = webView.title, !newTitle.isEmpty, newTitle != title {
            title = newTitle
            changed.insert(.title)
            store?.scheduleSave(lazily: true)
        }
        if let newURL = shownURL(of: webView), newURL != url {
            url = newURL
            changed.insert(.URL)
            store?.scheduleSave()
        }
        if webView.isLoading != isLoading { changed.insert(.loading) }
        if !changed.isEmpty, isOpenForExtensions {
            store?.extensions.tabChanged(self, changed)
        }
        isLoading = webView.isLoading
        estimatedProgress = webView.estimatedProgress
        canGoBack = webView.canGoBack
        canGoForward = webView.canGoForward
        if cameraState != webView.cameraCaptureState { cameraState = webView.cameraCaptureState }
        if microphoneState != webView.microphoneCaptureState { microphoneState = webView.microphoneCaptureState }
        // The call ended while floating: the floating window goes.
        if cameraState == .none, microphoneState == .none, CallWindow.shared.tab === self {
            CallWindow.shared.putBack()
        }
        let playing = (webView.value(forKey: "_isPlayingAudio") as? Bool) ?? false
        if playing != isPlayingAudio { isPlayingAudio = playing }
    }

    /// The address to show: the page's on screen. WebKit's `url` is already the next page's
    /// while that one loads, so a page could go to a site that never answers and show its own
    /// content under that site's address. The next address shows early only for a load Yuri
    /// started, or when there is no page yet. (`_committedURL` is not public API; without it,
    /// WebKit's `url`.)
    private func shownURL(of webView: WKWebView) -> URL? {
        ownNavigation == nil ? committedURL ?? webView.url : webView.url
    }

    /// The address of the page that is really there.
    var committedURL: URL? {
        guard let _webView, _webView.responds(to: NSSelectorFromString("_committedURL")) else { return nil }
        return _webView.value(forKey: "_committedURL") as? URL
    }

    /// The page, or the one on its way in, is a file on this Mac (see ClaudeAccess).
    var showsLocalFile: Bool {
        [url, _webView?.url, committedURL].contains { $0?.scheme?.lowercased() == "file" }
    }

    private func updateFavicon(for webView: WKWebView) async {
        let script = """
        (() => {
          const link = document.querySelector('link[rel~="icon"], link[rel="shortcut icon"], link[rel="apple-touch-icon"]');
          return link ? link.href : null;
        })()
        """
        let href = (try? await webView.evaluateJavaScript(script)) as? String
        if let href, let iconURL = URL(string: href) {
            faviconURL = iconURL
        } else if let pageURL = webView.url, let scheme = pageURL.scheme, let host = pageURL.host() {
            faviconURL = URL(string: "\(scheme)://\(host)/favicon.ico")
        }
        // A bookmark made before its page was ever loaded picks up the icon now.
        if let bookmarkID, let bookmark = profile?.bookmark(withID: bookmarkID), bookmark.faviconURL == nil,
           !hasLeft(bookmark) {
            bookmark.faviconURL = faviconURL
        }
        store?.scheduleSave()
    }
}

// MARK: - WKNavigationDelegate

extension BrowserTab: WKNavigationDelegate {
    /// A site asking for a user name and password (HTTP Basic / Digest / NTLM).
    func webView(
        _ webView: WKWebView, respondTo challenge: URLAuthenticationChallenge
    ) async -> (URLSession.AuthChallengeDisposition, URLCredential?) {
        let space = challenge.protectionSpace
        // A site whose certificate the person chose to trust ("Visit This Site Anyway").
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust, let trust = space.serverTrust,
           let key = ErrorPage.certificateKey(host: space.host, port: space.port, trust: trust),
           profile?.certificateExceptions.contains(key) == true {
            return (.useCredential, URLCredential(trust: trust))
        }
        let asksForPassword = [NSURLAuthenticationMethodHTTPBasic, NSURLAuthenticationMethodHTTPDigest,
                               NSURLAuthenticationMethodNTLM].contains(space.authenticationMethod)
        // Certificates and the rest: WebKit's usual handling.
        guard asksForPassword, let window = webView.window else { return (.performDefaultHandling, nil) }
        guard let entered = await askForCredentials(space: space, previous: challenge.proposedCredential,
                                                    failed: challenge.previousFailureCount > 0, in: window) else {
            return (.cancelAuthenticationChallenge, nil)
        }
        // A private window never keeps passwords.
        let keep = entered.remember && profile?.isEphemeral != true
        let credential = URLCredential(user: entered.user, password: entered.password,
                                       persistence: keep ? .permanent : .forSession)
        return (.useCredential, credential)
    }

    func webView(
        _ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences
    ) async -> (WKNavigationActionPolicy, WKWebpagePreferences) {
        // Ad blockers the person turned off here (see ExtensionAllowRules).
        if navigationAction.targetFrame?.isMainFrame == true, let url = navigationAction.request.url, let profile {
            store?.extensions.extensions(of: profile)?.allowRules.apply(to: preferences, for: url)
        }
        SignInGuard.shared.willNavigate(self, navigationAction)
        // The profile's languages (nothing loads before their rule is there).
        if let rule = profile?.languageRule {
            await rule.ready()
            rule.apply(to: preferences, for: navigationAction, pageHost: committedURL?.host())
        }
        return (await policy(for: navigationAction, in: webView), preferences)
    }

    private func policy(for navigationAction: WKNavigationAction, in webView: WKWebView) async -> WKNavigationActionPolicy {
        // A link from an extension's page to a site: that web view is only for the extension.
        if extensionContext != nil, navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url, let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" {
            DispatchQueue.main.async { self.load(url) }
            return .cancel
        }
        // "Download Linked File", <a download>, blob: and data: downloads.
        if navigationAction.shouldPerformDownload { return allowsDownload() ? .download : .cancel }
        // Buttons on Yuri's error page: only a click on the error page itself (a page that
        // opened this tab must not press "Visit This Site Anyway" by setting its address, or
        // with a link of its own aimed at this tab).
        if let url = navigationAction.request.url, url.scheme == ErrorPage.actionScheme {
            if navigationAction.navigationType == .linkActivated, navigationAction.sourceFrame.isMainFrame,
               navigationAction.sourceFrame.webView === webView, Self.isUserInitiated(navigationAction),
               errorPage != nil, !isLoadingErrorPage {
                handleErrorPageAction(url)
            }
            return .cancel
        }
        // The error page loads at the failed address; it must not be reissued as a request.
        if isLoadingErrorPage, navigationAction.request.url == errorPage?.url {
            return .allow
        }
        // mailto:, zoommtg:, … open in their app.
        if openInOtherApp(navigationAction, in: webView) { return .cancel }
        // ⌘-click or a middle (wheel) click opens the link in a new tab behind this one;
        // with ⇧ added, the new tab comes to the front. (Before the per-site agent below,
        // which would otherwise take the link into this tab.)
        if navigationAction.navigationType == .linkActivated, Self.opensInNewTab(navigationAction),
           Self.isUserInitiated(navigationAction), let target = navigationAction.request.url {
            let link = Self.linkRequest(target, from: committedURL, action: navigationAction)
            if miniBrowser != nil, let store, let profile {
                // From a mini window: another mini window, in the same profile.
                WindowOpener.openMiniWindow(with: BrowserTab(store: store, profile: profile, url: target, link: link))
            } else {
                logMainWindowRoute("⌘-click")
                store?.newTab(url: target, select: navigationAction.modifierFlags.contains(.shift), after: self, link: link)
            }
            return .cancel
        }
        setSiteUserAgent(for: navigationAction, in: webView)
        if let request = requestWithProfileLanguages(for: navigationAction, in: webView) {
            DispatchQueue.main.async { webView.load(request) }
            return .cancel
        }
        return .allow
    }

    /// A response the page cannot show (a zip, a dmg) or that asks to be saved is downloaded.
    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse) async -> WKNavigationResponsePolicy {
        // Cloudflare's "verify you are human" page runs without extensions (see ChallengePages).
        if navigationResponse.isForMainFrame, let http = navigationResponse.response as? HTTPURLResponse {
            ChallengePages.mainFrameResponse(http, controller: webView.configuration.webExtensionController)
        }
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disposition = http.value(forHTTPHeaderField: "Content-Disposition"),
           disposition.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("attachment") {
            return allowsDownload() ? .download : .cancel
        }
        if navigationResponse.canShowMIMEType { return .allow }
        return allowsDownload() ? .download : .cancel
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        DownloadManager.shared.track(download, from: self)
        closeIfOnlyDownloading(webView)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        DownloadManager.shared.track(download, from: self)
        closeIfOnlyDownloading(webView)
    }

    /// A link that opened a new tab just to download a file leaves nothing to look at:
    /// close that tab, as other browsers do.
    private func closeIfOnlyDownloading(_ webView: WKWebView) {
        guard webView.backForwardList.currentItem == nil, bookmarkID == nil else { return }
        DispatchQueue.main.async { [weak self] in
            guard let self, webView.backForwardList.currentItem == nil else { return }
            self.closeFromPage()
        }
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        // The page went somewhere itself, in place of the load Yuri started.
        if navigation !== ownNavigation { ownNavigation = nil }
        syncState()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        if navigation === ownNavigation { ownNavigation = nil }
        syncState()
        // What this load was (typed, a bookmark's first page) doesn't apply to the next one.
        isTypedNavigation = false
        isLoadingBookmarkPage = false
        showError(error, in: webView)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        contentProcessDidTerminate(webView)
    }

    func webView(_ webView: WKWebView, didCommit navigation: WKNavigation!) {
        ownNavigation = nil
        repeatSiteUserAgent(in: webView)
        SignInGuard.shared.didCommit(self)
        markPaintedAfterCommit(webView)
        // The error page's own load keeps the error; any other page replaces it.
        if let errorNavigation, navigation === errorNavigation {
            self.errorNavigation = nil
        } else {
            errorPage = nil
        }
        isLoadingErrorPage = false
        blockedPopups = []
        hoveredLink = nil
        // The new document sets its own handler, if it has one.
        hasAutomaticPictureInPicture = false
        pendingPictureInPicture = nil
        // A new page: questions the previous one asked no longer apply.
        dismissPermissionRequests()
        appLinkRequest = nil
        declinedAppSchemes = []
        downloadsOnPage = 0
        allowsMultipleDownloads = false
        suppressesDialogs = false
        translator.pageDidChange()
        if faviconURL?.host() != webView.url?.host() {
            faviconURL = nil
        }
        // Zoom is remembered per site.
        if let zoom = store?.settings.zoom(forHost: webView.url?.host()), webView.pageZoom != zoom {
            webView.pageZoom = zoom
        }
        syncState()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        syncState()
        guard errorPage == nil else { return }
        profile?.history.record(url: webView.url, title: webView.title, typed: isTypedNavigation)
        isTypedNavigation = false
        if isLoadingBookmarkPage {
            isLoadingBookmarkPage = false
            bookmarkLandingURL = webView.url
        }
        Task { await updateFavicon(for: webView) }
        Task { await translator.pageDidLoad(in: webView) }
        // A search open in the find bar counts the new page's matches.
        (miniBrowser?.find ?? store?.find)?.pageDidLoad(in: webView)
    }
}

// MARK: - WKUIDelegate

extension BrowserTab: WKUIDelegate {
    func webView(
        _ webView: WKWebView,
        createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction,
        windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        // The page's picture-in-picture window (documentPictureInPicture.requestWindow).
        if pendingPictureInPicture != nil, let window = openPictureInPictureWindow(configuration: configuration) {
            return window
        }
        guard allowsPopup(for: navigationAction) else { return nil }
        // From an extension's page to a site: an ordinary tab.
        if extensionContext != nil, let url = navigationAction.request.url, url.scheme == "http" || url.scheme == "https" {
            store?.newTab(url: url, after: self)
            return nil
        }
        // From a mini window: another mini window.
        if let mini = miniBrowser {
            return mini.openPopup(configuration: configuration, from: self)
        }
        logMainWindowRoute("pop-up")
        // A target=_blank link ⌘- or middle-clicked opens behind (⇧ brings it to the front).
        let behind = Self.opensInNewTab(navigationAction) && !navigationAction.modifierFlags.contains(.shift)
        return store?.openPopup(configuration: configuration, opener: self, select: !behind)
    }

    /// The page closed itself (window.close()), or agreed to close after `_tryClose`.
    func webViewDidClose(_ webView: WKWebView) {
        isTryingToClose = false
        closeFromPage()
    }

    /// A link going to a main window tab: if its page sits in a window that isn't a browser
    /// window (a mini window not found), that is recorded (links from mini windows go to mini windows).
    private func logMainWindowRoute(_ kind: String) {
        guard let window = loadedWebView?.window, BrowserStore.store(for: window) == nil else { return }
        MiniBrowser.log.notice("\(kind, privacy: .public) from a page in a non-browser window (\(LogSite.name(window.title), privacy: .public)) went to the main window; mini windows known: \(MiniBrowser.all.count), with windows: \(MiniBrowser.openWindows.count)")
    }

    /// The mini window showing this page, if it is in one.
    var miniBrowser: MiniBrowser? {
        loadedWebView?.window.flatMap(MiniBrowser.browser(for:))
    }

    /// The page closed itself or its last way back is gone: its tab closes, or its mini
    /// window if it is in one (a mini window's page has no row in the sidebar).
    func closeFromPage() {
        if profile?.tabs.contains(where: { $0 === self }) == true {
            store?.close(self, force: true)
        } else if let window = loadedWebView?.window, MiniBrowser.browser(for: window) != nil {
            window.close()
        }
    }

    /// "Leave this page?": the page has unsaved changes (a beforeunload handler). Not public
    /// API (WKUIDelegatePrivate); without it WebKit leaves without asking.
    @objc(_webView:runBeforeUnloadConfirmPanelWithMessage:initiatedByFrame:completionHandler:)
    func runBeforeUnloadPanel(
        _ webView: WKWebView, message: String, frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void
    ) {
        // Show the page being left.
        if let store, store.selectedTab !== self, profile?.tabs.contains(where: { $0 === self }) == true {
            store.select(self)
        }
        isAskingToLeave = true
        let alert = NSAlert()
        alert.messageText = "Leave this page?"
        alert.informativeText = "Changes you made may not be saved."
        alert.addButton(withTitle: "Leave")
        alert.addButton(withTitle: "Stay")
        let finish = { [weak self] (response: NSApplication.ModalResponse) in
            let leave = response == .alertFirstButtonReturn
            self?.isAskingToLeave = false
            if !leave { self?.isTryingToClose = false }
            if !leave, let self { SignInGuard.shared.renewalStopped(self) }
            completionHandler(leave)
        }
        if let window = webView.window ?? store?.window {
            alert.beginSheetModal(for: window, completionHandler: finish)
        } else {
            finish(alert.runModal())
        }
    }

    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async {
        guard !suppressesDialogs else { return }
        let alert = makeAlert(message: message, frame: frame)
        alert.addButton(withTitle: "OK")
        await runDialog(alert, kind: .alert, message: message)
    }

    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String, initiatedByFrame frame: WKFrameInfo) async -> Bool {
        guard !suppressesDialogs else { return false }
        let alert = makeAlert(message: message, frame: frame)
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await runDialog(alert, kind: .confirm, message: message) == .alertFirstButtonReturn
    }

    /// Runs a page's dialog with Chrome's way out of a page that keeps making them (a
    /// loop of alerts would otherwise hold the whole app): "Don't show more dialogs".
    /// In a tab Claude is working in, it's a sheet on the window instead, which Claude can
    /// answer (handle_dialog): a modal alert would stop Yuri answering Claude at all.
    @discardableResult
    private func runDialog(_ alert: NSAlert, kind: AutomationState.OpenDialog.Kind, message: String,
                           field: NSTextField? = nil) async -> NSApplication.ModalResponse {
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "Don't allow this page to show more dialogs"
        let response: NSApplication.ModalResponse
        let automation = AutomationState.shared
        if automation.isActive(self), let window = loadedWebView?.window ?? store?.window, window.attachedSheet == nil {
            let tabID = id
            response = await withCheckedContinuation { continuation in
                automation.dialogs[tabID] = AutomationState.OpenDialog(
                    kind: kind, message: message, defaultText: field?.stringValue
                ) { [weak alert, weak window] accept, text in
                    if let text { field?.stringValue = text }
                    guard let alert, let window else { return }
                    window.endSheet(alert.window, returnCode: accept ? .alertFirstButtonReturn : .alertSecondButtonReturn)
                }
                alert.beginSheetModal(for: window) { response in
                    automation.dialogs[tabID] = nil
                    continuation.resume(returning: response)
                }
            }
        } else {
            response = alert.runModal()
        }
        if alert.suppressionButton?.state == .on { suppressesDialogs = true }
        return response
    }

    func webView(
        _ webView: WKWebView,
        runJavaScriptTextInputPanelWithPrompt prompt: String,
        defaultText: String?,
        initiatedByFrame frame: WKFrameInfo
    ) async -> String? {
        guard !suppressesDialogs else { return nil }
        let alert = makeAlert(message: prompt, frame: frame)
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        alert.accessoryView = field
        alert.addButton(withTitle: "OK")
        alert.addButton(withTitle: "Cancel")
        return await runDialog(alert, kind: .prompt, message: prompt, field: field) == .alertFirstButtonReturn ? field.stringValue : nil
    }

    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo) async -> [URL]? {
        let automation = AutomationState.shared
        // Files Claude chose (file_upload): the chooser is answered without showing it.
        if let urls = automation.pendingUploads.removeValue(forKey: id) {
            automation.uploadAnswered.removeValue(forKey: id)?()
            return parameters.allowsMultipleSelection ? urls : Array(urls.prefix(1))
        }
        // A page Claude works in off screen: a chooser there would be invisible.
        if AutomationStage.contains(webView.window) { return nil }
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.canChooseFiles = true
        // A sheet while Claude works here, so Yuri keeps answering it (see runDialog).
        if automation.isActive(self), let window = webView.window, window.attachedSheet == nil {
            let response = await panel.beginSheetModal(for: window)
            return response == .OK ? panel.urls : nil
        }
        return panel.runModal() == .OK ? panel.urls : nil
    }

    /// A video started or stopped floating (not public API).
    @objc(_webView:hasVideoInPictureInPictureDidChange:)
    func webView(_ webView: WKWebView, hasVideoInPictureInPictureDidChange isActive: Bool) {
        if webView === loadedWebView { isPictureInPictureActive = isActive }
    }

    /// Not public API (WKUIDelegatePrivate, with the configuration's
    /// `_setShouldSendConsoleLogsToUIProcessForTesting:`): the page's console messages, kept for
    /// Claude's read_console_messages.
    @objc(_webView:didReceiveConsoleLogForTesting:)
    func didReceiveConsoleLog(_ webView: WKWebView, message: NSString) {
        AutomationTools.shared.recordConsole(message as String, in: self)
    }

    // MARK: Camera, microphone, location, screen

    /// The async form's Swift name. (Named after the Objective-C method instead, it matched
    /// nothing: WebKit never asked Yuri, showed its own prompt on every visit and remembered
    /// nothing.)
    func webView(
        _ webView: WKWebView, decideMediaCapturePermissionsFor origin: WKSecurityOrigin,
        initiatedBy frame: WKFrameInfo, type: WKMediaCaptureType
    ) async -> WKPermissionDecision {
        let permissions: [SitePermission] = switch type {
        case .camera: [.camera]
        case .microphone: [.microphone]
        default: [.camera, .microphone]
        }
        return await decide(permissions, origin: origin) ? .grant : .deny
    }

    /// Not public API (WKUIDelegatePrivate): without it WebKit refuses every location request.
    @objc(_webView:requestGeolocationPermissionForOrigin:initiatedByFrame:decisionHandler:)
    func requestGeolocationPermission(
        _ webView: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo,
        decisionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        Task { decisionHandler(await decide([.location], origin: origin) ? .grant : .deny) }
    }

    /// Not public API (WKUIDelegatePrivate): the window around the page, for the page's
    /// window.outerWidth, outerHeight, screenX and screenY. Without it they were all 0, which
    /// bot checks (Cloudflare's "verify you are human") read as "no real browser window" and
    /// never let through. A page out of its window (a tab in the background) gets its
    /// browser window's frame, as in Safari.
    @objc(_webView:getWindowFrameWithCompletionHandler:)
    func getWindowFrame(_ webView: WKWebView, completionHandler: @escaping (CGRect) -> Void) {
        let window = webView.window ?? miniBrowser?.window ?? store?.window
        completionHandler(window?.frame ?? NSScreen.main?.visibleFrame ?? .zero)
    }

    /// Not public API (WKUIDelegatePrivate): what navigator.permissions.query() answers. Without
    /// it every site reads "prompt", even one that was allowed, and asks again in its own UI.
    @objc(_webView:queryPermission:forOrigin:completionHandler:)
    func queryPermission(
        _ webView: WKWebView, name: String, origin: WKSecurityOrigin,
        completionHandler: @escaping (WKPermissionDecision) -> Void
    ) {
        let permission: SitePermission? = switch name {
        case "camera": .camera
        case "microphone": .microphone
        case "geolocation": .location
        default: nil
        }
        guard let permission, let profile else { return completionHandler(.prompt) }
        switch profile.decision(for: permission, origin: origin.key) {
        case .allow: completionHandler(.grant)
        case .block: completionHandler(.deny)
        case nil: completionHandler(.prompt)
        }
    }

    /// Not public API (WKUIDelegatePrivate): screen sharing (getDisplayMedia). Allowing it
    /// hands over to macOS's own picker. The answer is never remembered.
    @objc(_webView:requestDisplayCapturePermissionForOrigin:initiatedByFrame:withSystemAudio:decisionHandler:)
    func requestDisplayCapturePermission(
        _ webView: WKWebView, origin: WKSecurityOrigin, frame: WKFrameInfo, withSystemAudio: Bool,
        decisionHandler: @escaping (Int) -> Void
    ) {
        Task {
            let answer = await ask(.screen, origin: origin)
            // WKDisplayCapturePermissionDecision: 0 deny, 1 screen prompt.
            decisionHandler(answer == .allow || answer == .allowOnce ? 1 : 0)
        }
    }

    private func makeAlert(message: String, frame: WKFrameInfo) -> NSAlert {
        let alert = NSAlert()
        alert.messageText = frame.request.url?.host() ?? "This page says"
        alert.informativeText = message
        return alert
    }
}

// MARK: - HTTP authentication (Basic / Digest / NTLM)

extension BrowserTab {
    /// The sign-in sheet for a site that asks for a user name and password.
    private func askForCredentials(
        space: URLProtectionSpace, previous: URLCredential?, failed: Bool, in window: NSWindow
    ) async -> (user: String, password: String, remember: Bool)? {
        let alert = NSAlert()
        alert.messageText = "Sign in to \(space.host)"
        var details: [String] = []
        if let realm = space.realm, !realm.isEmpty { details.append("“\(realm)”") }
        if failed { details.append("The user name or password was incorrect. Try again.") }
        if space.receivesCredentialSecurely == false {
            details.append("Your password will be sent unencrypted.")
        }
        alert.informativeText = details.joined(separator: "\n")
        alert.addButton(withTitle: "Sign In")
        alert.addButton(withTitle: "Cancel")

        let user = NSTextField(string: previous?.user ?? "")
        user.placeholderString = "User name"
        let password = NSSecureTextField(string: "")
        password.placeholderString = "Password"
        let remember = NSButton(checkboxWithTitle: "Remember this password", target: nil, action: nil)
        remember.state = .off
        remember.isHidden = profile?.isEphemeral == true
        let stack = NSStackView(views: [user, password, remember])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        for field in [user, password] {
            field.translatesAutoresizingMaskIntoConstraints = false
            field.widthAnchor.constraint(equalToConstant: 260).isActive = true
        }
        stack.frame = NSRect(x: 0, y: 0, width: 260, height: 82)
        alert.accessoryView = stack
        alert.window.initialFirstResponder = user.stringValue.isEmpty ? user : password

        let response = await withCheckedContinuation { continuation in
            alert.beginSheetModal(for: window) { continuation.resume(returning: $0) }
        }
        guard response == .alertFirstButtonReturn else { return nil }
        return (user.stringValue, password.stringValue, remember.state == .on)
    }
}

// MARK: - Site permissions

extension BrowserTab {
    /// Uses the site's remembered answer, or asks over the page.
    private func decide(_ permissions: [SitePermission], origin: WKSecurityOrigin) async -> Bool {
        guard let profile else { return false }
        let key = origin.key
        let decisions = permissions.map { profile.decision(for: $0, origin: key) }
        if decisions.contains(.block) { return false }
        if decisions.allSatisfy({ $0 == .allow }) { return true }
        let answer = await ask(.site(permissions), origin: origin)
        switch answer {
        case .allow, .block:
            for permission in permissions {
                profile.setDecision(answer == .allow ? .allow : .block, for: permission, origin: key)
            }
            store?.scheduleSave()
            return answer == .allow
        case .allowOnce:
            return true
        case .dismiss:
            return false
        }
    }

    private func ask(_ subject: PermissionRequest.Subject, origin: WKSecurityOrigin) async -> PermissionAnswer {
        await withCheckedContinuation { continuation in
            permissionRequests.append(PermissionRequest(
                origin: origin.key, host: origin.host, subject: subject, continuation: continuation
            ))
        }
    }

    func answer(_ request: PermissionRequest, with answer: PermissionAnswer) {
        permissionRequests.removeAll { $0 === request }
        request.answer(answer)
    }

    private func dismissPermissionRequests() {
        let pending = permissionRequests
        permissionRequests = []
        for request in pending { request.answer(.dismiss) }
    }

    /// The page's origin key ("https://example.com"), for its remembered permissions.
    var originKey: String? {
        guard let url, let scheme = url.scheme, let host = url.host() else { return nil }
        let port = url.port.map { ":\($0)" } ?? ""
        return "\(scheme)://\(host)\(port)"
    }

    // MARK: Camera / microphone / sound controls

    func stopCamera() {
        _webView?.setCameraCaptureState(.none)
    }

    func toggleMicrophoneMute() {
        guard let webView = _webView else { return }
        webView.setMicrophoneCaptureState(webView.microphoneCaptureState == .muted ? .active : .muted)
    }

    func toggleCameraPause() {
        guard let webView = _webView else { return }
        webView.setCameraCaptureState(webView.cameraCaptureState == .muted ? .active : .muted)
    }

    /// Mutes or unmutes the page's sound (not its microphone). Not public API: WebKit's
    /// `_setPageMuted:` with the audio bit of `_WKMediaMutedState`.
    func toggleMute() {
        guard let webView = _webView else { return }
        let getter = NSSelectorFromString("_mediaMutedState")
        let setter = NSSelectorFromString("_setPageMuted:")
        guard webView.responds(to: getter), webView.responds(to: setter) else { return }
        typealias Get = @convention(c) (AnyObject, Selector) -> UInt
        typealias Set = @convention(c) (AnyObject, Selector, UInt) -> Void
        let state = unsafeBitCast(webView.method(for: getter), to: Get.self)(webView, getter)
        let muted = state & 1 == 0
        let newState = muted ? state | 1 : state & ~UInt(1)
        unsafeBitCast(webView.method(for: setter), to: Set.self)(webView, setter, newState)
        isMuted = muted
    }
}

/// Key-value observation by name, for a property Swift cannot name (not public API).
final class KeyPathObserver: NSObject {
    private let object: NSObject
    private let keyPath: String
    private let onChange: () -> Void

    init(_ object: NSObject, keyPath: String, onChange: @escaping () -> Void) {
        self.object = object
        self.keyPath = keyPath
        self.onChange = onChange
        super.init()
        object.addObserver(self, forKeyPath: keyPath, options: [], context: nil)
    }

    override func observeValue(
        forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?
    ) {
        onChange()
    }

    deinit {
        object.removeObserver(self, forKeyPath: keyPath)
    }
}

// MARK: - Opening links and closing

extension BrowserTab {
    /// A person clicked or typed (not a page script faking a click). Not public API
    /// (`_isUserInitiated`); without it, taken as a person's.
    static func isUserInitiated(_ action: WKNavigationAction) -> Bool {
        let selector = NSSelectorFromString("_isUserInitiated")
        guard action.responds(to: selector) else { return true }
        return (action.value(forKey: "_isUserInitiated") as? Bool) ?? true
    }

    /// ⌘-click or a middle (wheel) click: the link opens in a new tab.
    static func opensInNewTab(_ action: WKNavigationAction) -> Bool {
        // WebKit's buttonNumber is a bit mask on the Mac (left 1, right 2, middle 4); a right
        // click never follows a link, so 2 is safe to accept as well.
        action.modifierFlags.contains(.command) || action.buttonNumber == 4 || action.buttonNumber == 2
    }

    /// Before the tab closes, the page may ask "Leave this page?" (unsaved changes). Returns
    /// true when closing now waits for the page: it then closes through `webViewDidClose`.
    func askBeforeClosing() -> Bool {
        let selector = NSSelectorFromString("_tryClose")
        guard let webView = loadedWebView, hasContent, errorPage == nil, webView.responds(to: selector) else { return false }
        if isTryingToClose { return true }
        typealias TryClose = @convention(c) (AnyObject, Selector) -> Bool
        // True: closed at once (no page process to ask).
        if unsafeBitCast(webView.method(for: selector), to: TryClose.self)(webView, selector) { return false }
        isTryingToClose = true
        // A page that doesn't answer (hung) still closes.
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self, self.isTryingToClose, !self.isAskingToLeave else { return }
            self.isTryingToClose = false
            self.closeFromPage()
        }
        return true
    }
}

// MARK: - Per-site user agent

extension BrowserTab {
    /// Yuri tells sites it is Safari ("… Version/26.0 Safari/605.1.15", see Profile), as some
    /// serve a lesser page otherwise. Google's editors (Docs, Sheets, Slides, Drawings) are the
    /// exception: told "Safari" with a version, they draw their canvas at a fraction of the
    /// screen's resolution, so documents and sheets look blurry (measured on Sheets: a
    /// 1188-point-wide grid drawn 594 pixels wide instead of 2376). The editors get the same
    /// agent without the Safari version. Only the editors: Drive and the other Google apps take
    /// an agent without a version as an outdated browser ("Update your browser to use Google
    /// Drive").
    private static let googleEditorsAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Safari/605.1.15"

    private static let googleEditorPaths = ["/document", "/spreadsheets", "/presentation", "/drawings"]

    static func userAgentOverride(for url: URL) -> String {
        guard url.host()?.lowercased() == "docs.google.com" else { return "" }
        let path = url.path()
        return googleEditorPaths.contains { path.hasPrefix($0) } ? googleEditorsAgent : ""
    }

    /// The page's agent is set before it loads. The navigation being decided already goes out
    /// with it (measured: links, typed addresses, redirects, pages' own), so nothing is loaded
    /// again for it: that made a link look typed (Sec-Fetch-Site said "none").
    fileprivate func setSiteUserAgent(for action: WKNavigationAction, in webView: WKWebView) {
        guard action.targetFrame?.isMainFrame == true, let url = action.request.url,
              let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return }
        let wanted = Self.userAgentOverride(for: url)
        guard webView.customUserAgent != wanted else { return }
        webView.customUserAgent = wanted
        changedUserAgent = true
    }

    /// Going back or forward can bring back a page WebKit kept in another process, which
    /// missed the change above and still has the agent of the page left then: told again.
    fileprivate func repeatSiteUserAgent(in webView: WKWebView) {
        guard changedUserAgent else { return }
        changedUserAgent = false
        let agent = webView.customUserAgent
        // The same value twice isn't passed on.
        webView.customUserAgent = agent?.isEmpty == false ? "" : Self.googleEditorsAgent
        webView.customUserAgent = agent
    }
}

// MARK: - First frame

extension BrowserTab {
    /// Runs `action` once the page has drawn its first frame (right away if it has).
    func whenPainted(_ action: @escaping () -> Void) {
        if hasPainted { action() } else { paintWaiters.append(action) }
    }

    /// The first committed page is on screen after the next presentation update. Not public
    /// API (`_doAfterNextPresentationUpdate:`); without it, right away.
    fileprivate func markPaintedAfterCommit(_ webView: WKWebView) {
        guard !hasPainted else { return }
        let done: () -> Void = { [weak self] in
            guard let self, !self.hasPainted else { return }
            self.hasPainted = true
            let waiters = self.paintWaiters
            self.paintWaiters = []
            for waiter in waiters { waiter() }
        }
        let selector = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        guard webView.responds(to: selector) else { return done() }
        typealias After = @convention(c) (AnyObject, Selector, @convention(block) () -> Void) -> Void
        let block: @convention(block) () -> Void = { DispatchQueue.main.async(execute: done) }
        unsafeBitCast(webView.method(for: selector), to: After.self)(webView, selector, block)
    }
}
