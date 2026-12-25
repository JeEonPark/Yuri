import AppKit
import CryptoKit
import WebKit

/// A page that could not be opened: shown in place of the page, at its address, so the
/// address bar keeps the address and Reload tries again.
struct ErrorPage: Equatable {
    enum Kind: Equatable {
        case offline
        case notFound
        case timedOut
        case cannotConnect
        /// The site's certificate is not trusted; `canProceed` when the person may go on anyway.
        case certificate(canProceed: Bool)
        case other
    }

    let url: URL
    let kind: Kind
    let detail: String
    /// For an untrusted certificate: what "Visit This Site Anyway" trusts (host, port and
    /// that very certificate; another certificate for the site is asked about again).
    var certificateKey: String?

    /// "host:port#SHA-256 of the server's certificate".
    static func certificateKey(host: String, port: Int, trust: SecTrust) -> String? {
        guard let leaf = (SecTrustCopyCertificateChain(trust) as? [SecCertificate])?.first else { return nil }
        let digest = SHA256.hash(data: SecCertificateCopyData(leaf) as Data)
        return "\(host.lowercased()):\(port)#" + digest.map { String(format: "%02x", $0) }.joined()
    }

    /// Links on the error page ("yuri-action://retry") come back to the tab as actions.
    static let actionScheme = "yuri-action"

    /// Nil for failures that are not errors to show (a cancelled load, a download).
    init?(error: Error, fallbackURL: URL?) {
        let error = error as NSError
        let failing = error.userInfo[NSURLErrorFailingURLErrorKey] as? URL
            ?? (error.userInfo[NSURLErrorFailingURLStringErrorKey] as? String).flatMap(URL.init(string:))
        guard let url = failing ?? fallbackURL else { return nil }
        if error.domain == NSURLErrorDomain, error.code == NSURLErrorCancelled { return nil }
        // WebKit: 102 = the load turned into a download (or was replaced), 204 = handled by a plug-in.
        if error.domain == "WebKitErrorDomain", [102, 204].contains(error.code) { return nil }
        self.url = url
        detail = "\(error.localizedDescription) (\(error.domain) \(error.code))"
        guard error.domain == NSURLErrorDomain else {
            kind = .other
            return
        }
        switch error.code {
        case NSURLErrorNotConnectedToInternet, NSURLErrorDataNotAllowed, NSURLErrorInternationalRoamingOff:
            kind = .offline
        case NSURLErrorCannotFindHost, NSURLErrorDNSLookupFailed:
            kind = .notFound
        case NSURLErrorTimedOut:
            kind = .timedOut
        case NSURLErrorCannotConnectToHost, NSURLErrorNetworkConnectionLost:
            kind = .cannotConnect
        case NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateUntrusted,
             NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid:
            if let host = url.host(), let trustObject = error.userInfo[NSURLErrorFailingURLPeerTrustErrorKey],
               CFGetTypeID(trustObject as CFTypeRef) == SecTrustGetTypeID() {
                let port = url.port ?? (url.scheme?.lowercased() == "http" ? 80 : 443)
                certificateKey = Self.certificateKey(host: host, port: port, trust: trustObject as! SecTrust)
            }
            // Without the certificate to trust, there is nothing to go on with.
            kind = .certificate(canProceed: certificateKey != nil)
        case NSURLErrorSecureConnectionFailed, NSURLErrorClientCertificateRejected, NSURLErrorClientCertificateRequired:
            kind = .certificate(canProceed: false)
        default:
            kind = .other
        }
    }

    var host: String { url.host() ?? url.absoluteString }

    private var title: String {
        switch kind {
        case .offline: "You're offline"
        case .notFound: "Can't find this site"
        case .timedOut: "This site took too long to respond"
        case .cannotConnect: "Can't connect to this site"
        case .certificate: "This connection isn't private"
        case .other: "Can't open this page"
        }
    }

