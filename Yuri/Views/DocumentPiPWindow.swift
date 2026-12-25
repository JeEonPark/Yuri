import AppKit
import SwiftUI
import WebKit

/// The floating window a page builds itself with Document Picture-in-Picture (see DocumentPiP):
/// Google Meet's call controls and tiles, a player's mini controls. It floats above every app
/// and Space like video picture in picture, and has Chrome's two buttons: back to the tab, and
/// close (the page then takes its elements back).
@MainActor
final class DocumentPiPWindow: NSObject, NSWindowDelegate, WKUIDelegate, WKNavigationDelegate {
    static let shared = DocumentPiPWindow()

    private var panel: NSPanel?
    private var webView: WKWebView?
    private(set) weak var tab: BrowserTab?
    private var request: DocumentPiP.Request?
    private var host = ""
    private var closeTimeout: Task<Void, Never>?
    private let framesKey = "documentPiPFrames"
    private static let barHeight: CGFloat = 28

    func isShowing(_ tab: BrowserTab) -> Bool {
        self.tab === tab && webView != nil && panel?.isVisible == true
    }

    /// Opened because the person left the tab (the page's automatic handler): closes when they
    /// come back, as in Chrome.
    func isShowingAutomatically(_ tab: BrowserTab) -> Bool {
        isShowing(tab) && request?.isAutomatic == true
    }

    func owns(_ window: NSWindow?) -> Bool {
        window != nil && window === panel
    }

    /// Shows the page's new picture-in-picture window; returns its web view for WebKit.
    func open(configuration: WKWebViewConfiguration, for tab: BrowserTab, request: DocumentPiP.Request) -> WKWebView {
        if webView != nil { tearDown() }
        let webView = WKWebView(frame: .zero, configuration: configuration)
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.pageZoom = tab.loadedWebView?.pageZoom ?? 1
        webView.underPageBackgroundColor = .black
        self.webView = webView
        self.tab = tab
        self.request = request
        host = tab.url?.host() ?? ""

        let panel = panel ?? makePanel()
        self.panel = panel
        let container = panel.contentView!.subviews.first { $0.identifier == Self.pageID }!
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        container.addSubview(webView)
        (panel.contentView?.subviews.first { $0 is NSHostingView<DocumentPiPBar> } as? NSHostingView<DocumentPiPBar>)?
            .rootView = bar(allowsReturn: request.allowsReturn)
        place(panel, request: request)
        panel.orderFrontRegardless()
        // Leaving a call's tab may have floated the whole page meanwhile: the page's own
        // window replaces it.
        if CallWindow.shared.tab === tab { CallWindow.shared.putBack() }
        return webView
    }

    /// Closes the window the way a page closing it would: the page sees it go (pagehide) and
    /// takes its elements back.
    func close() {
        guard let webView else { return tearDown() }
        // The page first hears it go (pagehide, from DocumentPiP's script), then it closes.
        webView.callAsyncJavaScript(
            "if (typeof window[hook] === 'function') window[hook](); window.close();",
            arguments: ["hook": DocumentPiP.hook], in: nil, in: .page, completionHandler: nil
        )
        // A page that keeps it open (or a stuck one) still loses it.
        closeTimeout?.cancel()
        closeTimeout = Task { [weak self] in
            try? await Task.sleep(for: .seconds(1))
            guard !Task.isCancelled, self?.webView === webView else { return }
            self?.tearDown()
        }
    }

    /// "Back to tab": the tab comes forward and the window closes.
    func returnToTab() {
        guard let tab, let store = tab.homeStore ?? tab.store else { return close() }
        close()
        store.select(tab)
        WindowOpener.showMainWindow(of: store)
    }

    func tabClosed(_ tab: BrowserTab) {
        if self.tab === tab { tearDown() }
    }

    private func tearDown() {
        closeTimeout?.cancel()
        closeTimeout = nil
        if let panel, webView != nil { rememberFrame(of: panel) }
        webView?.uiDelegate = nil
        webView?.navigationDelegate = nil
        webView?.removeFromSuperview()
        webView = nil
        tab = nil
        request = nil
        panel?.orderOut(nil)
    }

    // MARK: - WebKit

    /// The page closed its window (pipWindow.close(), or Yuri's close went through).
    func webViewDidClose(_ webView: WKWebView) {
        if webView === self.webView { tearDown() }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        if webView === self.webView { tearDown() }
    }

