import SwiftUI

/// Yuri itself, or with `--mcp` the bridge Claude Code runs to use it (see MCPBridge).
@main
enum YuriMain {
    static func main() {
        if CommandLine.arguments.contains("--mcp") { MCPBridge.run() }
        YuriApp.main()
    }
}

struct YuriApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate

    var body: some Scene {
        Window("Yuri", id: "main") {
            BrowserWindow()
                .environment(appDelegate.store)
                .frame(minWidth: 720, minHeight: 480)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .commands {
            BrowserCommands(mainStore: appDelegate.store)
        }

        // ⌘N: more windows onto the same profiles and tabs. Yuri reopens the ones left open
        // (macOS doesn't restore them).
        WindowGroup("Yuri", id: "window", for: UUID.self) { $windowID in
            SecondaryWindowRoot(windowID: windowID ?? UUID(), primary: appDelegate.store)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1280, height: 820)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])

        // ⌘⇧N: memory-only windows. Never restored after a relaunch.
        WindowGroup("Private", id: "private") {
            PrivateWindowRoot()
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1200, height: 780)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])

        // ⌘⌥N: one page in a small window (Arc's Little Arc).
        WindowGroup("Mini", id: "mini", for: MiniWindowRequest.self) { $request in
            MiniWindowView(request: request ?? MiniWindowRequest(), store: appDelegate.store)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 540, height: 720)
        .restorationBehavior(.disabled)
        .handlesExternalEvents(matching: [])

        // About Yuri, and its updates.
        Window("About Yuri", id: AboutView.windowID) {
            AboutView { appDelegate.store.openInMainWindow($0) }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        .handlesExternalEvents(matching: [])

        // The first launch's introduction; Help → Welcome to Yuri opens it again.
        Window("Welcome to Yuri", id: Welcome.windowID) {
            WelcomeView()
                .environment(appDelegate.store)
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentSize)
        .windowBackgroundDragBehavior(.enabled)
        .defaultPosition(.center)
        .restorationBehavior(.disabled)
        .commandsRemoved()
        .handlesExternalEvents(matching: [])

        Settings {
            SettingsView()
                .environment(appDelegate.store)
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let store: BrowserStore

    override init() {
        // Before the first session is saved.
        Welcome.noteLaunch(hasSession: SessionStore().exists)
        // Before the first web view: WebKit's languages are fixed when it starts.
        WebsiteLanguages.applyToWebKit(SessionStore().firstProfileLanguages())
        store = BrowserStore()
        super.init()
    }

    private var keyMonitor: Any?
    private var mouseButtonMonitor: Any?

    func applicationWillFinishLaunching(_ notification: Notification) {
        ExternalLinks.mainStore = store
        listenForWebLinks()
    }

    /// Links clicked in other apps arrive as "get URL" Apple Events.
    private func listenForWebLinks() {
        NSAppleEventManager.shared().setEventHandler(
            self, andSelector: #selector(handleGetURL(_:withReplyEvent:)),
            forEventClass: AEEventClass(kInternetEventClass), andEventID: AEEventID(kAEGetURL)
        )
    }

    @objc private func handleGetURL(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        guard let text = event.paramDescriptor(forKeyword: keyDirectObject)?.stringValue,
              let url = URL(string: text) else { return }
        ExternalLinks.open(url)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Again, in case the app framework installed its own handler while launching.
        listenForWebLinks()
        listenForMouseSideButtons()
        // Claude Code can see and use Yuri (see AutomationServer and MCPBridge).
        AutomationTools.shared.mainStore = store
        ClaudeAccess.shared.applyEnabled()
        Updater.shared.start()
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            // Claude's own: the page script has reported it already, the menu would run it again.
            if NativeInput.isEcho(event), ShortcutRouter.isPageShortcut(event) { return nil }
            // From any of Yuri's windows, or none in front.
            if QuitGuard.handles(event) { return nil }
            // Only route events for browser windows (main, private, mini): not for Settings,
            // alerts or panels.
            guard self != nil, let window = event.window, window.isKeyWindow, !window.isSheet else { return event }
            let isBrowserWindow = BrowserStore.store(for: window) != nil || MiniBrowser.browser(for: window) != nil
            if isBrowserWindow, FindTypeAhead.holds(event, in: window) { return nil }
            if isBrowserWindow, ShortcutRouter.isPageShortcutEcho(event, in: window) { return nil }
            if let store = BrowserStore.store(for: window) {
                return ShortcutRouter.handle(event, store: store) ? nil : event
            }
            if let mini = MiniBrowser.browser(for: window) {
                return mini.handle(event) ? nil : event
            }
            return event
        }
    }

    /// A mouse's side buttons go back and forward (button 3 back, 4 forward), as in other
    /// browsers; WebKit leaves them alone. Acted on when the button is released.
    private func listenForMouseSideButtons() {
        mouseButtonMonitor = NSEvent.addLocalMonitorForEvents(matching: [.otherMouseDown, .otherMouseUp]) { event in
            guard event.buttonNumber == 3 || event.buttonNumber == 4, let window = event.window else { return event }
            let tab = BrowserStore.store(for: window)?.selectedTab ?? MiniBrowser.browser(for: window)?.tab
            guard let tab else { return event }
            if event.type == .otherMouseUp {
                if event.buttonNumber == 3 { tab.goBack() } else { tab.goForward() }
            }
            return nil
        }
    }

    /// HTML documents opened from Finder ("Open With → Yuri", or Yuri as their default app).
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { ExternalLinks.open(url) }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    /// Quitting stops downloads (they can't be resumed later): ask first, like Safari.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        let running = DownloadManager.shared.items.filter { $0.state == .downloading }
        guard !running.isEmpty else { return .terminateNow }
        let alert = NSAlert()
        alert.messageText = running.count == 1
            ? "A download is in progress. Quit Yuri anyway?"
            : "\(running.count) downloads are in progress. Quit Yuri anyway?"
        alert.informativeText = "If you quit now, the download\(running.count == 1 ? "" : "s") will be stopped."
        alert.addButton(withTitle: "Quit")
        alert.addButton(withTitle: "Cancel")
        return alert.runModal() == .alertFirstButtonReturn ? .terminateNow : .terminateCancel
    }

    func applicationWillTerminate(_ notification: Notification) {
        AutomationServer.shared.stop()
        // A name still being typed in the sidebar is saved too.
        store.window?.makeFirstResponder(nil)
        store.saveNow(waiting: true)
        for profile in store.profiles {
            profile.history.flushPendingSave()
            profile.shortcuts.flushPendingSave()
        }
        Updater.shared.installIfReady()
    }
}
