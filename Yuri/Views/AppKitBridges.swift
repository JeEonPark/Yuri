import SwiftUI
import WebKit
import os

/// Hosts the selected tab's WKWebView. Tabs keep their own web views alive,
/// so switching tabs only swaps which one is attached here. Without a tab: the start page.
struct WebContainer: NSViewRepresentable {
    let tab: BrowserTab?
    /// The window's, for the start page (a mini window has its own).
    var store: BrowserStore?

    func makeNSView(context: Context) -> WebContainerView {
        let container = WebContainerView()
        // Rounded corners come from the SwiftUI clip shape (concentric with the window).
        container.wantsLayer = true
        return container
    }

    func updateNSView(_ container: WebContainerView, context: Context) {
        // Another profile fades in (its sidebar slides in meanwhile); another tab is just there.
        let profileID = tab?.profile?.id ?? store?.activeProfileID
        let fades = container.profileID != nil && container.profileID != profileID
        container.profileID = profileID
        guard let tab else {
            if let store { container.showStartPage(of: store, fades: fades) }
            return
        }
        let webView = tab.webView
        // Already here (a page that went elsewhere, the floating call window or a mini window,
        // comes back in again).
        guard !(container.current === webView && webView.superview === container) else { return }
        // A floating call this window now shows again: the page moves straight from the call
        // window into this one, and then the call window goes.
        let wasFloating = CallWindow.shared.isShowing(tab)
        defer { if wasFloating { CallWindow.shared.putBack() } }
        // Its page crashed while in the background.
        if tab.needsReloadAfterCrash {
            DispatchQueue.main.async { tab.reloadAfterCrash() }
        }
        // Coming from another window (the mini window's ⌘O, "Show Here"), not from being
        // hidden behind another tab.
        let isMovingWindows = webView.superview != nil && webView.superview !== container
        container.show(webView, isPainted: tab.hasPainted, fades: fades)
        if isMovingWindows { Self.refreshVisibility(of: webView) }
    }

    /// WebKit took the page as off screen while it was between windows (its old window was
    /// closing) and sometimes kept it that way: a gray page until the window was switched
    /// away and back. Hiding and showing it again on the next turns makes WebKit look again.
    private static func refreshVisibility(of webView: WKWebView) {
        DispatchQueue.main.async {
            webView.isHidden = true
            DispatchQueue.main.async { webView.isHidden = false }
        }
    }
}

/// Holds the page on show. Switching tabs shows the new tab right away: a page that has
/// drawn before goes in underneath for at most a frame (no gray flash while it puts its
/// frame up); one still loading replaces the old page at once, on a blank page like
/// other browsers, never leaving the previous tab's page up while it loads.
final class WebContainerView: NSView {
    private(set) weak var current: WKWebView?
    /// The profile whose page is on show.
    var profileID: UUID?
    private var startPage: NSView?
    private static let fadeKey = "yuri.fade"
    private static let fadeDuration: CFTimeInterval = 0.16
    /// Page moves between windows, for finding a blank page's cause:
    /// `log show --predicate 'subsystem == "app.yuri.Yuri" && category == "pages"' --last 10m`
    static let log = Logger(subsystem: "app.yuri.Yuri", category: "pages")

    private static let all = NSHashTable<WebContainerView>.weakObjects()
    /// The page came in while this window wasn't on screen: WebKit may take it as hidden, so
    /// it is nudged to draw once the window shows.
    private var arrivedWhileHidden = false
    private var visibilityObserver: NSObjectProtocol?

