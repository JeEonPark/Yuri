import AppKit
import WebKit
import Carbon.HIToolbox

/// Handles browser shortcuts before the focused WKWebView sees them.
/// A focused web view swallows menu key equivalents, so the menu alone is not enough.
///
/// Keys are matched by physical key code, not by characters: with a non-Latin
/// input source (e.g. Korean) ⌘W arrives as "ㅈ", which would otherwise fall
/// through to the system "Close Window" item.
@MainActor
enum ShortcutRouter {
    static let digitKeyCodes: [Int: Int] = [
        kVK_ANSI_1: 1, kVK_ANSI_2: 2, kVK_ANSI_3: 3, kVK_ANSI_4: 4, kVK_ANSI_5: 5,
        kVK_ANSI_6: 6, kVK_ANSI_7: 7, kVK_ANSI_8: 8, kVK_ANSI_9: 9,
    ]

    /// The key as its US-layout key code: from the character it types on Latin layouts
    /// (AZERTY, QWERTZ, Dvorak… put letters elsewhere), else from where it is (Korean or
    /// Japanese input types other characters; their keys sit as on a US keyboard).
    static func keyCode(of event: NSEvent) -> Int {
        if let character = event.charactersIgnoringModifiers?.lowercased(), character.count == 1,
           let code = characterKeyCodes[character] {
            return code
        }
        return Int(event.keyCode)
    }

    private static let characterKeyCodes: [String: Int] = {
        var codes: [String: Int] = [
            "a": kVK_ANSI_A, "b": kVK_ANSI_B, "c": kVK_ANSI_C, "d": kVK_ANSI_D, "e": kVK_ANSI_E,
            "f": kVK_ANSI_F, "g": kVK_ANSI_G, "h": kVK_ANSI_H, "i": kVK_ANSI_I, "j": kVK_ANSI_J,
            "k": kVK_ANSI_K, "l": kVK_ANSI_L, "m": kVK_ANSI_M, "n": kVK_ANSI_N, "o": kVK_ANSI_O,
            "p": kVK_ANSI_P, "q": kVK_ANSI_Q, "r": kVK_ANSI_R, "s": kVK_ANSI_S, "t": kVK_ANSI_T,
            "u": kVK_ANSI_U, "v": kVK_ANSI_V, "w": kVK_ANSI_W, "x": kVK_ANSI_X, "y": kVK_ANSI_Y,
            "z": kVK_ANSI_Z,
            "0": kVK_ANSI_0, "1": kVK_ANSI_1, "2": kVK_ANSI_2, "3": kVK_ANSI_3, "4": kVK_ANSI_4,
            "5": kVK_ANSI_5, "6": kVK_ANSI_6, "7": kVK_ANSI_7, "8": kVK_ANSI_8, "9": kVK_ANSI_9,
            "[": kVK_ANSI_LeftBracket, "]": kVK_ANSI_RightBracket, "{": kVK_ANSI_LeftBracket, "}": kVK_ANSI_RightBracket,
            "=": kVK_ANSI_Equal, "+": kVK_ANSI_Equal, "-": kVK_ANSI_Minus,
            ",": kVK_ANSI_Comma, ".": kVK_ANSI_Period, "/": kVK_ANSI_Slash,
        ]
        codes.removeValue(forKey: "")
        return codes
    }()

    /// The page's web view has the keyboard (in any of Yuri's windows).
    static func pageHasFocus(in window: NSWindow) -> Bool {
        var view = window.firstResponder as? NSView
        while let current = view {
            if current is WKWebView { return true }
            view = current.superview
        }
        return false
    }

    /// WebKit gives ⌘-keys to the page first and sends the ones it didn't use back through
    /// the app, the very same event. The page script has already reported those (and
    /// PageShortcutBridge runs them), so the second pass must stop here, or the menu would
    /// run them again: ⌘G two matches on, ⌘+ two zoom steps, ⌘D bookmarked and unbookmarked.
    private static weak var pageShortcutEvent: NSEvent?

