import Foundation

/// Chrome builds of extensions sometimes use Chrome APIs WebKit doesn't have; one missing
/// piece at the top of a background script stops the whole extension (AdBlock and uBlock
/// died on `Object.values(chrome.webRequest.ResourceType)`: no popup, no blocking).
///
/// Yuri's copy of each installed extension gets a small shim that fills those gaps first:
/// the background service worker becomes a wrapper that loads the shim, then the original.
/// What the shim adds does nothing; it only keeps the extension from failing on it.
enum ExtensionCompatibility {
    static let shimName = "yuri-chrome-shim.js"
    static let wrapperName = "yuri-background.js"
    /// An invisible extension page that keeps a connection to the background open.
    static let keepAlivePage = "yuri-keep-alive.html"
    private static let keepAliveScript = "yuri-keep-alive.js"
    private static let originalKey = "yuri_original_service_worker"
    /// In the manifest of an extension that didn't ask to talk to apps on the Mac: Yuri added
    /// that, for the shim's own messages (see ExtensionAllowRules).
    static let addedMessagingKey = "yuri_added_native_messaging"

    /// Prepares an installed extension's folder (idempotent; run before every load, so a
    /// newer shim reaches extensions installed earlier).
    static func prepare(_ folder: URL) {
        let manifestURL = folder.appending(path: "manifest.json")
        guard let data = try? Data(contentsOf: manifestURL),
              var manifest = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              var background = manifest["background"] as? [String: Any] else { return }
        try? shim.write(to: folder.appending(path: shimName), atomically: true, encoding: .utf8)
        try? #"<!doctype html><script src="yuri-keep-alive.js"></script>"#
            .write(to: folder.appending(path: keepAlivePage), atomically: true, encoding: .utf8)
        try? keepAlive.write(to: folder.appending(path: keepAliveScript), atomically: true, encoding: .utf8)

        var changed = false
        if let worker = background["service_worker"] as? String {
            let original = manifest[originalKey] as? String ?? worker
            // The wrapper sits beside the original: the worker's own address decides where
            // its relative imports ("lib.js", webpack chunks) are looked up.
            let directory = (original as NSString).deletingLastPathComponent
            let name = (original as NSString).lastPathComponent
            let wrapperPath = directory.isEmpty ? wrapperName : "\(directory)/\(wrapperName)"
            let isModule = (background["type"] as? String) == "module"
            let wrapper = isModule
                ? "import '/\(shimName)';\nimport './\(name)';\n"
                : "importScripts('/\(shimName)', '\(name)');\n"
            try? wrapper.write(to: folder.appending(path: wrapperPath), atomically: true, encoding: .utf8)
            if worker != wrapperPath {
                manifest[originalKey] = original
                background["service_worker"] = wrapperPath
                changed = true
            }
        }
        // A worker that may keep encryption keys runs as a page instead (see `keepsKeys`).
        if background["scripts"] == nil, background["preferred_environment"] == nil,
           let worker = manifest[originalKey] as? String ?? background["service_worker"] as? String, keepsKeys(worker, in: folder) {
            background["scripts"] = [worker]
            background["preferred_environment"] = ["document"]
            changed = true
        }
        // A background page made of scripts (also when listed beside a service worker,
        // where WebKit may run the scripts): the shim goes first.
        if var scripts = background["scripts"] as? [String], scripts.first != shimName {
            scripts.insert(shimName, at: 0)
            background["scripts"] = scripts
            changed = true
        }
        if var permissions = manifest["permissions"] as? [String], ExtensionAllowRules.isAvailable,
           permissions.contains(where: { $0.hasPrefix("declarativeNetRequest") }), !permissions.contains("nativeMessaging") {
            permissions.append("nativeMessaging")
            manifest["permissions"] = permissions
            manifest[addedMessagingKey] = true
            changed = true
        }
        guard changed else { return }
        manifest["background"] = background
        if let updated = try? JSONSerialization.data(withJSONObject: manifest, options: [.prettyPrinted, .withoutEscapingSlashes]) {
            try? updated.write(to: manifestURL, options: .atomic)
        }
    }