    deinit {
        if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let visibilityObserver { NotificationCenter.default.removeObserver(visibilityObserver) }
        visibilityObserver = nil
        guard let window else {
            handBackPage()
            return
        }
        Self.all.add(self)
        visibilityObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didChangeOcclusionStateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.windowVisibilityChanged() }
        }
    }

    private var isOnScreen: Bool {
        window?.isVisible == true && window?.occlusionState.contains(.visible) == true
    }

    /// While a window is being rebuilt (⌘O into a main window that was off screen), SwiftUI can
    /// make a second page area that takes the page and is then thrown away, leaving the page
    /// area on screen empty: the gray page (seen in the log). A page area leaving its window
    /// with the page still in it hands the page back to the one that shows it.
    private func handBackPage() {
        guard let page = current, page.superview === self else { return }
        DispatchQueue.main.async { [weak page] in
            guard let page, page.window == nil else { return }
            guard let other = Self.all.allObjects.first(where: { $0.current === page && $0.window != nil }) else { return }
            Self.log.notice("page \(LogSite.name(page.url?.host()), privacy: .public) handed back from a page area that left its window")
            other.show(page, isPainted: true)
        }
    }

    /// The window came on screen: a page that went elsewhere meanwhile comes back, and one that
    /// arrived while it was off screen is made to draw.
    private func windowVisibilityChanged() {
        guard isOnScreen, let page = current else { return }
        if page.superview !== self {
            let shownElsewhere = Self.all.allObjects.contains { $0 !== self && page.superview === $0 && $0.isOnScreen }
            guard !shownElsewhere else { return }
            Self.log.notice("page \(LogSite.name(page.url?.host()), privacy: .public) taken back by its page area as the window showed")
            show(page, isPainted: true)
        } else if arrivedWhileHidden {
            arrivedWhileHidden = false
            Self.log.notice("page \(LogSite.name(page.url?.host()), privacy: .public) nudged to draw as its window showed")
            page.isHidden = true
            DispatchQueue.main.async { page.isHidden = false }
        }
    }

    /// The page area of `window` (the main window's, a ⌘N window's…).
    static func container(in window: NSWindow?) -> WebContainerView? {
        guard let window else { return nil }
        return all.allObjects.first { $0.window === window }
    }

    override func updateLayer() {
        // What shows before a page has drawn: a blank page, not the gray card.
        layer?.backgroundColor = NSColor.textBackgroundColor.cgColor
    }

    override var wantsUpdateLayer: Bool { true }

    /// `isPainted`: the tab's page has drawn before (see BrowserTab.hasPainted).
    /// `fades`: the old page fades out over the new one, once that has drawn.
    func show(_ webView: WKWebView, isPainted: Bool, fades: Bool = false) {
        current = webView
        webView.frame = bounds
        webView.autoresizingMask = [.width, .height]
        if webView.superview !== self {
            let isMovingWindows = webView.window != nil && webView.window !== window
            let comesFromElsewhere = webView.superview != nil || webView.window == nil
            if isMovingWindows || comesFromElsewhere {
                Self.log.notice("""
                    page \(LogSite.name(webView.url?.host()), privacy: .public) moves in: \(isMovingWindows ? "from another window" : "from no window", privacy: .public);                     target window visible=\(self.window?.isVisible ?? false) occluded=\(!(self.window?.occlusionState.contains(.visible) ?? false)) key=\(self.window?.isKeyWindow ?? false)
                    """)
            }
            webView.movingBetweenWindows(isMovingWindows) {
                addSubview(webView, positioned: .below, relativeTo: nil)
            }
            if isMovingWindows || comesFromElsewhere {
                arrivedWhileHidden = !isOnScreen
                Self.makeSureItDraws(webView, in: self)
            }
        }
        // Back while it was still fading out: it comes back from there.
        if fadeIn(webView, fades: fades) { return }
        guard subviews.contains(where: { $0 !== webView }) else { return }
        var swapped = false
        let swap = { [weak self, weak webView] in
            guard !swapped, let self, let webView, self.current === webView else { return }
            swapped = true
            self.leaveOnly(webView, fades: fades)
        }
        guard isPainted else { return swap() }
        Self.afterNextPresentation(of: webView, swap)
        // Never longer than this, even if WebKit is slow to report the frame.
        DispatchQueue.main.asyncAfter(deadline: .now() + (fades ? 0.3 : 0.15), execute: swap)
    }

    /// The start page, in place of a tab's page.
    func showStartPage(of store: BrowserStore, fades: Bool) {
        if current == nil, let startPage, startPage.superview === self, startPage.layer?.animation(forKey: Self.fadeKey) == nil { return }
        current = nil
        let page = startPage ?? {
            let page = NSHostingView(rootView: StartPage().environment(store).background(Color(nsColor: .windowBackgroundColor)))
            page.sizingOptions = []
            page.autoresizingMask = [.width, .height]
            page.wantsLayer = true
            startPage = page
            return page
        }()
        page.frame = bounds
        if fadeIn(page, fades: fades) { return }
        if page.superview !== self { addSubview(page, positioned: .below, relativeTo: nil) }
        leaveOnly(page, fades: fades)
    }

    /// Takes every other page out, at once or fading. The fade is the window server's work
    /// (a layer animation), so it stays smooth while pages are busy, and the views' own
    /// opacity never changes: a page taken elsewhere midway is whole there.
    private func leaveOnly(_ page: NSView, fades: Bool) {
        for view in subviews where view !== page {
            guard fades, let layer = view.layer else {
                view.layer?.removeAnimation(forKey: Self.fadeKey)
                view.removeFromSuperview()
                continue
            }
            guard layer.animation(forKey: Self.fadeKey) == nil else { continue }
            fade(view, from: 1, to: 0) { [weak self, weak view] in
                guard let self, let view, view.superview === self, !self.isShowing(view) else { return }
                view.removeFromSuperview()
            }
        }
    }

    private func isShowing(_ view: NSView) -> Bool {
        current.map { $0 === view } ?? (view === startPage)
    }

    /// If the page is on its way out here: brings it back. The others go once it covers them.
    private func fadeIn(_ page: NSView, fades: Bool) -> Bool {
        guard page.superview === self, let layer = page.layer, layer.animation(forKey: Self.fadeKey) != nil else { return false }
        let opacity = layer.presentation()?.opacity ?? 1
        layer.removeAnimation(forKey: Self.fadeKey)
        guard fades else {
            leaveOnly(page, fades: false)
            return true
        }
        fade(page, from: opacity, to: 1) { [weak self, weak page] in
            guard let self, let page, page.superview === self, self.isShowing(page) else { return }
            self.leaveOnly(page, fades: false)
        }
        return true
    }

    private func fade(_ view: NSView, from: Float, to: Float, then: @escaping () -> Void) {
        let animation = CABasicAnimation(keyPath: "opacity")
        animation.fromValue = from
        animation.toValue = to
        animation.duration = Self.fadeDuration * CFTimeInterval(abs(to - from))
        animation.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
        // Held at its end until `then`, which takes the page out.
        animation.fillMode = .forwards
        animation.isRemovedOnCompletion = false
        animation.delegate = FadeEnd { [weak view] in
            then()
            view?.layer?.removeAnimation(forKey: Self.fadeKey)
        }
        view.layer?.add(animation, forKey: Self.fadeKey)
    }

    /// Runs when a fade plays to its end (not when another replaces it).
    private final class FadeEnd: NSObject, CAAnimationDelegate {
        let action: () -> Void
        init(_ action: @escaping () -> Void) { self.action = action }
        func animationDidStop(_ animation: CAAnimation, finished: Bool) {
            if finished { action() }
        }
    }

    /// A page that came from another window and puts no frame on screen within a second
    /// (WebKit still taking it as off screen: a blank card) is hidden and shown once, which
    /// makes WebKit look again.
    private static func makeSureItDraws(_ webView: WKWebView, in container: WebContainerView) {
        var drew = false
        afterNextPresentation(of: webView) { drew = true }
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak webView, weak container] in
            guard let webView, let container else { return }
            log.notice("""
                page \(LogSite.name(webView.url?.host()), privacy: .public) after 1s: drew=\(drew) in container=\(webView.superview === container)                 window visible=\(container.window?.isVisible ?? false) occluded=\(!(container.window?.occlusionState.contains(.visible) ?? false)) hidden=\(webView.isHiddenOrHasHiddenAncestor)
                """)
            guard !drew, webView.superview === container, container.window != nil else { return }
            webView.isHidden = true
            DispatchQueue.main.async { webView.isHidden = false }
        }
    }

    /// Not public API (`_doAfterNextPresentationUpdate:`): runs once the page's next frame is
    /// on screen. Without it, on the next turn.
    private static func afterNextPresentation(of webView: WKWebView, _ action: @escaping () -> Void) {
        let selector = NSSelectorFromString("_doAfterNextPresentationUpdate:")
        guard webView.responds(to: selector) else {
            return DispatchQueue.main.async(execute: action)
        }
        typealias After = @convention(c) (AnyObject, Selector, @convention(block) () -> Void) -> Void
        let block: @convention(block) () -> Void = { DispatchQueue.main.async(execute: action) }
        unsafeBitCast(webView.method(for: selector), to: After.self)(webView, selector, block)
    }
}