    static func isPageShortcut(_ event: NSEvent) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        return PageShortcut(event: flags, keyCode: keyCode(of: event)) != nil
    }

    /// True when `event` is that second pass (the caller drops it).
    static func isPageShortcutEcho(_ event: NSEvent, in window: NSWindow) -> Bool {
        guard isPageShortcut(event), pageHasFocus(in: window) else { return false }
        if event === pageShortcutEvent {
            pageShortcutEvent = nil
            return true
        }
        pageShortcutEvent = event
        return false
    }

    static func handle(_ event: NSEvent, store: BrowserStore) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        let keyCode = keyCode(of: event)

        // Shortcuts a page may use itself (⌘F, ⌘Z, ⌘D…): with the page focused they go to the
        // page, and PageShortcutBridge runs the browser action if the page lets them through.
        if let shortcut = PageShortcut(event: flags, keyCode: keyCode) {
            if store.webViewHasFocus(in: event.window) { return false }
            // ⌘← / ⌘→ in the address field (or any text field) move the caret.
            if shortcut.isArrow, store.textFieldHasFocus(in: event.window) { return false }
            // Held down, they're still one page.
            if shortcut.isArrow, event.isARepeat { return true }
            return store.perform(shortcut, editingText: false)
        }

        switch (flags, keyCode) {
        case (.command, kVK_ANSI_Z), ([.command, .shift], kVK_ANSI_Z):
            // The page or a text field undoes its own typing (Edit → Undo; the page's web view
            // also weighs in the window's closed tabs). Elsewhere (the sidebar…): closed tabs.
            if store.webViewHasFocus(in: event.window) || store.textFieldHasFocus(in: event.window) { return false }
            let manager = store.tabUndo
            if flags.contains(.shift) {
                guard manager.canRedo else { return false }
                manager.redo()
            } else {
                guard manager.canUndo else { return false }
                manager.undo()
            }
        case (.command, kVK_ANSI_T):
            store.presentCommandBar()
        case ([.command, .shift], kVK_ANSI_T):
            store.reopenClosedTab()
        case (.command, kVK_ANSI_N):
            WindowOpener.openNewWindow()
        case ([.command, .shift], kVK_ANSI_N):
            WindowOpener.openPrivateWindow()
        case ([.command, .option], kVK_ANSI_N):
            WindowOpener.openMiniWindow()
        case (.command, kVK_ANSI_L):
            store.dismissCommandBar()
            store.requestAddressFocus()
        case (.command, kVK_ANSI_Y):
            store.toggleHistory()
        case (.command, kVK_ANSI_O):
            store.openFile()
        case ([.command, .option], kVK_ANSI_P):
            store.togglePictureInPicture()
        case (.command, kVK_ANSI_W):
            // Handled here, never by "Close Window": with no tabs left, a private or extra
            // window closes and the main window stays.
            if store.isHistoryPresented {
                store.dismissHistory()
            } else if store.isCommandBarPresented {
                store.dismissCommandBar()
            } else {
                store.closeSelectedTabOrWindow()
            }
        case (.command, kVK_ANSI_R):
            store.selectedTab?.reload()
        case ([.command, .shift], kVK_ANSI_R):
            store.reloadIgnoringCache()
        case (.command, kVK_ANSI_Period):
            store.stopLoading()
        case (.command, kVK_ANSI_Slash):
            // Settings show the main window's settings (a private window has a copy of its own).
            let main = store.isPrivate ? BrowserStore.liveStores.first { !$0.isPrivate && $0.primary == nil } : (store.primary ?? store)
            main?.settings.pane = .shortcuts
            (store.openSettings ?? main?.openSettings)?()
        case (.command, kVK_ANSI_Comma):
            // A focused web view would swallow the menu's ⌘, otherwise.
            store.openSettings?()
        case ([.command, .shift], kVK_Delete):
            store.openPrivacySettings()
        case ([.command, .option], kVK_RightArrow), ([.command, .shift], kVK_ANSI_RightBracket):
            store.selectAdjacentTab(offset: 1)
        case ([.command, .option], kVK_LeftArrow), ([.command, .shift], kVK_ANSI_LeftBracket):
            store.selectAdjacentTab(offset: -1)
        case ([.command, .option], kVK_ANSI_I):
            store.showWebInspector(.inspector)
        case ([.command, .option], kVK_ANSI_J):
            store.showWebInspector(.console)
        case ([.command, .option], kVK_ANSI_L), ([.command, .shift], kVK_ANSI_J):
            // Safari's and Chrome's Downloads shortcuts.
            DownloadManager.shared.showRequest += 1
        case ([.command, .control], kVK_ANSI_S):
            store.toggleSidebar()
        case ([.command, .control], kVK_LeftArrow):
            store.selectAdjacentProfile(offset: -1)
        case ([.command, .control], kVK_RightArrow):
            store.selectAdjacentProfile(offset: 1)
        case (.control, kVK_Tab):
            store.selectAdjacentTab(offset: 1)
        case ([.control, .shift], kVK_Tab):
            store.selectAdjacentTab(offset: -1)
        case (.command, _) where digitKeyCodes[keyCode] != nil:
            store.selectTab(atPosition: digitKeyCodes[keyCode] ?? 1)
        case (.control, _) where digitKeyCodes[keyCode] != nil:
            store.selectProfile(atPosition: digitKeyCodes[keyCode] ?? 1)
        default:
            return false
        }
        return true
    }
}