    /// Links opened from the window go to the tab's page, as if opened there.
    func webView(
        _ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
        for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures
    ) -> WKWebView? {
        guard let tab, let page = tab.loadedWebView else { return nil }
        return tab.webView(page, createWebViewWith: configuration, for: navigationAction, windowFeatures: windowFeatures)
    }

    /// The window only holds what the page put in it: a link followed inside opens in a tab.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction) async -> WKNavigationActionPolicy {
        guard navigationAction.targetFrame?.isMainFrame != false, let url = navigationAction.request.url,
              url.scheme != "about", url.absoluteString != "" else { return .allow }
        if let store = tab?.homeStore ?? tab?.store {
            _ = store.newTab(url: url, after: tab)
            WindowOpener.showMainWindow(of: store)
        }
        return .cancel
    }

    // MARK: - Window

    private static let pageID = NSUserInterfaceItemIdentifier("pip-page")

    private func bar(allowsReturn: Bool) -> DocumentPiPBar {
        DocumentPiPBar(host: host, allowsReturn: allowsReturn) { [weak self] in self?.returnToTab() }
    }

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered, defer: false
        )
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        // Moved by its strip (WindowDragArea): since macOS 27 the system no longer drags a window
        // by a background SwiftUI draws.
        panel.isMovableByWindowBackground = false
        panel.isMovable = false
        panel.level = .floating
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.minSize = NSSize(width: 240, height: 120)
        panel.backgroundColor = .black
        panel.delegate = self

        let content = NSView()
        let page = NSView()
        page.identifier = Self.pageID
        page.wantsLayer = true
        page.translatesAutoresizingMaskIntoConstraints = false
        let bar = NSHostingView(rootView: bar(allowsReturn: true))
        // The strip is the title bar: no room left for one above its content.
        bar.safeAreaRegions = []
        bar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(page)
        content.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: Self.barHeight),
            page.topAnchor.constraint(equalTo: bar.bottomAnchor),
            page.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        panel.contentView = content
        return panel
    }

    /// Where the site's window was last left, at its size (as Chrome remembers it); else the
    /// size the page asked for, at the top right of the screen.
    private func place(_ panel: NSPanel, request: DocumentPiP.Request) {
        let saved = (UserDefaults.standard.dictionary(forKey: framesKey)?[host] as? String).map(NSRectFromString)
        if let saved, !request.prefersInitialPlacement,
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) {
            panel.setFrame(saved, display: false)
            return
        }
        let screen = (tab?.loadedWebView?.window?.screen ?? NSScreen.main)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        // The page's size is its document's; at most 80% of the screen, as in Chrome.
        let asked = request.size ?? CGSize(width: 400, height: 300)
        let width = min(max(asked.width, 240), screen.width * 0.8)
        let height = min(max(asked.height, 120), screen.height * 0.8 - Self.barHeight) + Self.barHeight
        let origin = saved.map { NSPoint(x: $0.minX, y: $0.maxY - height) }
            ?? NSPoint(x: screen.maxX - width - 20, y: screen.maxY - height - 20)
        var frame = NSRect(origin: origin, size: CGSize(width: width, height: height))
        if !screen.contains(frame) { frame.origin = NSPoint(x: screen.maxX - width - 20, y: screen.maxY - height - 20) }
        panel.setFrame(frame, display: false)
    }

    func windowDidMove(_ notification: Notification) { if let panel, webView != nil { rememberFrame(of: panel) } }
    func windowDidEndLiveResize(_ notification: Notification) { if let panel, webView != nil { rememberFrame(of: panel) } }

    /// The close button: the page takes its elements back (the call carries on in its tab).
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        close()
        return false
    }

    /// Kept by site, so never for a private window's page.
    private func rememberFrame(of panel: NSPanel) {
        guard !host.isEmpty, webView?.configuration.websiteDataStore.isPersistent == true else { return }
        var frames = UserDefaults.standard.dictionary(forKey: framesKey) ?? [:]
        frames[host] = NSStringFromRect(panel.frame)
        UserDefaults.standard.set(frames, forKey: framesKey)
    }
}

/// The strip above the page's window: the site, back to its tab (drag it to move the window).
struct DocumentPiPBar: View {
    let host: String
    let allowsReturn: Bool
    let onReturn: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Text(host)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .truncationMode(.middle)
                .padding(.leading, 64)
                .allowsHitTesting(false)
            Spacer(minLength: 8)
            if allowsReturn {
                Button(action: onReturn) {
                    Label("Back to Tab", systemImage: "arrow.up.left.square")
                        .font(.system(size: 11, weight: .medium))
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Show the page in its tab")
            }
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WindowDragArea())
        .background(.regularMaterial)
    }
}