extension WKWebView {
    /// Moves the page to another window the way Safari moves tabs between windows: WebKit
    /// holds off taking it as gone from the screen until it is in the new one (not public
    /// API: `_beginDeferringViewInWindowChanges`). Without it, the page could stay blank.
    func movingBetweenWindows(_ isMoving: Bool, _ move: () -> Void) {
        let begin = NSSelectorFromString("_beginDeferringViewInWindowChanges")
        let end = NSSelectorFromString("_endDeferringViewInWindowChanges")
        guard isMoving, responds(to: begin), responds(to: end) else { return move() }
        perform(begin)
        move()
        perform(end)
    }
}

/// Translucent window background that lets the desktop show through.
struct GlassWindowBackground: View {
    /// The active profile's color, laid evenly over the glass.
    var tint: Color = .clear
    /// 0 = solid, 1 = most see-through. Only the veil changes; the blur always stays.
    var glass: Double = 1
    /// The profile's color strength (0 faint … 0.5 default … 1 strong).
    var colorStrength: Double = 0.5
    /// How much the desktop behind is blurred: 0 sharp … 1 frosted (the system material).
    var blur: Double = 1

    /// Neutral veil over the blur: it calms whatever is behind the window into one tone and
    /// keeps text readable. The profile's Transparency slider runs it from none (fully clear)
    /// to solid.
    private var veil: Double { (1 - glass) * 0.96 }

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ZStack {
            if blur >= 0.999 {
                // .hudWindow passes the most light through; the veil tames its color.
                VisualEffectView(material: .hudWindow, blendingMode: .behindWindow)
                WindowBlur(radius: nil)
            } else {
                // Less than frosted: the window server blurs what's behind by a set radius
                // (the system material has one fixed blur).
                WindowBlur(radius: Int((blur * 100).rounded()))
            }
            Color(nsColor: .windowBackgroundColor)
                .opacity(veil)
            // Flat, not a gradient, so the color reads the same everywhere.
            // Strong enough that the profile color clearly dyes the window (20% read as
            // barely tinted).
            tint.dyed(for: colorScheme).opacity(colorStrength * 0.90)
        }
        .ignoresSafeArea()
    }
}

struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {
        view.material = material
        view.blendingMode = blendingMode
    }
}

/// Hands the hosting NSWindow back to SwiftUI.
struct WindowAccessor: NSViewRepresentable {
    let onResolve: (NSWindow) -> Void

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        DispatchQueue.main.async {
            guard let window = view.window else { return }
            window.titlebarAppearsTransparent = true
            // The system would drag the window from anywhere in the (hidden) title bar strip,
            // including over the top bar's buttons. Turn that off; WindowDragArea moves it instead.
            window.isMovableByWindowBackground = false
            window.isMovable = false
            onResolve(window)
        }
        return view
    }

    func updateNSView(_ nsView: NSView, context: Context) {}
}

/// Sets how much the window server blurs what is behind the window. Not public API
/// (SkyLight's `CGSSetWindowBackgroundBlurRadius`, as terminals use for their blur
/// setting); looked up at run time, so if it's ever gone the blur just stays as is.
/// `radius` nil hands the background back to the system material.
struct WindowBlur: NSViewRepresentable {
    let radius: Int?

    func makeNSView(context: Context) -> WindowBlurView { WindowBlurView() }

    func updateNSView(_ view: WindowBlurView, context: Context) {
        view.radius = radius
        view.apply()
    }
}

final class WindowBlurView: NSView {
    var radius: Int?

