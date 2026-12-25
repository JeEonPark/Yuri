import AppKit
import SwiftUI
import WebKit

/// A call keeps going when you leave its tab (as in Arc): the page itself (Google Meet,
/// Zoom…) moves into a small window that floats above everything; going back to the tab
/// puts it back. Unlike video picture-in-picture, this doesn't depend on the page having
/// one video WebKit can pick: the whole call is there, mute button and all.
///
/// Pages with their own picture-in-picture window (Google Meet's, see DocumentPiP) open that
/// instead; this is for the others. The page is zoomed out to fit, so it keeps the layout it
/// has in a full window (a call page squeezed to 420 points wide hid its buttons).
@MainActor
final class CallWindow: NSObject, NSWindowDelegate {
    static let shared = CallWindow()

    private var panel: NSPanel?
    private(set) weak var tab: BrowserTab?
    private let frameKey = "callWindowFrame"
    /// The floating page and its own zoom, given back when it leaves.
    private weak var zoomedWebView: WKWebView?
    private var pageZoom: CGFloat = 1
    /// The width a call page is laid out at (zoomed out to fit the window).
    private static let layoutWidth: CGFloat = 760

    /// The page uses the camera or microphone: a call.
    static func isInCall(_ tab: BrowserTab) -> Bool {
        tab.loadedWebView != nil && (tab.cameraState != .none || tab.microphoneState != .none)
    }

    /// The floating call window is `window`.
    func owns(_ window: NSWindow?) -> Bool {
        window != nil && window === panel
    }

    func isShowing(_ tab: BrowserTab) -> Bool {
        self.tab === tab && panel?.isVisible == true
    }

    /// Floats the call's page.
    func show(_ tab: BrowserTab) {
        guard let webView = tab.loadedWebView else { return }
        if self.tab !== tab { putBack() }
        self.tab = tab
        let panel = panel ?? makePanel()
        self.panel = panel
        let container = panel.contentView!.subviews.first { $0.identifier == Self.pageID }!
        webView.frame = container.bounds
        webView.autoresizingMask = [.width, .height]
        webView.movingBetweenWindows(webView.window != nil && webView.window !== panel) {
            container.addSubview(webView)
        }
        if zoomedWebView !== webView {
            restoreZoom()
            zoomedWebView = webView
            pageZoom = webView.pageZoom
        }
        fitZoom()
        panel.orderFrontRegardless()
    }

    /// Zoomed out so the page has `layoutWidth` points to lay out in.
    private func fitZoom() {
        // The window's width: the page view may not be laid out yet.
        guard let webView = zoomedWebView, let panel, webView.window === panel,
              let width = panel.contentView?.bounds.width, width > 0 else { return }
        let zoom = pageZoom * max(0.5, min(1, width / Self.layoutWidth))
        if abs(webView.pageZoom - zoom) > 0.01 { webView.pageZoom = zoom }
    }

    private func restoreZoom() {
        if let webView = zoomedWebView, webView.pageZoom != pageZoom { webView.pageZoom = pageZoom }
        zoomedWebView = nil
    }

    /// Takes the page out of the floating window (the tab shows it again when selected).
    func putBack() {
        restoreZoom()
        // Whatever page is in the panel leaves it (also one whose tab is already gone).
        if let page = panel?.contentView?.subviews.first(where: { $0.identifier == Self.pageID }) {
            for view in page.subviews { view.removeFromSuperview() }
        }
        tab = nil
        panel?.orderOut(nil)
    }

    /// "Back to tab": the tab's window comes forward with the tab selected.
    private func returnToTab() {
        guard let tab, let store = tab.homeStore ?? tab.store else { return putBack() }
        putBack()
        store.select(tab)
        WindowOpener.showMainWindow(of: store)
    }

    // MARK: - Window

    private static let pageID = NSUserInterfaceItemIdentifier("call-page")

    private func makePanel() -> NSPanel {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 330),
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
        panel.minSize = NSSize(width: 240, height: 160)
        panel.delegate = self

        let content = NSView()
        let page = NSView()
        page.identifier = Self.pageID
        page.wantsLayer = true
        page.translatesAutoresizingMaskIntoConstraints = false
        let bar = NSHostingView(rootView: CallWindowBar { [weak self] in self?.returnToTab() })
        // The strip is the title bar: no room left for one above its content.
        bar.safeAreaRegions = []
        bar.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(page)
        content.addSubview(bar)
        NSLayoutConstraint.activate([
            bar.topAnchor.constraint(equalTo: content.topAnchor),
            bar.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            bar.heightAnchor.constraint(equalToConstant: 28),
            page.topAnchor.constraint(equalTo: bar.bottomAnchor),
            page.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            page.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            page.bottomAnchor.constraint(equalTo: content.bottomAnchor),
        ])
        panel.contentView = content

        // Where it was last left; else the top right of the screen.
        if let saved = UserDefaults.standard.string(forKey: frameKey).map(NSRectFromString),
           NSScreen.screens.contains(where: { $0.visibleFrame.intersects(saved) }) {
            panel.setFrame(saved, display: false)
        } else if let visible = NSScreen.main?.visibleFrame {
            panel.setFrameTopLeftPoint(NSPoint(x: visible.maxX - 500, y: visible.maxY - 20))
        }
        return panel
    }

    func windowDidMove(_ notification: Notification) { rememberFrame() }
    func windowDidResize(_ notification: Notification) { fitZoom() }
    func windowDidEndLiveResize(_ notification: Notification) { rememberFrame() }

    /// The close button: the call carries on in its tab, just not on screen.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        putBack()
        return false
    }

    /// A private window's call leaves nothing behind, not even where it floated.
    private func rememberFrame() {
        guard let panel, zoomedWebView?.configuration.websiteDataStore.isPersistent != false else { return }
        UserDefaults.standard.set(NSStringFromRect(panel.frame), forKey: frameKey)
    }
}

/// The floating call window's strip: drag it to move the window; back to the tab.
private struct CallWindowBar: View {
    let onReturn: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Spacer()
            Button(action: onReturn) {
                Label("Back to Tab", systemImage: "arrow.up.left.square")
                    .font(.system(size: 11, weight: .medium))
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Show the call in its tab")
        }
        .padding(.horizontal, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(WindowDragArea())
        .background(.regularMaterial)
    }
}
