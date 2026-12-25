import SwiftUI

/// The menu bar. Keys themselves are handled by ShortcutRouter (and, for shortcuts a page may
/// claim, PageShortcutBridge); the menus list them and run them when clicked.
struct BrowserCommands: Commands {
    let mainStore: BrowserStore
    /// The store of the browser window in front (a private window has its own).
    @FocusedValue(\.browserStore) private var focusedStore

    private var store: BrowserStore { focusedStore ?? mainStore }
    @Environment(\.openWindow) private var openWindow

    /// A mini window in front (looked up when a command runs): page commands act on its
    /// page; commands about the main window's tabs, profiles and sidebar do nothing.
    private var mini: MiniBrowser? { MiniBrowser.browser(for: NSApp.keyWindow) }
    /// The floating call window is in front.
    private var callTab: BrowserTab? { CallWindow.shared.owns(NSApp.keyWindow) ? CallWindow.shared.tab : nil }
    /// The find bar of the window in front.
    private var pageFind: FindController {
        // From a popover (an extension's, Downloads…): the window it belongs to.
        let window = NSApp.keyWindow?.browserWindow
        return MiniBrowser.browser(for: window)?.find ?? (BrowserStore.store(for: window) ?? store).find
    }
    /// The page a page command is for.
    private var pageTab: BrowserTab? { mini?.tab ?? callTab ?? store.selectedTab }
    /// A mini window's or the call window's page for the store's page actions (nil: the
    /// window's current tab).
    private var miniTab: BrowserTab? { mini?.tab ?? callTab }

    /// About or Welcome is in front.
    private var isInfoWindowInFront: Bool {
        guard let id = NSApp.keyWindow?.identifier?.rawValue else { return false }
        return id.hasPrefix(AboutView.windowID) || id.hasPrefix(Welcome.windowID)
    }

    /// Commands about the main window's tabs, run from another kind of window: the main window comes
    /// forward first, so what they do is seen.
    private func inMainWindow(_ action: () -> Void) {
        if mini != nil || callTab != nil || isInfoWindowInFront { WindowOpener.showMainWindow(of: mainStore) }
        action()
    }