    private typealias MainConnection = @convention(c) () -> UInt32
    private typealias SetBlur = @convention(c) (UInt32, Int, Int) -> Int32
    private static let api: (MainConnection, SetBlur)? = {
        guard let handle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_NOW),
              let connection = dlsym(handle, "SLSMainConnectionID"),
              let setBlur = dlsym(handle, "SLSSetWindowBackgroundBlurRadius") else { return nil }
        return (unsafeBitCast(connection, to: MainConnection.self), unsafeBitCast(setBlur, to: SetBlur.self))
    }()

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        apply()
    }

    func apply() {
        guard let window, let (connection, setBlur) = Self.api else { return }
        if let radius {
            // What's behind shows through only where nothing opaque is drawn.
            window.isOpaque = false
            window.backgroundColor = .clear
            _ = setBlur(connection(), window.windowNumber, radius)
        } else {
            _ = setBlur(connection(), window.windowNumber, 0)
        }
    }
}

/// Places its window the moment the window exists, before it is drawn on screen (an
/// asynchronous placement showed the window at macOS's spot first, then jumped). If the
/// window is already showing by then, it is placed while invisible and fades in.
struct WindowPlacer: NSViewRepresentable {
    let place: (NSWindow) -> Void

    func makeNSView(context: Context) -> WindowPlacerView {
        let view = WindowPlacerView()
        view.place = place
        return view
    }

    func updateNSView(_ view: WindowPlacerView, context: Context) {}
}

final class WindowPlacerView: NSView {
    var place: ((NSWindow) -> Void)?
    private var isPlaced = false
    private static let log = Logger(subsystem: "app.yuri.Yuri", category: "window")

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard !isPlaced, let window else { return }
        isPlaced = true
        let wasShowing = window.isVisible
        if wasShowing { window.alphaValue = 0 }
        place?(window)
        Self.log.notice("Placed a window; already showing: \(wasShowing, privacy: .public)")
        guard wasShowing else { return }
        DispatchQueue.main.async {
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.12
                window.animator().alphaValue = 1
            }
        }
    }
}

/// Empty space that moves the window when dragged and zooms it on double-click.
/// Placed behind the sidebar; buttons and tabs on top of it keep their clicks.
struct WindowDragArea: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragView { WindowDragView() }
    func updateNSView(_ nsView: WindowDragView, context: Context) {}
}

final class WindowDragView: NSView {
    private var startMouse: NSPoint = .zero
    private var startOrigin: NSPoint = .zero

    override var mouseDownCanMoveWindow: Bool { false }
    /// A window behind another app's moves with the first drag, as windows do.
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func mouseDown(with event: NSEvent) {
        guard let window else { return }
        // (Not a floating call or picture-in-picture window: it would fill the screen.)
        if event.clickCount == 2, !(window is NSPanel) {
            window.performZoom(nil)
            return
        }
        startMouse = NSEvent.mouseLocation
        startOrigin = window.frame.origin
    }

    // The window itself is not movable (see WindowAccessor), so drag it by hand.
    override func mouseDragged(with event: NSEvent) {
        guard let window else { return }
        let mouse = NSEvent.mouseLocation
        var frame = window.frame
        frame.origin = NSPoint(x: startOrigin.x + mouse.x - startMouse.x, y: startOrigin.y + mouse.y - startMouse.y)
        // As when AppKit moves a window: its top stays below the menu bar of the screen the
        // pointer is on (by hand, it could go up under the menu bar).
        if let screen = NSScreen.screens.first(where: { NSMouseInRect(mouse, $0.frame, false) }) ?? window.screen {
            frame.origin.y = min(frame.origin.y, screen.visibleFrame.maxY - frame.height)
        }
        window.setFrameOrigin(frame.origin)
    }
}

