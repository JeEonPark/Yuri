import AppKit
import WebKit
import Carbon.HIToolbox

/// Browser shortcuts a web page may claim first, as in Chrome: ⌘F in Google Docs, ⌘G, ⌘D,
/// ⌘Z or ⌘[ in Figma… With the page focused, the key goes to the page; if the page lets it
/// through (no preventDefault), the page script reports it and Yuri runs the browser action.
///
/// This is needed because WebKit hands every ⌘ key to the page and swallows the ones the page
/// ignores; they never reach the menu (measured).
enum PageShortcut: String, CaseIterable {
    // Raw values: KeyboardEvent.code with modifiers, as the page script reports them.
    case find = "KeyF"
    case findNext = "KeyG"
    case findPrevious = "shift+KeyG"
    case useSelectionForFind = "KeyE"
    case save = "KeyS"
    case print = "KeyP"
    case zoomIn = "Equal"
    case zoomInShifted = "shift+Equal"
    case zoomOut = "Minus"
    case actualSize = "Digit0"
    case bookmark = "KeyD"
    case back = "BracketLeft"
    case forward = "BracketRight"
    /// ⌘← and ⌘→, as in Chrome: back and forward, except while typing (where they move to the
    /// start and end of the line).
    case backArrow = "ArrowLeft"
    case forwardArrow = "ArrowRight"
    case copyLink = "shift+KeyC"
    case inspectElement = "alt+KeyC"

    /// Only outside text: in a field, the keys move the caret.
    var isArrow: Bool { self == .backArrow || self == .forwardArrow }

    /// The same shortcut as a key event (⌘ implied).
    init?(event flags: NSEvent.ModifierFlags, keyCode: Int) {
        guard flags.contains(.command), !flags.contains(.control) else { return nil }
        let code: String? = switch keyCode {
        case kVK_ANSI_F: "KeyF"
        case kVK_ANSI_G: "KeyG"
        case kVK_ANSI_E: "KeyE"
        case kVK_ANSI_S: "KeyS"
        case kVK_ANSI_P: "KeyP"
        case kVK_ANSI_Equal, kVK_ANSI_KeypadPlus: "Equal"
        case kVK_ANSI_Minus, kVK_ANSI_KeypadMinus: "Minus"
        case kVK_ANSI_0: "Digit0"
        case kVK_ANSI_D: "KeyD"
        case kVK_ANSI_LeftBracket: "BracketLeft"
        case kVK_ANSI_RightBracket: "BracketRight"
        case kVK_ANSI_C: "KeyC"
        case kVK_LeftArrow: "ArrowLeft"
        case kVK_RightArrow: "ArrowRight"
        default: nil
        }
        guard let code else { return nil }
        let prefix = (flags.contains(.shift) ? "shift+" : "") + (flags.contains(.option) ? "alt+" : "")
        self.init(rawValue: prefix + code)
    }

    /// Watches key presses in every frame and reports the browser shortcuts the page let through.
    /// Runs in its own script world, so pages can't see or tamper with it.
    @MainActor
    static var userScript: WKUserScript {
        let combos = (try? JSONSerialization.data(withJSONObject: allCases.map(\.rawValue)))
            .flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let source = """
        (() => {
          const combos = new Set(\(combos));
          const isEditable = (element) => {
            let el = element;
            while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
            if (!el) return false;
            if (el.isContentEditable) return true;
            const tag = el.tagName;
            if (tag === 'TEXTAREA') return true;
            // A focused frame may hold an editor; leave its keys alone.
            if (tag === 'IFRAME' || tag === 'FRAME') return true;
            if (tag === 'INPUT') {
              const type = (el.type || '').toLowerCase();
              return !['button', 'checkbox', 'radio', 'submit', 'reset', 'file', 'image', 'color', 'range', 'hidden'].includes(type);
            }
            return false;
          };
          // Capture phase: seen even when the page stops propagation; whether the page
          // claimed the key is read after every listener has run.
          const report = (combo, editing) => window.webkit.messageHandlers.\(PageShortcutBridge.handlerName).postMessage({ combo, editing });
          // ⌘← and ⌘→: WebKit goes back and forward for these by itself, as the page's own
          // default action, and Yuri doing it too went two pages on sites that change page
          // without loading one. Yuri alone does it: the default is stopped once the page has
          // had its say (a listener added now runs after all of the page's). A page that keeps
          // the key from getting here leaves it to WebKit, once.
          const arrow = (event) => {
            if (isEditable(document.activeElement)) return;
            const combo = event.code;
            window.addEventListener('keydown', (last) => {
              // Untrusted: the page kept a real press from getting here and now sends it again.
              if (last !== event || !event.isTrusted || event.defaultPrevented) return;
              event.preventDefault();
              // Held down, it's still one page.
              if (!event.repeat) report(combo, false);
            }, { once: true });
          };
          window.addEventListener('keydown', (event) => {
            // Only real presses, not events a page makes up. (This world has its own view of the
            // event: a page can't change what isTrusted says here.)
            if (!event.isTrusted || !event.metaKey || event.ctrlKey) return;
            if ((event.code === 'ArrowLeft' || event.code === 'ArrowRight') && !event.shiftKey && !event.altKey) return arrow(event);
            if (event.repeat) return;
            const combo = (event.shiftKey ? 'shift+' : '') + (event.altKey ? 'alt+' : '') + event.code;
            if (!combos.has(combo)) return;
            const editing = isEditable(document.activeElement);
            setTimeout(() => {
              if (!event.defaultPrevented) return report(combo, editing);
              // The page's own find: what is typed next is the page's (see FindTypeAhead).
              if (combo === 'KeyF') window.webkit.messageHandlers.\(PageShortcutBridge.handlerName).postMessage({ combo, claimed: true });
            }, 0);
          }, true);
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .defaultClient)
    }
}

/// Receives the page script's reports and runs the browser action for the tab.
@MainActor
final class PageShortcutBridge: NSObject, WKScriptMessageHandler {
    static let handlerName = "yuriShortcut"
    weak var store: BrowserStore?

    init(store: BrowserStore) {
        self.store = store
    }

    func install(on configuration: WKWebViewConfiguration) {
        let controller = configuration.userContentController
        controller.add(self, contentWorld: .defaultClient, name: Self.handlerName)
        controller.addUserScript(PageShortcut.userScript)
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let body = message.body as? [String: Any],
              let combo = body["combo"] as? String, let shortcut = PageShortcut(rawValue: combo) else { return }
        if body["claimed"] as? Bool == true {
            if let window = message.webView?.window { FindTypeAhead.release(in: window) }
            return
        }
        // A mini window's page: the mini window acts on it.
        if let window = message.webView?.window, let mini = MiniBrowser.browser(for: window) {
            if mini.tab?.loadedWebView === message.webView { mini.perform(shortcut) }
            return
        }
        // Claude's, in a tab the person isn't looking at: for that tab, not the one on show.
        if let webView = message.webView, AutomationStage.contains(webView.window) {
            if let tab = BrowserTab.owner(of: webView) { (tab.store ?? store)?.performOffScreen(shortcut, tab: tab) }
            return
        }
        // The window the page is in (every window's pages report here).
        guard let store = BrowserStore.store(for: message.webView?.window) ?? store,
              // Only the tab being looked at acts on keys.
              let tab = store.selectedTab, tab.loadedWebView === message.webView else { return }
        store.perform(shortcut, editingText: body["editing"] as? Bool ?? false)
    }
}
