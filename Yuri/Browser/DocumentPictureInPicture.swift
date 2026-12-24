import Foundation
import WebKit
import os

/// The Document Picture-in-Picture API (`documentPictureInPicture.requestWindow()`), which
/// WebKit doesn't have. Chrome has it, and call sites build their own compact window with it:
/// Google Meet's picture-in-picture shows the people in the call with mute, camera and hang-up
/// buttons, made for a small window. Without it Yuri could only float the whole page, laid out
/// for a full window.
///
/// The page's window is a real same-origin window: `window.open('')` gives an empty document
/// the page can move its own elements into (videos keep playing, its scripts keep running),
/// and Yuri shows that window's web view in a small floating panel (DocumentPiPWindow) instead
/// of a tab. Native is told first, so it knows the next window this page opens is the
/// picture-in-picture one.
///
/// Automatic picture in picture: Chrome calls the page's media session handler for
/// "enterpictureinpicture" when the person leaves the tab of a call, and the page opens its
/// window from there (Meet does). Yuri does the same when leaving a tab in a call
/// (BrowserStore.handOffPictureInPicture); a page without one gets the whole-page call window.
///
/// What a page does with it is written to the log (category "pip").
enum DocumentPiP {
    static let handlerName = "yuriDocumentPiP"
    static let log = Logger(subsystem: "app.yuri.Yuri", category: "pip")
    /// The page-world function Yuri calls to run the page's "enterpictureinpicture" handler:
    /// a name the page can't guess.
    static let hook = "_yuri" + UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12).lowercased()

    static func install(on configuration: WKWebViewConfiguration) {
        let controller = configuration.userContentController
        controller.addUserScript(userScript)
        controller.add(Messages(), contentWorld: .page, name: handlerName)
    }

    static var userScript: WKUserScript {
        let source = """
        (() => {
        \(NativeLook.prelude)
          if (window.top !== window || !window.isSecureContext || 'documentPictureInPicture' in window) return;
          const apply = Reflect.apply;
          const open = window.open;
          const post = (message) => {
            try { window.webkit.messageHandlers.\(handlerName).postMessage(message); } catch (e) {}
          };
          const token = {};
          let current = null;
          let reads = 0;

          class DocumentPictureInPictureEvent extends Event {
            #window;
            constructor(type, init) {
              if (arguments.length < 2 || !init || !init.window) throw new TypeError("Failed to construct 'DocumentPictureInPictureEvent': required member window is undefined.");
              super(type, init);
              this.#window = init.window;
            }
            get window() { return this.#window; }
          }

          const listeners = new WeakMap();
          class DocumentPictureInPicture extends EventTarget {
            #onenter = null;
            constructor(key) {
              if (key !== token) throw new TypeError('Illegal constructor');
              super();
            }
            get window() { return current && !current.closed ? current : null; }
            get onenter() { return this.#onenter; }
            set onenter(handler) {
              if (this.#onenter) this.removeEventListener('enter', this.#onenter);
              this.#onenter = typeof handler === 'function' ? handler : null;
              if (this.#onenter) this.addEventListener('enter', this.#onenter);
            }
            requestWindow(options) { return request(this, options || {}); }
          }

          const size = (value) => Math.max(0, Math.floor(Number(value) || 0));
          const request = (target, options) => {
            const width = size(options.width), height = size(options.height);
            if ((width === 0) !== (height === 0)) {
              return Promise.reject(new RangeError('The width and height options must both be set, or neither.'));
            }
            // One window at a time: a new request replaces the open one.
            if (current && !current.closed) { try { current.close(); } catch (e) {} }
            post({ type: 'request', width, height, host: location.host,
                   initial: !!options.preferInitialWindowPlacement, noReturn: !!options.disallowReturnToOpener });
            const pip = apply(open, window, ['', '', 'popup,width=' + (width || 400) + ',height=' + (height || 300)]);
            if (!pip) return Promise.reject(new DOMException('The picture-in-picture window could not be opened.', 'NotAllowedError'));
            current = pip;
            // The page hears its window go (pagehide) before it closes, whoever closes it, and
            // only once: it moves its elements back then. WebKit's own pagehide comes too late
            // for a window closed by Yuri, or not at all.
            let left = false;
            const leave = () => {
              if (left) return;
              left = true;
              if (current === pip) current = null;
              post({ type: 'closed' });
              try { pip.dispatchEvent(new PageTransitionEvent('pagehide', { persisted: false })); } catch (e) {}
            };
            try {
              pip.addEventListener('pagehide', (event) => {
                if (event.isTrusted && left) event.stopImmediatePropagation(); else if (event.isTrusted) { left = true; if (current === pip) current = null; post({ type: 'closed' }); }
              }, true);
              const close = pip.close;
              const replacedClose = { close() { leave(); return apply(close, pip, []); } };
              Object.defineProperty(pip, 'close', { value: yuriNative(replacedClose.close, 0), writable: true, enumerable: true, configurable: true });
            } catch (e) {}
            try { Object.defineProperty(pip, '\(hook)', { value: leave, enumerable: false, configurable: true, writable: false }); } catch (e) {}
            try {
              const doc = pip.document;
              if (!doc.documentElement) doc.appendChild(doc.createElement('html'));
              if (!doc.head) doc.documentElement.appendChild(doc.createElement('head'));
              if (!doc.body) doc.documentElement.appendChild(doc.createElement('body'));
            } catch (e) {}
            const event = new DocumentPictureInPictureEvent('enter', { window: pip });
            setTimeout(() => target.dispatchEvent(event), 0);
            return Promise.resolve(pip);
          };

          const instance = new DocumentPictureInPicture(token);
          const getter = { get documentPictureInPicture() {
            if (reads++ === 0) post({ type: 'read', host: location.host });
            return instance;
          } };
          const getDescriptor = Object.getOwnPropertyDescriptor(getter, 'documentPictureInPicture');
          Object.defineProperty(window, 'documentPictureInPicture', {
            get: yuriNative(getDescriptor.get, 0), enumerable: true, configurable: true,
          });
          for (const [name, value] of [['DocumentPictureInPicture', DocumentPictureInPicture],
                                       ['DocumentPictureInPictureEvent', DocumentPictureInPictureEvent]]) {
            yuriNative(value, name === 'DocumentPictureInPictureEvent' ? 2 : 0);
            Object.defineProperty(window, name, { value, writable: true, enumerable: false, configurable: true });
          }
          for (const proto of [DocumentPictureInPicture.prototype, DocumentPictureInPictureEvent.prototype]) {
            for (const key of Object.getOwnPropertyNames(proto)) {
              const d = Object.getOwnPropertyDescriptor(proto, key);
              for (const part of ['value', 'get', 'set']) if (typeof d[part] === 'function') yuriNative(d[part]);
            }
          }

          // Closing or leaving the page closes its picture-in-picture window, as in Chrome.
          window.addEventListener('pagehide', () => { if (current && !current.closed) { try { current.close(); } catch (e) {} } });

          // "enterpictureinpicture": kept for Yuri to call when the person leaves the tab.
          let automatic = null;
          const session = window.MediaSession && MediaSession.prototype;
          const setActionHandler = session && session.setActionHandler;
          if (setActionHandler) {
            const replaced = { setActionHandler(action, handler) {
              if (action !== 'enterpictureinpicture') return apply(setActionHandler, this, arguments);
              automatic = typeof handler === 'function' ? handler : null;
              post({ type: 'automatic', available: !!automatic, host: location.host });
            } };
            Object.defineProperty(session, 'setActionHandler', {
              value: yuriNative(replaced.setActionHandler, 2), writable: true, enumerable: true, configurable: true,
            });
          }
          Object.defineProperty(window, '\(hook)', { value: () => {
            if (!automatic) return false;
            try { automatic({ action: 'enterpictureinpicture' }); } catch (e) { return false; }
            return true;
          }, enumerable: false, configurable: false, writable: false });
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: .page)
    }

    /// What pages say: a window is about to be asked for, the automatic handler, closing.
    final class Messages: NSObject, WKScriptMessageHandler {
        @MainActor
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any], let type = body["type"] as? String,
                  let webView = message.webView, let tab = BrowserTab.owner(of: webView) else { return }
            let host = body["host"] as? String ?? "-"
            switch type {
            case "read":
                DocumentPiP.log.notice("\(LogSite.name(host), privacy: .public) looked for documentPictureInPicture")
            case "automatic":
                let available = body["available"] as? Bool ?? false
                tab.hasAutomaticPictureInPicture = available
                DocumentPiP.log.notice("\(LogSite.name(host), privacy: .public) \(available ? "set" : "cleared", privacy: .public) its enterpictureinpicture handler")
            case "request":
                let width = body["width"] as? Int ?? 0, height = body["height"] as? Int ?? 0
                tab.pendingPictureInPicture = .init(
                    size: width > 0 && height > 0 ? CGSize(width: width, height: height) : nil,
                    prefersInitialPlacement: body["initial"] as? Bool ?? false,
                    allowsReturn: !(body["noReturn"] as? Bool ?? false),
                    asked: Date()
                )
                DocumentPiP.log.notice("\(LogSite.name(host), privacy: .public) asks for a picture-in-picture window \(width)x\(height)")
            case "closed":
                DocumentPiP.log.notice("\(LogSite.name(host), privacy: .public) picture-in-picture window closed")
            default:
                break
            }
        }
    }

    /// A window the page asked for, until the window.open that follows reaches Yuri.
    struct Request {
        var size: CGSize?
        var prefersInitialPlacement: Bool
        var allowsReturn: Bool
        var asked: Date
        /// Opened because Yuri ran the page's "enterpictureinpicture" handler.
        var isAutomatic = false
    }
}

extension BrowserTab {
    /// Runs the page's "enterpictureinpicture" handler: true when the page opened its
    /// picture-in-picture window. `leavingTab`: the person left the tab (the window then closes
    /// when they come back); otherwise they asked for it (⌥⌘P).
    func enterAutomaticPictureInPicture(leavingTab: Bool = true) async -> Bool {
        guard let webView = loadedWebView, hasAutomaticPictureInPicture else { return false }
        automaticPictureInPictureStarted = leavingTab ? Date() : nil
        let ran = (try? await webView.callAsyncJavaScript(
            "return typeof window[hook] === 'function' ? window[hook]() : false",
            arguments: ["hook": DocumentPiP.hook], in: nil, contentWorld: .page
        )) as? Bool ?? false
        guard ran else { return false }
        // The page opens its window from the handler, maybe after awaiting something.
        for _ in 0..<20 {
            if DocumentPiPWindow.shared.isShowing(self) { return true }
            try? await Task.sleep(for: .milliseconds(100))
        }
        return DocumentPiPWindow.shared.isShowing(self)
    }

    /// The window.open of a picture-in-picture request: shown in the floating panel.
    func openPictureInPictureWindow(configuration: WKWebViewConfiguration) -> WKWebView? {
        guard var request = pendingPictureInPicture, Date().timeIntervalSince(request.asked) < 2 else {
            pendingPictureInPicture = nil
            return nil
        }
        pendingPictureInPicture = nil
        if let started = automaticPictureInPictureStarted, Date().timeIntervalSince(started) < 3 {
            request.isAutomatic = true
        }
        automaticPictureInPictureStarted = nil
        return DocumentPiPWindow.shared.open(configuration: configuration, for: self, request: request)
    }
}