/// Swallows clicks so they never reach a WindowDragArea underneath
/// (the top bar capsule and the page card must not move the window).
struct WindowDragBlocker: NSViewRepresentable {
    func makeNSView(context: Context) -> WindowDragBlockerView { WindowDragBlockerView() }
    func updateNSView(_ nsView: WindowDragBlockerView, context: Context) {}
}

final class WindowDragBlockerView: NSView {
    override var mouseDownCanMoveWindow: Bool { false }
    override func mouseDown(with event: NSEvent) {}
}

extension Shape where Self == ConcentricRectangle {
    /// Apple's concentric corners (WWDC25): the radius is computed by the system as
    /// "container radius − distance to the container's edge", drawn with the continuous
    /// (squircle) curve. The window declares its real corner radius as the outermost
    /// container (see BrowserWindow), panes declare theirs, and everything nested follows.
    /// `minimum` applies where a corner is far from any container corner.
    static func concentric(minimum: CGFloat) -> ConcentricRectangle {
        ConcentricRectangle(corners: .concentric(minimum: .fixed(minimum)), isUniform: true)
    }

    /// Panes inset from the window edge (sidebar, top bar, page card).
    static var windowConcentric: ConcentricRectangle { .concentric(minimum: 8) }
}

/// The window's own corner radius, read from AppKit (16pt for titled windows on macOS 26).
enum WindowMetrics {
    static let fallbackCornerRadius: CGFloat = 16
    /// Updated once the window is known.
    @MainActor static var current: CGFloat = fallbackCornerRadius

    /// A pane inset by the window gutter, as a container shape for what sits inside it.
    /// Container shapes must be concrete (RoundedRectangle), so the concentric rule is
    /// applied here directly: window radius − gutter.
    @MainActor static var paneContainer: RoundedRectangle {
        RoundedRectangle(cornerRadius: max(current - BrowserWindow.gutter, 0), style: .continuous)
    }

    static func cornerRadius(of window: NSWindow) -> CGFloat {
        // Not public API; guarded so a missing key just falls back.
        let key = "_cornerRadius"
        guard window.responds(to: NSSelectorFromString(key)),
              let value = window.value(forKey: key) as? NSNumber else { return fallbackCornerRadius }
        return CGFloat(value.doubleValue)
    }
}

/// Moves the traffic lights a little in from the window corner and keeps them there.
///
/// AppKit re-lays the buttons out on its own schedule (resize, key changes, hover on the
/// zoom button…), sometimes one button at a time. So nothing is learned from later
/// positions: the close button's original spot and the spacing between buttons are read
/// once, and every button is always put at the same computed place from those.
@MainActor
final class TrafficLightPositioner {
    nonisolated static let offset = CGSize(width: 6, height: 5.5)

