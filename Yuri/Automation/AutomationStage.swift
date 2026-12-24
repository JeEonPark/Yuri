import AppKit
import WebKit

/// Where Claude works in a tab the person isn't looking at: an invisible window off every
/// screen, holding the tab's page at the size of its browser window's page area. Yuri doesn't
/// switch tabs under the person; if they open the tab themselves, its window takes the page
/// back as usual. A page is let go a while after Claude's last action in it.
///
/// macOS brings windows that are off every screen back onto one when displays change (a
/// monitor unplugged): the stage then sat behind Yuri's see-through window, a blank card
/// flickering through it. So the stage is clear, is put back off screen whenever it moves or
/// the displays change, and leaves the screen list entirely when it holds no page.
@MainActor
enum AutomationStage {
    private static var window: NSWindow?
    private static var releases: [ObjectIdentifier: DispatchWorkItem] = [:]
    private static var observers: [NSObjectProtocol] = []
    /// How long a page stays after Claude's last action in it.
    private static let keep: TimeInterval = 60

    static func contains(_ window: NSWindow?) -> Bool {
        window != nil && window === self.window
    }

    /// Puts the page in the stage (if it isn't on screen anywhere) at `size`.
    static func host(_ webView: WKWebView, size: CGSize) {
        let window = stageWindow(size: size)
        guard let content = window.contentView else { return }
        if webView.superview !== content {
            webView.removeFromSuperview()
            webView.frame = content.bounds
            webView.autoresizingMask = [.width, .height]
            content.addSubview(webView)
        }
        if !window.isVisible { window.orderBack(nil) }
        scheduleRelease(of: webView)
    }

    private static func scheduleRelease(of webView: WKWebView) {
        let key = ObjectIdentifier(webView)
        releases[key]?.cancel()
        let release = DispatchWorkItem { [weak webView] in
            releases[key] = nil
            guard let webView, contains(webView.window) else { return }
            webView.removeFromSuperview()
            // Nothing left to hold: off the window list too.
            if window?.contentView?.subviews.isEmpty == true { window?.orderOut(nil) }
        }
        releases[key] = release
        DispatchQueue.main.asyncAfter(deadline: .now() + keep, execute: release)
    }

    /// Off every screen: left of and below all of them. (Borderless: AppKit moves a titled
    /// window back onto a screen.)
    private static func offScreenFrame(size: CGSize) -> CGRect {
        let screens = NSScreen.screens.map(\.frame)
        let origin = CGPoint(x: (screens.map(\.minX).min() ?? 0) - size.width - 4000,
                             y: (screens.map(\.minY).min() ?? 0) - size.height - 4000)
        return CGRect(origin: origin, size: size)
    }

    /// Back off screen if macOS moved it onto one.
    private static func keepOffScreen() {
        guard let window else { return }
        let frame = offScreenFrame(size: window.frame.size)
        if window.frame.origin != frame.origin { window.setFrame(frame, display: false) }
    }

    private static func stageWindow(size: CGSize) -> NSWindow {
        let size = CGSize(width: max(400, size.width), height: max(300, size.height))
        let frame = offScreenFrame(size: size)
        if let window {
            if window.frame != frame { window.setFrame(frame, display: false) }
            return window
        }
        let window = NSWindow(contentRect: frame, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.ignoresMouseEvents = true
        window.hasShadow = false
        // Clear: if it ever lands on a screen, nothing but the page shows.
        window.isOpaque = false
        window.backgroundColor = .clear
        window.isExcludedFromWindowsMenu = true
        window.collectionBehavior = [.transient, .ignoresCycle, .stationary]
        window.contentView = NSView(frame: CGRect(origin: .zero, size: size))
        window.setFrame(frame, display: false)
        // Behind Yuri's own windows, and never made key or brought forward.
        window.orderBack(nil)
        self.window = window
        observers = [
            NotificationCenter.default.addObserver(forName: NSWindow.didMoveNotification, object: window, queue: .main) { _ in
                MainActor.assumeIsolated { keepOffScreen() }
            },
            NotificationCenter.default.addObserver(
                forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main
            ) { _ in
                MainActor.assumeIsolated { keepOffScreen() }
            },
        ]
        return window
    }
}