    private var message: String {
        switch kind {
        case .offline:
            "Check your Wi-Fi or network connection, then try again."
        case .notFound:
            "“\(host)” doesn't seem to exist. Check the address for typos."
        case .timedOut:
            "“\(host)” didn't answer in time. It may be busy or down."
        case .cannotConnect:
            "“\(host)” refused the connection or the connection dropped."
        case .certificate(let canProceed):
            canProceed
                ? "“\(host)” presented a certificate that can't be trusted. Someone could be pretending to be this site to steal passwords or other information."
                : "A secure connection to “\(host)” couldn't be made."
        case .other:
            "Yuri couldn't open “\(host)”."
        }
    }

    private var symbol: String {
        switch kind {
        case .offline: "📡"
        case .certificate: "⚠️"
        default: "🌐"
        }
    }

    var html: String {
        var buttons = #"<a class="primary" href="yuri-action://retry">Try Again</a>"#
        if case .certificate(let canProceed) = kind {
            buttons = #"<a class="primary" href="yuri-action://back">Go Back</a>"#
            if canProceed {
                buttons += #"<a class="quiet" href="yuri-action://proceed">Visit This Site Anyway</a>"#
            }
        }
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>\(Self.escape(title))</title>
        <meta name="color-scheme" content="light dark">
        <style>
          :root { color-scheme: light dark; --fg: #1d1d1f; --muted: #6e6e73; --bg: #ffffff; --button: #0a84ff; }
          @media (prefers-color-scheme: dark) { :root { --fg: #f5f5f7; --muted: #a1a1a6; --bg: #1e1e1e; } }
          html, body { height: 100%; margin: 0; background: var(--bg); color: var(--fg);
            font: 14px -apple-system, system-ui, sans-serif; }
          main { box-sizing: border-box; min-height: 100%; display: flex; flex-direction: column;
            align-items: center; justify-content: center; padding: 40px; text-align: center; }
          .symbol { font-size: 40px; margin-bottom: 18px; }
          h1 { font-size: 22px; font-weight: 600; margin: 0 0 10px; }
          p { max-width: 460px; line-height: 1.5; color: var(--muted); margin: 0 0 24px; }
          .buttons { display: flex; flex-direction: column; align-items: center; gap: 12px; }
          a { text-decoration: none; }
          .primary { background: var(--button); color: white; padding: 8px 20px; border-radius: 999px; font-weight: 500; }
          .quiet { color: var(--muted); font-size: 12px; text-decoration: underline; }
          .detail { margin-top: 36px; font-size: 11px; color: var(--muted); opacity: 0.7; }
        </style></head><body><main>
          <div class="symbol">\(symbol)</div>
          <h1>\(Self.escape(title))</h1>
          <p>\(Self.escape(message))</p>
          <div class="buttons">\(buttons)</div>
          <div class="detail">\(Self.escape(detail))</div>
        </main></body></html>
        """
    }

    private static func escape(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;").replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;").replacingOccurrences(of: "\"", with: "&quot;")
    }
}

// MARK: - Tab: failures, error pages, crashes, other apps' links

extension BrowserTab {
    /// Shows the error page for a failed load (in place of the page, at its address).
    func showError(_ error: Error, in webView: WKWebView) {
        guard let page = ErrorPage(error: error, fallbackURL: url) else { return }
        errorPage = page
        isLoadingErrorPage = true
        errorNavigation = webView.loadSimulatedRequest(URLRequest(url: page.url), responseHTML: page.html)
    }

    /// A link on the error page.
    func handleErrorPageAction(_ url: URL) {
        guard let page = errorPage else { return }
        switch url.host() {
        case "retry":
            load(page.url)
        case "back":
            if loadedWebView?.canGoBack == true { goBack() } else { closeFromPage() }
        case "proceed":
            guard case .certificate(true) = page.kind, let key = page.certificateKey else { return }
            // The person's click, not one of Claude's still on its way.
            guard AutomationState.shared.activity[id] == nil else { return }
            // Trusted for this session only, like other browsers.
            profile?.certificateExceptions.insert(key)
            load(page.url)
        default:
            break
        }
    }

    /// The page's web content process died (it crashed or used too much memory): reload it
    /// now if it is on screen, otherwise when it is shown next.
    func contentProcessDidTerminate(_ webView: WKWebView) {
        cameraState = .none
        microphoneState = .none
        isPlayingAudio = false
        // Crashed again right after being reloaded: an error page instead of a reload loop.
        let crashedRecently = lastCrash.map { Date().timeIntervalSince($0) < 20 } ?? false
        lastCrash = Date()
        if crashedRecently {
            needsReloadAfterCrash = false
            var info: [String: Any] = [NSLocalizedDescriptionKey: "The page stopped working several times in a row"]
            if let url { info[NSURLErrorFailingURLErrorKey] = url }
            showError(NSError(domain: "YuriPageCrash", code: 1, userInfo: info), in: webView)
            return
        }
        if webView.window != nil {
            reloadAfterCrash()
        } else {
            needsReloadAfterCrash = true
        }
    }

    func reloadAfterCrash() {
        guard let webView = loadedWebView else { return }
        needsReloadAfterCrash = false
        if webView.backForwardList.currentItem != nil {
            webView.reload()
        } else if let url {
            load(url)
        }
        store?.showToast("This page was reloaded because a problem occurred")
    }

    /// Links to other apps (mailto:, zoommtg:, slack:, …), clicked or from a redirect page
    /// ("You'll be redirected…"): asks "Open “Slack”?" first, like Chrome, unless the site
    /// is always allowed to. Returns true when the URL is not for the web view.
    func openInOtherApp(_ action: WKNavigationAction, in webView: WKWebView) -> Bool {
        guard let url = action.request.url, let scheme = url.scheme?.lowercased(),
              !Self.webSchemes.contains(scheme) else { return false }
        guard let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) else { return true }
        // Who is asking: the frame that started it (redirect pages may use an iframe). A frame
        // with no origin of its own (sandboxed, data:) is never taken for the page.
        let source = action.sourceFrame
        let hasOrigin = !source.securityOrigin.host.isEmpty
        let origin = hasOrigin ? source.securityOrigin.key : ""
        let host = hasOrigin ? source.securityOrigin.host : (source.isMainFrame ? "This page" : "A frame on this page")
        if hasOrigin, profile?.allowsAppLinks(scheme, from: origin) == true {
            NSWorkspace.shared.open(url)
            return true
        }
        // Turned down here already, or a page retrying while the question is up.
        guard !declinedAppSchemes.contains(scheme), appLinkRequest?.scheme != scheme || appLinkRequest?.origin != origin else {
            return true
        }
        appLinkRequest = AppLinkRequest(url: url, scheme: scheme, origin: origin, host: host, appURL: appURL)
        return true
    }

    /// Whether the page may start this download: its first freely; more ask once (Chrome's
    /// "download multiple files"), so a page can't fill the Downloads folder on its own.
    func allowsDownload() -> Bool {
        downloadsOnPage += 1
        guard downloadsOnPage > 1, !allowsMultipleDownloads else { return true }
        let alert = NSAlert()
        alert.messageText = "Allow “\(url?.host() ?? "this page")” to download multiple files?"
        alert.informativeText = "The page is trying to download another file."
        alert.addButton(withTitle: "Allow")
        alert.addButton(withTitle: "Don't Allow")
        let allowed = alert.runModal() == .alertFirstButtonReturn
        allowsMultipleDownloads = allowed
        if !allowed { downloadsOnPage = 1 }
        return allowed
    }

    /// The answer to "Open “Slack”?".
    func answerAppLink(_ request: AppLinkRequest, open: Bool, always: Bool) {
        guard appLinkRequest === request else { return }
        appLinkRequest = nil
        defer {
            // A tab opened only for this link (nothing else in it) goes once answered.
            if loadedWebView?.backForwardList.currentItem == nil, !isLoading { closeFromPage() }
        }
        if open {
            if always, request.canRemember {
                profile?.setAllowsAppLinks(true, scheme: request.scheme, from: request.origin)
                store?.scheduleSave()
            }
            NSWorkspace.shared.open(request.url)
        } else {
            declinedAppSchemes.insert(request.scheme)
        }
    }

    private static let webSchemes: Set<String> = [
        "http", "https", "file", "about", "data", "blob", "javascript", "webkit-extension",
        "safari-web-extension", "x-apple-data-detectors",
    ]

    // MARK: Picture in picture

    /// Whether the page has something to float: its own picture-in-picture window (Meet's,
    /// see DocumentPiP), or a video.
    var canTogglePictureInPicture: Bool {
        hasAutomaticPictureInPicture || DocumentPiPWindow.shared.isShowing(self) || canToggleVideoPictureInPicture
    }

    /// The page, with WebKit's picture-in-picture answers up to date: until told to look for
    /// the page's playing video, WebKit says there is none (not public API).
    private var videoWebView: WKWebView? {
        let update = NSSelectorFromString("_updateMediaPlaybackControlsManager")
        if let webView = loadedWebView, webView.responds(to: update) { webView.perform(update) }
        return loadedWebView
    }

    /// Whether the page has a video that can float in its own window.
    var canToggleVideoPictureInPicture: Bool {
        guard let webView = videoWebView, webView.responds(to: NSSelectorFromString("_canTogglePictureInPicture")) else {
            return false
        }
        return (webView.value(forKey: "_canTogglePictureInPicture") as? Bool) ?? false
    }

    /// Worth floating when the person leaves it: a call (camera or microphone on) or
    /// something playing, with a video that can float.
    var wantsAutomaticPictureInPicture: Bool {
        guard loadedWebView != nil, cameraState == .active || microphoneState == .active || isPlayingAudio else { return false }
        return canToggleVideoPictureInPicture && !isPictureInPictureActive
    }

    /// Floats the page's video in its own window (or puts it back). Not public API: the
    /// same WebKit entry point as Safari's picture-in-picture button.
    func togglePictureInPicture() {
        // The page's own window: closed, or asked for (as Chrome's picture-in-picture
        // button does for a page with the handler).
        if DocumentPiPWindow.shared.isShowing(self) {
            return DocumentPiPWindow.shared.close()
        }
        if hasAutomaticPictureInPicture, !isPictureInPictureActive {
            Task { @MainActor in
                if await !enterAutomaticPictureInPicture(leavingTab: false), canToggleVideoPictureInPicture { toggleVideoPictureInPicture() }
            }
            return
        }
        toggleVideoPictureInPicture()
    }

    private func toggleVideoPictureInPicture() {
        let selector = NSSelectorFromString("_togglePictureInPicture")
        guard let webView = videoWebView, webView.responds(to: selector) else { return }
        webView.perform(selector)
    }

    // MARK: Pop-ups

    /// Whether a page-opened window may open: always when the person clicked something;
    /// otherwise only if the site's pop-ups are allowed. Blocked ones are listed in the
    /// address bar.
    func allowsPopup(for action: WKNavigationAction) -> Bool {
        let selector = NSSelectorFromString("_isUserInitiated")
        let userInitiated = action.responds(to: selector) ? (action.value(forKey: "_isUserInitiated") as? Bool) ?? true : true
        if userInitiated { return true }
        if let origin = originKey, profile?.decision(for: .popups, origin: origin) == .allow { return true }
        // A page firing pop-ups on a timer: the list stays short and without repeats.
        if let target = action.request.url, !blockedPopups.contains(target) {
            blockedPopups.append(target)
            if blockedPopups.count > 20 { blockedPopups.removeFirst(blockedPopups.count - 20) }
        }
        return false
    }
}