    /// Whether a service worker may store CryptoKeys in IndexedDB. WebKit runs an extension's
    /// worker on its process's main thread; to store or read such a key the worker waits for
    /// that same thread, and the whole extension stops for good. A background page doesn't
    /// have the problem (and uses the same storage). Only workers that name both APIs, and
    /// nothing a page lacks, are moved.
    private static func keepsKeys(_ worker: String, in folder: URL) -> Bool {
        let root = folder.standardizedFileURL.path + "/"
        var waiting = [folder.appending(path: worker).standardizedFileURL], seen = Set<URL>()
        var usesDatabase = false, usesKeys = false
        while let file = waiting.popLast() {
            guard file.path.hasPrefix(root), seen.insert(file).inserted, let source = try? String(contentsOf: file, encoding: .utf8) else { continue }
            let text = source as NSString
            func has(_ pattern: String) -> Bool { text.range(of: pattern, options: .regularExpression).location != NSNotFound }
            if has(#"\bimportScripts\s*\(|\bskipWaiting\s*\(|\b(?:self|globalThis)\.registration\b"#) { return false }
            usesDatabase = usesDatabase || has(#"\bindexedDB\b"#)
            usesKeys = usesKeys || has(#"\bsubtle\b"#)
            // The modules it's made of.
            guard let imports = try? NSRegularExpression(pattern: #"\b(?:from|import)\s*\(?\s*["'](\.{0,2}/[^"']+)["']"#) else { continue }
            for match in imports.matches(in: source, range: NSRange(location: 0, length: text.length)) {
                let path = text.substring(with: match.range(at: 1))
                waiting.append((path.hasPrefix("/") ? folder.appending(path: String(path.dropFirst()))
                    : file.deletingLastPathComponent().appending(path: path)).standardizedFileURL)
            }
        }
        return usesDatabase && usesKeys
    }

    /// WebKit stops an idle extension background after about 30 seconds and starts it again
    /// for the next event; some extensions (AdBlock) take longer to start than their popup
    /// waits ("Oops, the menu had trouble loading"). WebKit keeps a background running while
    /// a connection to it is open, so this page holds one, reconnecting if it drops. Opened
    /// when the extension's toolbar button is used, for a few minutes (not for good: idle
    /// ad-blocker backgrounds held a quarter of a gigabyte each).
    private static let keepAlive = #"""
    (function connect() {
      const api = globalThis.browser || globalThis.chrome;
      const port = api.runtime.connect({ name: 'yuri-keep-alive' });
      const timer = setInterval(() => { try { port.postMessage(0); } catch (e) {} }, 20000);
      // One timer per connection: the old one goes when the connection drops.
      port.onDisconnect.addListener(() => { clearInterval(timer); setTimeout(connect, 1000); });
    })();
    """#

    static let shim = shimSource.replacingOccurrences(of: "YURI_ALLOW_RULES", with: ExtensionAllowRules.applicationID)

    private static let shimSource = #"""
// Fills in Chrome extension APIs WebKit doesn't have, so Chrome builds of extensions start.
// In the background: accept Yuri's keep-alive connection (see ExtensionCompatibility).
if (typeof window === 'undefined' || location.pathname.endsWith('/_generated_background_page.html')) {
  try {
    (globalThis.browser || globalThis.chrome).runtime.onConnect.addListener(port => {
      if (port.name === 'yuri-keep-alive') port.onMessage.addListener(() => {});
    });
  } catch (e) {}
}
(() => {
  const native = globalThis.browser || globalThis.chrome;
  if (!native) return;
  const emptyEvent = () => ({ addListener() {}, removeListener() {}, hasListener() { return false; }, hasListeners() { return false; } });
  const done = (value, callback) => { const p = Promise.resolve(value); if (typeof callback === 'function') p.then(callback); return p; };
  const step = action => { try { action(); } catch (e) {} };
  // Sets a missing property, also where plain assignment is refused.
  const fill = (target, name, value) => {
    if (!target || target[name] !== undefined) return;
    step(() => { target[name] = value; });
    if (target[name] === undefined) step(() => Object.defineProperty(target, name, { value, configurable: true, writable: true }));
  };

  // Events WebKit doesn't send: listeners are accepted and simply never called.
  const events = {
    webNavigation: ['onBeforeNavigate', 'onCommitted', 'onDOMContentLoaded', 'onCompleted', 'onErrorOccurred', 'onCreatedNavigationTarget', 'onReferenceFragmentUpdated', 'onTabReplaced', 'onHistoryStateUpdated'],
    tabs: ['onCreated', 'onUpdated', 'onMoved', 'onActivated', 'onHighlighted', 'onDetached', 'onAttached', 'onRemoved', 'onReplaced', 'onZoomChange'],
    webRequest: ['onBeforeRequest', 'onBeforeSendHeaders', 'onSendHeaders', 'onHeadersReceived', 'onAuthRequired', 'onResponseStarted', 'onBeforeRedirect', 'onCompleted', 'onErrorOccurred', 'onActionIgnored'],
    runtime: ['onStartup', 'onInstalled', 'onSuspend', 'onSuspendCanceled', 'onUpdateAvailable', 'onConnect', 'onMessage', 'onConnectExternal', 'onMessageExternal', 'onRestartRequired'],
    windows: ['onCreated', 'onRemoved', 'onFocusChanged', 'onBoundsChanged'],
    contextMenus: ['onClicked'],
    action: ['onClicked', 'onUserSettingsChanged'],
    alarms: ['onAlarm'],
    permissions: ['onAdded', 'onRemoved'],
    storage: ['onChanged'],
    declarativeNetRequest: ['onRuleMatchedDebug'],
  };
  // WebKit's webRequest refuses a whole listener over one thing it doesn't support (a
  // WebSocket address, a resource type it doesn't know); drop just that part.
  const types = new Set(['main_frame', 'sub_frame', 'stylesheet', 'script', 'image', 'font', 'object', 'xmlhttprequest', 'ping', 'csp_report', 'media', 'websocket', 'other']);
  const filterListeners = event => {
    if (!event || !event.addListener || event.__yuriFiltered) return;
    const addListener = event.addListener.bind(event);
    event.addListener = (callback, filter, ...rest) => {
      if (filter && typeof filter === 'object') {
        filter = Object.assign({}, filter);
        if (Array.isArray(filter.urls)) filter.urls = filter.urls.filter(url => !/^wss?:/i.test(url));
        if (Array.isArray(filter.types)) filter.types = filter.types.filter(type => types.has(type));
        if (Array.isArray(filter.urls) && filter.urls.length === 0) return;
      }
      try { return addListener(callback, filter, ...rest); }
      catch (e) { try { return addListener(callback, filter); } catch (e2) { console.warn('Yuri: webRequest listener not added', e2); } }
    };
    event.__yuriFiltered = true;
  };
  // Brings a namespace object up to what Chrome has.
  const patch = (name, namespace) => {
    for (const event of events[name] || []) step(() => fill(namespace, event, emptyEvent()));
    if (name === 'webRequest') {
      step(() => fill(namespace, 'ResourceType', { MAIN_FRAME: 'main_frame', SUB_FRAME: 'sub_frame', STYLESHEET: 'stylesheet', SCRIPT: 'script', IMAGE: 'image', FONT: 'font', OBJECT: 'object', XMLHTTPREQUEST: 'xmlhttprequest', PING: 'ping', CSP_REPORT: 'csp_report', MEDIA: 'media', WEBSOCKET: 'websocket', OTHER: 'other' }));
      for (const event of events.webRequest) step(() => { filterListeners(namespace[event]); keep.push(namespace[event]); });
    }
    if (name === 'tabs') step(() => fill(namespace, 'TAB_ID_NONE', -1));
    if (name === 'windows') step(() => { fill(namespace, 'WINDOW_ID_NONE', -1); fill(namespace, 'WINDOW_ID_CURRENT', -2); });
  };
  // WebKit's API objects are wrappers it may garbage-collect and make again when nothing
  // holds them, and what was added to them goes with them (AdBlock lost the filled-in
  // webNavigation.onHistoryStateUpdated that way). Holding them keeps the additions.
  // (Replacing the global browser/chrome objects instead breaks WebKit's message replies.)
  const keep = [];
  for (const name of Object.keys(events)) step(() => {
    const namespace = native[name];
    if (!namespace) return;
    keep.push(namespace);
    patch(name, namespace);
  });
  // A worker moved to a background page (see keepsKeys) still finds the extension's open pages
  // the way a worker does: 1Password asks whether its popup is on show.
  if (typeof window !== 'undefined' && location.pathname.endsWith('/_generated_background_page.html')) step(() => {
    const client = view => ({ id: view.location.href, type: 'window', frameType: 'top-level', url: view.location.href,
      visibilityState: view.document.visibilityState, focused: view.document.hasFocus(),
      postMessage: (...args) => view.postMessage(...args), focus: async () => { view.focus(); } });
    const views = () => native.extension.getViews().filter(view => view !== window).map(client);
    fill(globalThis, 'clients', { claim: async () => {}, matchAll: async options => options && options.type && !['window', 'all'].includes(options.type) ? [] : views(),
      get: async id => views().find(view => view.id === id), openWindow: async url => { await native.tabs.create({ url }); return null; } });
  });
  // Whole APIs WebKit lacks.
  const self = () => ({ id: native.runtime && native.runtime.id, name: '', enabled: true, installType: 'normal', type: 'extension', mayDisable: true });
  step(() => fill(native, 'idle', { IdleState: { ACTIVE: 'active', IDLE: 'idle', LOCKED: 'locked' }, queryState: (_, cb) => done('active', cb), setDetectionInterval() {}, getAutoLockDelay: cb => done(0, cb), onStateChanged: emptyEvent() }));
  step(() => fill(native, 'management', { getSelf: cb => done(self(), cb), getAll: cb => done([self()], cb), get: (_, cb) => done(self(), cb), onEnabled: emptyEvent(), onDisabled: emptyEvent(), onInstalled: emptyEvent(), onUninstalled: emptyEvent() }));
  // Settings from a company's administrator: there are none. 1Password's background stopped here too.
  step(() => {
    fill(native.storage, 'managed', { get: (_, cb) => done({}, typeof _ === 'function' ? _ : cb), getBytesInUse: (_, cb) => done(0, typeof _ === 'function' ? _ : cb) });
    fill(native.storage.managed, 'onChanged', emptyEvent());
    keep.push(native.storage.managed);
  });
  // Chrome's own password saving and filling, which password managers turn off: Yuri has none.
  step(() => {
    const setting = () => ({ get: (_, cb) => done({ value: false, levelOfControl: 'not_controllable' }, cb), set: (_, cb) => done(undefined, cb), clear: (_, cb) => done(undefined, cb), onChange: emptyEvent() });
    fill(native, 'privacy', { network: {}, websites: {}, services: { passwordSavingEnabled: setting(), autofillEnabled: setting(), autofillAddressEnabled: setting(), autofillCreditCardEnabled: setting() } });
  });
  // Nothing is shown; 1Password's background stopped at its first notifications listener.
  step(() => fill(native, 'notifications', {
    create: (id, options, cb) => typeof id === 'string' ? done(id, cb) : done(crypto.randomUUID(), options),
    update: (_, options, cb) => done(false, cb), clear: (_, cb) => done(false, cb), getAll: cb => done({}, cb),
    getPermissionLevel: cb => done('denied', cb),
    onClicked: emptyEvent(), onButtonClicked: emptyEvent(), onClosed: emptyEvent(), onPermissionLevelChanged: emptyEvent(), onShowSettings: emptyEvent(),
  }));
  // Chrome tells an extension with the "tabs" permission every tab's address. WebKit leaves it
  // out where the extension may not run (an empty tab, a local file, a site closed to
  // extensions), which AdBlock's menu couldn't take ("Oops! … had trouble loading"). A blank
  // page's address there: a page the extension can't do anything on, which is true.
  step(() => {
    const tabs = native.tabs, permissions = native.runtime.getManifest().permissions || [];
    if (!tabs || !permissions.includes('tabs')) return;
    const named = tab => { if (tab && typeof tab === 'object' && !tab.url) step(() => { tab.url = 'about:blank'; }); return tab; };
    for (const name of ['query', 'get', 'getCurrent']) step(() => {
      const original = tabs[name];
      if (typeof original !== 'function') return;
      const call = original.bind(tabs), fix = answer => Array.isArray(answer) ? answer.map(named) : named(answer);
      tabs[name] = (...args) => {
        const callback = args[args.length - 1];
        if (typeof callback === 'function') return call(...args.slice(0, -1), answer => callback(fix(answer)));
        return call(...args).then(fix);
      };
    });
  });
  // "Off on this site" rules go to Yuri: WebKit takes up to 40 seconds for any change to a
  // big list (see ExtensionAllowRules). The rest go where they went.
  step(() => {
    const rules = native.declarativeNetRequest, runtime = native.runtime;
    if (typeof window !== 'undefined' && !location.pathname.endsWith('/_generated_background_page.html')) return;
    if (!rules || !rules.updateDynamicRules || !runtime.sendNativeMessage) return;
    keep.push(rules, runtime);
    const ask = message => runtime.sendNativeMessage('YURI_ALLOW_RULES', message).then(answer => answer || {}, () => ({}));
    const isAllow = ({ action, condition }) => action && (action.type === 'allowAllRequests'
      || action.type === 'allow' && condition && !Object.keys(condition).length);
    for (const kind of ['Dynamic', 'Session']) {
      const get = rules['get' + kind + 'Rules'].bind(rules), update = rules['update' + kind + 'Rules'].bind(rules);
      const answer = (promise, callback) => { if (typeof callback === 'function') promise.then(callback, () => callback()); return promise; };
      rules['get' + kind + 'Rules'] = (filter, callback) => {
        if (typeof filter === 'function') { callback = filter; filter = undefined; }
        const wanted = filter && filter.ruleIds;
        return answer(Promise.all([get(), ask({ kind })]).then(([theirs, ours]) =>
          theirs.concat(ours.rules || []).filter(rule => !wanted || wanted.includes(rule.id))), callback);
      };
      rules['update' + kind + 'Rules'] = (options, callback) => answer((async () => {
        const add = options.addRules || [], remove = options.removeRuleIds || [];
        const ours = await ask({ kind, remove, add: add.filter(isAllow) });
        const held = new Set(ours.held), dropped = new Set(ours.dropped);
        const rest = { addRules: add.filter(rule => !held.has(rule.id)), removeRuleIds: remove.filter(id => !dropped.has(id)) };
        // Nothing left to change: WebKit would compile everything again all the same.
        if (rest.removeRuleIds.length) {
          const there = new Set((await get()).map(rule => rule.id));
          rest.removeRuleIds = rest.removeRuleIds.filter(id => there.has(id));
        }
        if (rest.addRules.length || rest.removeRuleIds.length) await update(rest);
      })(), callback);
    }
  });
  step(() => Object.defineProperty(globalThis, '__yuriCompatibilityObjects', { value: keep }));
})();
"""#
}