    private weak var window: NSWindow?
    private var layout: (origin: NSPoint, spacing: CGFloat)?
    private var observers: [NSObjectProtocol] = []
    /// Buttons whose frame changes are watched. AppKit sometimes swaps a button for a new
    /// instance (seen with the zoom button), so new ones are picked up as they appear.
    private var watchedButtons: [ObjectIdentifier: NSObjectProtocol] = [:]
    private var isVisible = true
    /// A show/hide fade is running; its completion settles `isHidden`.
    private var isFading = false
    private let types: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]

    /// How far the buttons move in from AppKit's spot (right, down).
    private let offset: CGSize

    init(window: NSWindow, offset: CGSize = TrafficLightPositioner.offset) {
        self.window = window
        self.offset = offset
        apply()

        let windowEvents: [Notification.Name] = [
            NSWindow.didResizeNotification, NSWindow.didEndLiveResizeNotification,
            NSWindow.didExitFullScreenNotification, NSWindow.didBecomeKeyNotification,
        ]
        observers = windowEvents.map { name in
            NotificationCenter.default.addObserver(forName: name, object: window, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.apply() }
            }
        }
        // Safety net: AppKit can move a button without any notification we watch (for example
        // after the sidebar is hidden and shown again). The window updates after every event,
        // so a stray button is put back on the next event at the latest. It costs three
        // frame comparisons.
        observers.append(NotificationCenter.default.addObserver(
            forName: NSWindow.didUpdateNotification, object: window, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.apply() }
        })
    }

    isolated deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        for observer in watchedButtons.values { NotificationCenter.default.removeObserver(observer) }
    }

    /// Catches layouts that happen without a window notification, right away.
    private func watch(_ button: NSButton) {
        let id = ObjectIdentifier(button)
        guard watchedButtons[id] == nil else { return }
        button.postsFrameChangedNotifications = true
        watchedButtons[id] = NotificationCenter.default.addObserver(
            forName: NSView.frameDidChangeNotification, object: button, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.apply() }
        }
    }

    /// AppKit's own layout, read once before anything is moved.
    private func readLayout() -> (origin: NSPoint, spacing: CGFloat)? {
        guard let window,
              let close = window.standardWindowButton(.closeButton),
              let minimize = window.standardWindowButton(.miniaturizeButton) else { return nil }
        let spacing = minimize.frame.minX - close.frame.minX
        guard spacing > 0 else { return nil } // not laid out yet
        return (close.frame.origin, spacing)
    }

    func apply() {
        guard let window else { return }
        if layout == nil { layout = readLayout() }
        guard let layout else { return }
        for (index, type) in types.enumerated() {
            guard let button = window.standardWindowButton(type) else { continue }
            watch(button)
            // A button swapped in while the sidebar is hidden must be hidden too.
            if !isVisible, !isFading, !button.isHidden {
                button.alphaValue = 0
                button.isHidden = true
            }
            // The title bar view is not flipped: moving down means a smaller y.
            let target = NSPoint(
                x: layout.origin.x + layout.spacing * CGFloat(index) + offset.width,
                y: layout.origin.y - offset.height
            )
            if button.frame.origin != target {
                button.setFrameOrigin(target)
            }
        }
    }

    /// Fades the buttons in and out with the sidebar (same 0.25s as its animation).
    func setVisible(_ visible: Bool, animated: Bool) {
        guard visible != isVisible || !animated, let window else { return }
        isVisible = visible
        let buttons = types.compactMap { window.standardWindowButton($0) }

        if visible {
            for button in buttons { button.isHidden = false }
        }
        isFading = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = animated ? 0.25 : 0
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            for button in buttons {
                button.animator().alphaValue = visible ? 1 : 0
            }
        } completionHandler: { [weak self] in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.isFading = false
                // Hidden buttons must not catch clicks.
                if !self.isVisible {
                    for button in buttons { button.isHidden = true }
                }
                self.apply()
            }
        }
    }
}

/// The one glass surface used by the sidebar pane and the address bar, so both read as
/// the same material: the profile color over the blurred window, and an even hairline edge.
struct GlassSurface: View {
    /// The profile color, mixed into the glass so the panes carry it too.
    var tint: Color = .clear
    /// The profile's color strength (0 faint … 0.5 default … 1 strong).
    var strength: Double = 0.5
    var shape = ConcentricRectangle.windowConcentric

    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        // No white wash on the body: it made the panes milky. Only the profile color,
        // plus a quiet, even hairline.
        shape
            .fill(tint.dyed(for: colorScheme).opacity(0.60 * strength))
            .overlay {
                // One even hairline all the way round: it defines the edge without glowing.
                shape.stroke(
                    colorScheme == .dark ? Color.white.opacity(0.14) : Color.black.opacity(0.12),
                    lineWidth: 0.5
                )
            }
            .allowsHitTesting(false)
    }
}

extension Color {
    /// The profile color as it should tint glass. In dark mode it is deepened toward black,
    /// so a light color over a dark window reads as a rich dye instead of a pale pastel wash.
    func dyed(for scheme: ColorScheme) -> Color {
        scheme == .dark ? mix(with: .black, by: 0.30) : self
    }
}