    var body: some Commands {
        CommandGroup(replacing: .appInfo) {
            Button("About Yuri") { openWindow(id: AboutView.windowID) }
            Button("Check for Updates…") {
                openWindow(id: AboutView.windowID)
                Task { await Updater.shared.check() }
            }
        }

        CommandGroup(replacing: .newItem) {
            Button("New Tab") { inMainWindow { store.presentCommandBar() } }
                .keyboardShortcut("t")
            Button("New Window") { WindowOpener.openNewWindow() }
                .keyboardShortcut("n")
            Button("New Private Window") { WindowOpener.openPrivateWindow() }
                .keyboardShortcut("n", modifiers: [.command, .shift])
            Button("New Mini Window") { WindowOpener.openMiniWindow() }
                .keyboardShortcut("n", modifiers: [.command, .option])
            Button("Reopen Closed Tab") { inMainWindow { store.reopenClosedTab() } }
                .keyboardShortcut("t", modifiers: [.command, .shift])
            Button("Open File…") { store.openFile() }
                .keyboardShortcut("o")
            Button("Open Location…") { store.requestAddressFocus() }
                .keyboardShortcut("l")
            Button("Close Tab") {
                // A floating call or picture-in-picture window in front closes itself, not a tab.
                if let mini { mini.window?.close() }
                else if isInfoWindowInFront { NSApp.keyWindow?.close() }
                else if DocumentPiPWindow.shared.owns(NSApp.keyWindow) { DocumentPiPWindow.shared.close() }
                else if callTab != nil { CallWindow.shared.putBack() }
                else { store.closeSelectedTabOrWindow() }
            }

            Divider()

            Button("Save Page As…") { store.savePage(tab: miniTab) }
                .keyboardShortcut("s")
                .disabled(pageTab?.hasContent != true)
            Button("Share…") { store.shareCurrentPage(tab: miniTab) }
                .disabled(pageTab?.url == nil)
        }

        CommandGroup(replacing: .printItem) {
            Button("Print…") { store.printPage(tab: miniTab) }
                .keyboardShortcut("p")
                .disabled(pageTab?.hasContent != true)
        }

        CommandGroup(after: .pasteboard) {
            Button("Copy Link") { store.copyCurrentLink(tab: miniTab) }
                .keyboardShortcut("c", modifiers: [.command, .shift])
                .disabled(pageTab?.url == nil)
        }

        CommandGroup(after: .textEditing) {
            Divider()
            Button("Find in Page…") { pageFind.show() }
                .keyboardShortcut("f")
            Button("Find Next") { pageFind.next() }
                .keyboardShortcut("g")
            Button("Find Previous") { pageFind.previous() }
                .keyboardShortcut("g", modifiers: [.command, .shift])
            Button("Use Selection for Find") { Task { await pageFind.useSelection() } }
                .keyboardShortcut("e")
        }

        CommandGroup(after: .sidebar) {
            Button(store.isSidebarVisible ? "Hide Sidebar" : "Show Sidebar") {
                if mini == nil { store.toggleSidebar() }
            }
            .keyboardShortcut("s", modifiers: [.command, .control])

            Divider()

            Button("Zoom In") { store.zoom(by: 1, tab: miniTab) }
                .keyboardShortcut("+")
            Button("Zoom Out") { store.zoom(by: -1, tab: miniTab) }
                .keyboardShortcut("-")
            Button("Actual Size") { store.zoom(by: 0, tab: miniTab) }
                .keyboardShortcut("0")

            Divider()

            Button("Reload Page") { pageTab?.reload() }
                .keyboardShortcut("r")
            Button("Reload Ignoring Cache") { store.reloadIgnoringCache(tab: miniTab) }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button("Stop Loading") { store.stopLoading(tab: miniTab) }
                .keyboardShortcut(".")

            Divider()

            Button("History") { inMainWindow { store.toggleHistory() } }
                .keyboardShortcut("y")
            Button("Downloads") { DownloadManager.shared.showRequest += 1 }
                .keyboardShortcut("l", modifiers: [.command, .option])
            Button("Picture in Picture") { pageTab?.togglePictureInPicture() }
                .keyboardShortcut("p", modifiers: [.command, .option])

            if let translator = pageTab?.translator, translator.isActive {
                Button("Show Original") { pageTab?.translator.showOriginal() }
            } else {
                Button("Translate Page") { pageTab?.translator.translate() }
                    .disabled(pageTab?.translator.isForeign != true)
            }
        }

        CommandMenu("Bookmarks") {
            Button(store.selectedTab?.bookmarkID == nil ? "Bookmark This Tab" : "Move Bookmark to Tabs") {
                if mini == nil { store.toggleBookmarkForSelectedTab() }
            }
            .keyboardShortcut("d")
            .disabled(pageTab?.hasContent != true)
            Button("Add to Favorites") {
                if mini == nil, let tab = store.selectedTab { store.pin(tab, to: .favorites) }
            }
            .disabled(pageTab?.hasContent != true)

            Divider()

            Button("New Folder") { store.newFolder(of: store.activeProfile) }
        }

        CommandMenu("Navigate") {
            Button("Back") { pageTab?.goBack() }
                .keyboardShortcut("[")
            Button("Forward") { pageTab?.goForward() }
                .keyboardShortcut("]")

            Divider()

            Button("Next Tab") { if mini == nil { store.selectAdjacentTab(offset: 1) } }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .option])
            Button("Previous Tab") { if mini == nil { store.selectAdjacentTab(offset: -1) } }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .option])

            Divider()

            Button("Previous Profile") { if mini == nil { store.selectAdjacentProfile(offset: -1) } }
                .keyboardShortcut(.leftArrow, modifiers: [.command, .control])
            Button("Next Profile") { if mini == nil { store.selectAdjacentProfile(offset: 1) } }
                .keyboardShortcut(.rightArrow, modifiers: [.command, .control])
            // ⌃1…⌃8 by position and ⌃9 for the last one (as the keys do).
            ForEach(store.profiles) { profile in
                if let digit = Profile.shortcutDigit(of: profile, in: store.profiles) {
                    Button(profile.name) {
                        if let mini { mini.switchProfile(atPosition: digit) } else { store.selectProfile(atPosition: digit) }
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(digit)")), modifiers: .control)
                }
            }

            Divider()

            ForEach(1...9, id: \.self) { number in
                Button("Tab \(number)") { if mini == nil { store.selectTab(atPosition: number) } }
                    .keyboardShortcut(KeyEquivalent(Character("\(number)")))
            }
        }

        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") {
                mainStore.settings.pane = .shortcuts
                mainStore.openSettings?()
            }
            .keyboardShortcut("/")
            Divider()
            Button("Welcome to Yuri") { openWindow(id: Welcome.windowID) }
            Button("Yuri Help") { mainStore.openInMainWindow(AppInfo.help) }
            Button("What's New") { mainStore.openInMainWindow(AppInfo.releases) }
            Button("Report a Problem…") { mainStore.openInMainWindow(AppInfo.newIssue) }
            Divider()
            Button("Made by \(AppInfo.maker)") { mainStore.openInMainWindow(AppInfo.makerSite) }
        }

        CommandMenu("Develop") {
            Button("Web Inspector") { store.showWebInspector(.inspector, tab: miniTab) }
                .keyboardShortcut("i", modifiers: [.command, .option])
            Button("JavaScript Console") { store.showWebInspector(.console, tab: miniTab) }
                .keyboardShortcut("j", modifiers: [.command, .option])
            Button("Inspect Element") { store.showWebInspector(.inspectElement, tab: miniTab) }
                .keyboardShortcut("c", modifiers: [.command, .option])
        }
    }
}
