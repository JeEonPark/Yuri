import AppKit
import Observation
import WebKit

/// Keeps Claude out of a tab while the person signs in there. As soon as they are in a password
/// field, or a password manager fills one, every tool that touches the tab is refused, and what
/// was running there is cut off. It goes on by itself: on the next page, or once the field is
/// gone or empty. A card number or a one-time code holds Claude the same way, once it's filled in.
///
/// What the page's fields hold comes from SignInScript, in a world the page can't reach. Yuri's
/// own signs come on top: the person's key presses, which stop Claude before the page gets them,
/// and WebKit's secure input, which is on while a password field has focus, whatever the page says.
///
/// A script Claude ran earlier in the page could still be listening. So before a password goes
/// in, such a page is loaded anew, and the other fields are filled in again.
///
/// It doesn't protect from the site itself, which gets the password anyway.
@MainActor
@Observable
final class SignInGuard {
    static let shared = SignInGuard()

    enum Reason { case signIn, code, refreshed }

    static let heldMessage = """
        The user is signing in to this tab (or typing a card number or code), so you're paused in it: \
        nothing in it can be read or used for the moment. Don't try to get around this. Wait a little \
        (20 to 30 seconds), then make the same call again: it works by itself once they're done. Other \
        tabs work meanwhile. If the password is yours to type, the user still presses the sign-in \
        button. Still paused after a few tries: tell the user you're waiting for them, and that Resume \
        at the top of the page lets you go on.
        """

    private static let scriptMessage = """
        A password is filled in on this page, out of sight or by the site itself, so scripts can't run \
        on it. The other tools work: read_page, find, computer, form_input. If you need a script, \
        reload the page or go to another one first, if that loses nothing the user needs.
        """

    /// Tabs Claude is paused in, and why.
    private(set) var paused: [UUID: Reason] = [:]
    /// Those that say so on the page: Claude was working there, or tried to.
    private(set) var told: Set<UUID> = []

    /// What a frame's SignInScript said last.
    private struct Snapshot {
        var document = ""
        var isReady = false, isHidden = false, isTainted = false, reachesTop = false
        var focus = "", hasField = false, byUser = false, isLogin = false
        var hasPassword = false, hasCode = false, hasHiddenPassword = false, hasEmptyPassword = false
        var gate: String?

        init?(_ value: Any?) {
            guard let value = value as? [String: Any], let document = value["doc"] as? String else { return nil }
            func flag(_ key: String) -> Bool { value[key] as? Bool ?? false }
            self.document = document
            (isReady, isHidden, isTainted, reachesTop) = (flag("ready"), flag("hidden"), flag("tainted"), flag("reach"))
            (focus, hasField, byUser, isLogin) = (value["focus"] as? String ?? "", flag("field"), flag("byUser"), flag("login"))
            (hasPassword, hasCode, hasHiddenPassword, hasEmptyPassword) = (flag("hot"), flag("code"), flag("cold"), flag("empty"))
            gate = value["gate"] as? String
        }

        var hasFocusByUser: Bool { focus == "password" && byUser && !isHidden }
    }

    private struct Frame {
        /// nil: the main frame.
        var info: WKFrameInfo?
        var snapshot: Snapshot
        /// The page after a sign-in still asks for the password: it went wrong, and the person
        /// is about to try again. (Or it has the password in its address.)
        var asksAgain = false
    }

    private final class Watch {
        weak var tab: BrowserTab?
        /// By document.
        var frames: [String: Frame] = [:]
        /// Calls running in the tab, to cut off.
        var cuts: [UUID: () -> Void] = [:]
        var poll: Task<Void, Never>?
        /// Claude ran a script in the page on show.
        var isTainted = false
        /// The person is typing the user name.
        var isInLogin = false
        /// WebKit says a password field has focus and no frame's script does: nothing here can
        /// tell when it's over but a new page, or Resume.
        var isBlind = false
        var blindSigns = 0
        /// A password was filled in during this pause.
        var hadSecret = false
        /// Waiting for the next page to say what it holds.
        var awaitsPageSince: Date?
        var holdUntil = Date.distantPast
        var clearSince: Date?
        /// The page is being loaded anew before a password goes in: the person's clicks and keys
        /// wait for the new one.
        var isRenewing = false
        var saved: String?
        var restoreUntil: Date?
        /// Keys pressed meanwhile, for the new page.
        var keys: [NSEvent] = []
        /// The page came from a posted form: loading it again would post it again.
        var isPosted = false, nextIsPosted = false
        /// Claude is typing or setting a field: a code it puts in itself is no secret.
        var typingCalls = 0
    }

    @ObservationIgnored private var watches: [UUID: Watch] = [:]

    private func watch(for tab: BrowserTab) -> Watch {
        if let watch = watches[tab.id] { return watch }
        let watch = Watch()
        watch.tab = tab
        watches[tab.id] = watch
        return watch
    }

    // MARK: - Asking

    /// Claude is paused in the tab, or in one that shares its scripts (a sign-in pop-up and the
    /// page that opened it can reach into each other).
    func holds(_ tab: BrowserTab) -> Bool {
        guard !paused.isEmpty else { return false }
        return paused[tab.id] != nil || paused.keys.contains { id in
            watches[id]?.tab.map { $0.openerRoot === tab.openerRoot } ?? false
        }
    }

    /// The person is signing in in the tab on show: Claude opens its own tabs behind it.
    func isPaused(_ tab: BrowserTab?) -> Bool { tab.map { paused[$0.id] != nil } ?? false }

    func admit(_ tab: BrowserTab) throws {
        guard holds(tab) else { return }
        for id in paused.keys where watches[id]?.tab?.openerRoot === tab.openerRoot { told.insert(id) }
        throw ToolError(Self.heldMessage)
    }

    // MARK: - Around a tool call

    /// Runs a call's work in the tab, cut off as soon as Claude is paused there.
    func run<T>(in tab: BrowserTab, typing: Bool, _ body: @escaping @MainActor () async throws -> T) async throws -> T {
        try admit(tab)
        let watch = watch(for: tab)
        let id = UUID()
        if typing { watch.typingCalls += 1 }
        defer { if typing { watch.typingCalls -= 1 } }
        let work = Task { @MainActor in try await body() }
        let result = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<T, Error>) in
                var isDone = false
                let finish: (Result<T, Error>) -> Void = { result in
                    guard !isDone else { return }
                    isDone = true
                    watch.cuts[id] = nil
                    continuation.resume(with: result)
                }
                watch.cuts[id] = {
                    work.cancel()
                    finish(.failure(ToolError(Self.heldMessage)))
                }
                Task { @MainActor in finish(await work.result) }
            }
        } onCancel: {
            work.cancel()
        }
        try await inspect(tab, afterTyping: typing)
        return result
    }

    /// Stop: no call waits for its page any longer, such as for a long script.
    func cutAll() {
        for cut in watches.values.flatMap({ Array($0.cuts.values) }) { cut() }
    }

    /// Looks at the page itself, right before and right after a call: a password can be filled in
    /// without any sign. Throws if Claude has to stay out.
    func inspect(_ tab: BrowserTab, afterTyping: Bool = false) async throws {
        try admit(tab)
        // A page showing a dialog answers nothing until it's closed.
        guard tab.loadedWebView != nil, AutomationState.shared.dialogs[tab.id] == nil else { return }
        _ = try await look(at: tab, "return __yuriSignIn.\(afterTyping ? "excuse(true)" : "snapshot()")")
    }

    /// Right before a script of Claude's: the name of the event it must ask with (see SignInScript).
    func gateForScript(in tab: BrowserTab) async throws -> String {
        // Counted from here: the page may be replaced before the script runs, never the other way.
        let snapshot = try await look(at: tab, "return __yuriSignIn.arm()")
        if snapshot.hasHiddenPassword { throw ToolError(Self.scriptMessage) }
        guard let gate = snapshot.gate else { throw ToolError(Self.heldMessage) }
        watch(for: tab).isTainted = true
        return gate
    }

    private func look(at tab: BrowserTab, _ code: String) async throws -> Snapshot {
        for attempt in 0..<4 {
            guard let webView = tab.loadedWebView else { throw ToolError("This tab has no page now.") }
            switch await evaluate(code, in: webView, timeout: 5) {
            case .value(let value):
                guard let snapshot = Snapshot(value) else { break }
                receive(snapshot, from: nil, in: tab)
                noteSecureInput(watch(for: tab), webView)
                try admit(tab)
                return snapshot
            case .noAnswer:
                try admit(tab)
                // The call itself opened a dialog, which holds the page.
                if AutomationState.shared.dialogs[tab.id] != nil { return snapshotUnderDialog }
                throw ToolError("The page isn't answering, so Yuri can't tell whether a password is being typed in it. Try again in a moment.")
            case .gone: break
            }
            // Between two pages.
            try await Task.sleep(for: .milliseconds(100 * (attempt + 1)))
            try admit(tab)
        }
        throw ToolError("The page changed before it could be read. Try again.")
    }

    private var snapshotUnderDialog: Snapshot { Snapshot(["doc": "dialog"])! }

    private enum Answer { case value(Any?), gone, noAnswer }

    private func evaluate(_ code: String, _ arguments: [String: Any] = [:], in webView: WKWebView, frame: WKFrameInfo? = nil,
                          timeout: Double) async -> Answer {
        await withCheckedContinuation { continuation in
            var isDone = false
            let finish: (Answer) -> Void = { answer in
                guard !isDone else { return }
                isDone = true
                continuation.resume(returning: answer)
            }
            // The script is there already, but for pages from before it (and then it is put in).
            webView.callAsyncJavaScript(SignInScript.source + "\n" + code, arguments: arguments, in: frame, in: SignInScript.world) { result in
                switch result {
                case .success(let value): finish(.value(value))
                case .failure: finish(.gone)
                }
            }
            let tabID = BrowserTab.owner(of: webView)?.id
            Task { @MainActor in
                let deadline = Date().addingTimeInterval(timeout)
                while !isDone, Date() < deadline, tabID.flatMap({ AutomationState.shared.dialogs[$0] }) == nil {
                    try? await Task.sleep(for: .milliseconds(50))
                }
                finish(.noAnswer)
            }
        }
    }

    // MARK: - Signs

    /// From a frame's script.
    fileprivate func receive(_ body: Any, from info: WKFrameInfo, in tab: BrowserTab) {
        guard ClaudeAccess.shared.isEnabled, tab.profile?.isEphemeral == false, let snapshot = Snapshot(body) else { return }
        let watch = watch(for: tab)
        // Not when Claude clicked there itself, to fill in the user name.
        if snapshot.isLogin, watch.cuts.isEmpty { watch.isInLogin = true }
        receive(snapshot, from: info.isMainFrame ? nil : info, in: tab)
    }

    private func receive(_ snapshot: Snapshot, from info: WKFrameInfo?, in tab: BrowserTab) {
        let watch = watch(for: tab)
        var snapshot = snapshot
        // What Claude types itself: codes only. A password holds it whoever typed it.
        if watch.typingCalls > 0, paused[tab.id] == nil { snapshot.hasCode = false }
        if info == nil {
            // One main document at a time.
            for (document, frame) in watch.frames where frame.info == nil && document != snapshot.document { watch.frames[document] = nil }
            if snapshot.isTainted { watch.isTainted = true }
        }
        var frame = watch.frames[snapshot.document] ?? Frame(info: info, snapshot: snapshot)
        frame.snapshot = snapshot
        // Back in the field: from here, leaving it empty is enough.
        if snapshot.hasFocusByUser || !snapshot.hasEmptyPassword, !Self.carriesPassword(tab.loadedWebView?.url) { frame.asksAgain = false }
        watch.frames[snapshot.document] = frame
        if !watch.frames.values.contains(where: \.snapshot.isLogin) { watch.isInLogin = false }

        // Before anything is typed: a page Claude ran a script in is replaced.
        if watch.isTainted, !watch.isRenewing, snapshot.reachesTop, !snapshot.hasPassword,
           snapshot.hasFocusByUser || watch.isInLogin {
            pause(watch, .refreshed)
            renew(watch)
            return
        }
        settle(watch)
        if snapshot.reachesTop, snapshot.hasFocusByUser { _ = renewRelated(to: watch) }
    }

    /// The person pressed a key or pasted in the page (not Claude, see NativeInput). Before the
    /// page gets it. False: it mustn't get it, or not yet.
    func userWillType(_ event: NSEvent, in webView: WKWebView) -> Bool {
        guard let tab = BrowserTab.owner(of: webView), ClaudeAccess.shared.isEnabled, tab.profile?.isEphemeral == false else { return true }
        let isSecure = Self.hasSecureInput(webView)
        guard isSecure || watches[tab.id] != nil else { return true }
        let watch = watch(for: tab)
        if watch.isRenewing || watch.restoreUntil != nil || !watch.keys.isEmpty {
            watch.keys.append(event)
            return false
        }
        let focused = watch.frames.values.first { !$0.snapshot.focus.isEmpty }
        guard isSecure || focused != nil else { return true }
        let isPassword = isSecure || focused?.snapshot.focus == "password"
        watch.holdUntil = Date().addingTimeInterval(0.7)
        if isPassword, watch.isTainted, focused?.snapshot.reachesTop != false, focused?.snapshot.hasPassword != true, !watch.hadSecret {
            pause(watch, .refreshed)
            renew(watch)
            watch.keys.append(event)
            return false
        }
        pause(watch, isPassword ? .signIn : .code)
        if isPassword, renewRelated(to: watch) {
            watch.keys.append(event)
            return false
        }
        return true
    }

    /// A click in the page. False: it waits for the page that is on its way.
    func userMayClick(in webView: WKWebView) -> Bool {
        guard let tab = BrowserTab.owner(of: webView), let watch = watches[tab.id] else { return true }
        if watch.restoreUntil != nil {
            // The fields are about to be back.
            if let since = watch.awaitsPageSince, Date().timeIntervalSince(since) < 1 { return false }
            // The person goes on by themselves.
            (watch.restoreUntil, watch.saved, watch.keys) = (nil, nil, [])
            watch.holdUntil = Date().addingTimeInterval(15)
        }
        return !watch.isRenewing
    }

    /// Not public API (`_secureEventInputEnabledForTesting`): WebKit's own word that a password
    /// field has focus, in a window with the keyboard. Without it, only the page's fields tell.
    private static func hasSecureInput(_ webView: WKWebView) -> Bool {
        let key = "_secureEventInputEnabledForTesting"
        guard webView.responds(to: NSSelectorFromString(key)) else { return false }
        return webView.value(forKey: key) as? Bool ?? false
    }

    private func noteSecureInput(_ watch: Watch, _ webView: WKWebView) {
        let isExplained = watch.frames.values.contains(where: \.snapshot.hasField) || watch.isRenewing || watch.awaitsPageSince != nil
        guard Self.hasSecureInput(webView), !isExplained else { return watch.blindSigns = 0 }
        // Twice in a row: the page's own word may be on its way.
        watch.blindSigns += 1
        guard watch.blindSigns > 1, !watch.isBlind else { return }
        watch.isBlind = true
        pause(watch, .signIn)
    }

    // MARK: - Pausing

    private func reason(_ watch: Watch) -> Reason? {
        let snapshots = watch.frames.values
        if snapshots.contains(where: { $0.snapshot.hasPassword || $0.snapshot.hasFocusByUser || $0.asksAgain })
            || watch.isBlind || watch.isInLogin { return .signIn }
        return snapshots.contains { $0.snapshot.hasCode } ? .code : nil
    }

    private func settle(_ watch: Watch) {
        guard let tab = watch.tab else { return }
        let now = Date()
        if watch.frames.values.contains(where: { $0.snapshot.hasPassword || $0.snapshot.hasCode }) || watch.isBlind { watch.hadSecret = true }
        if let reason = reason(watch) {
            watch.clearSince = nil
            return pause(watch, reason)
        }
        guard paused[tab.id] != nil else { return watch.hadSecret = false }
        guard watch.awaitsPageSince == nil, !watch.isRenewing, watch.restoreUntil == nil, now > watch.holdUntil else { return watch.clearSince = nil }
        // Sites swap or clear a field for a moment while they sign in.
        let since = watch.clearSince ?? now
        watch.clearSince = since
        if !watch.hadSecret || now.timeIntervalSince(since) > 0.8 { resume(watch) }
    }

    private func pause(_ watch: Watch, _ reason: Reason) {
        guard let tab = watch.tab else { return }
        if paused[tab.id] == nil {
            paused[tab.id] = reason
            watch.clearSince = nil
            if AutomationState.shared.isActive(tab), ClaudeAccess.shared.canSee(tab) { told.insert(tab.id) }
        } else if paused[tab.id] == .code || (reason == .refreshed && paused[tab.id] != reason) {
            paused[tab.id] = reason
        }
        for other in watches.values where other.tab?.openerRoot === tab.openerRoot {
            for cut in Array(other.cuts.values) { cut() }
        }
        guard watch.poll == nil else { return }
        watch.poll = Task { [weak self, weak watch] in
            while !Task.isCancelled {
                let isBusy = watch.map { $0.isRenewing || $0.restoreUntil != nil || !$0.keys.isEmpty } ?? false
                try? await Task.sleep(for: .milliseconds(isBusy ? 50 : 250))
                guard !Task.isCancelled, let self, let watch else { return }
                await self.check(watch)
            }
        }
    }

    private func resume(_ watch: Watch) {
        watch.poll?.cancel()
        watch.poll = nil
        (watch.hadSecret, watch.isBlind, watch.blindSigns, watch.isInLogin) = (false, false, 0, false)
        (watch.clearSince, watch.awaitsPageSince, watch.restoreUntil, watch.saved) = (nil, nil, nil, nil)
        watch.holdUntil = .distantPast
        watch.isRenewing = false
        watch.keys = []
        guard let id = watch.tab?.id else { return }
        paused[id] = nil
        told.remove(id)
    }

    /// The person pressed Resume: what is filled in now doesn't hold Claude any more.
    func resumeByUser(_ tab: BrowserTab) {
        guard let watch = watches[tab.id], paused[tab.id] != nil else { return }
        Task {
            if let webView = tab.loadedWebView {
                let infos = [nil] + watch.frames.values.compactMap(\.info)
                watch.frames = [:]
                for info in infos {
                    if case .value(let value) = await evaluate("return __yuriSignIn.excuse(false)", in: webView, frame: info, timeout: 1),
                       let snapshot = Snapshot(value) {
                        watch.frames[snapshot.document] = Frame(info: info, snapshot: snapshot)
                    }
                }
            }
            resume(watch)
        }
    }

    /// While paused: asks every frame that had something to say.
    private func check(_ watch: Watch) async {
        guard let tab = watch.tab, let webView = tab.loadedWebView else {
            if watch.tab == nil { watch.poll?.cancel() }
            return
        }
        guard !watch.isRenewing else { return }
        if watch.restoreUntil == nil, !watch.keys.isEmpty, !renewRelated(to: watch) { passKeys(watch, to: webView) }
        let main = await evaluate("return __yuriSignIn.snapshot()", in: webView, timeout: 2)
        guard !Task.isCancelled else { return }
        if case .value(let value) = main, let snapshot = Snapshot(value) {
            if let since = watch.awaitsPageSince {
                guard snapshot.isReady || Date().timeIntervalSince(since) > 8 else { return }
                if let restoreUntil = watch.restoreUntil, let saved = watch.saved {
                    let answer = await evaluate("return __yuriSignIn.restore(saved)", ["saved": saved], in: webView, timeout: 2)
                    var isBack = false
                    if case .value(let value) = answer { isBack = value as? Bool ?? false }
                    guard isBack || Date() > restoreUntil else { return }
                    // Not there yet (a form that opens with a button): the person gets to it.
                    if !isBack {
                        watch.holdUntil = Date().addingTimeInterval(15)
                        watch.keys = []
                    }
                }
                watch.restoreUntil = nil
                watch.saved = nil
                watch.awaitsPageSince = nil
                // What was restored, and its focus, is in the next answer.
                if watch.holdUntil < Date() { watch.holdUntil = Date().addingTimeInterval(0.3) }
                receive(snapshot, from: nil, in: tab)
                if watch.hadSecret, (snapshot.hasEmptyPassword && !snapshot.hasPassword) || Self.carriesPassword(webView.url) {
                    watch.frames[snapshot.document]?.asksAgain = true
                }
                if watch.frames[snapshot.document]?.asksAgain != true { watch.hadSecret = false }
                return settle(watch)
            }
            if snapshot.isLogin { watch.isInLogin = true }
            receive(snapshot, from: nil, in: tab)
        }
        for (document, frame) in watch.frames {
            guard let info = frame.info else { continue }
            let answer = await evaluate("return __yuriSignIn.snapshot()", in: webView, frame: info, timeout: 2)
            guard !Task.isCancelled else { return }
            switch answer {
            case .value(let value):
                guard let snapshot = Snapshot(value), snapshot.document != document else {
                    if let snapshot = Snapshot(value) { receive(snapshot, from: info, in: tab) }
                    continue
                }
                guard snapshot.isReady else { continue }
                // The frame went to another page.
                watch.frames[document] = nil
                receive(snapshot, from: info, in: tab)
                if frame.snapshot.hasPassword, snapshot.hasEmptyPassword { watch.frames[snapshot.document]?.asksAgain = true }
            case .gone: watch.frames[document] = nil
            case .noAnswer: break
            }
        }
        noteSecureInput(watch, webView)
        settle(watch)
    }

    // MARK: - Pages

    /// A form sent the password in the address itself: the page holds Claude like the field did.
    private static func carriesPassword(_ url: URL?) -> Bool {
        guard let url, let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else { return false }
        return items.contains { item in
            let name = item.name.lowercased()
            return item.value?.isEmpty == false && (name.contains("pass") || name.contains("pwd") || name == "pw")
        }
    }

    /// Loads the page anew, without the scripts Claude ran in it.
    private func renew(_ watch: Watch) {
        guard let tab = watch.tab, let webView = tab.loadedWebView, !watch.isRenewing else { return }
        watch.isRenewing = true
        _ = renewRelated(to: watch)
        Task {
            if case .value(let saved) = await evaluate("return __yuriSignIn.save()", in: webView, timeout: 1) { watch.saved = saved as? String }
            if watch.isPosted, let url = webView.url, var parts = URLComponents(url: url, resolvingAgainstBaseURL: false) {
                parts.fragment = nil
                webView.load(URLRequest(url: parts.url ?? url))
            } else {
                webView.reload()
            }
            // The site doesn't answer: the person isn't locked out of the page for long.
            try? await Task.sleep(for: .seconds(10))
            if watch.isRenewing { renewalStopped(tab) }
        }
    }

    /// The page that opened this one, or one it opened, can read it if it's the same site: those
    /// Claude ran a script in are loaded anew as well. Whether any still is on its way.
    private func renewRelated(to watch: Watch) -> Bool {
        guard let tab = watch.tab else { return false }
        let related = watches.values.filter { other in
            guard other !== watch, other.isTainted, let page = other.tab else { return false }
            return page.openerRoot === tab.openerRoot && page.url?.host() == tab.url?.host()
        }
        for other in related where !other.isRenewing {
            other.isRenewing = true
            other.tab?.loadedWebView?.reload()
            Task {
                try? await Task.sleep(for: .seconds(10))
                if let page = other.tab { renewalStopped(page) }
            }
        }
        return !related.isEmpty
    }

    private func passKeys(_ watch: Watch, to webView: WKWebView) {
        let keys = watch.keys
        watch.keys = []
        for key in keys { webView.keyDown(with: key) }
    }

    /// The page stays (the person chose to, in its "Leave this page?", or it couldn't load).
    func renewalStopped(_ tab: BrowserTab) {
        guard let watch = watches[tab.id], watch.isRenewing else { return }
        watch.isRenewing = false
        watch.saved = nil
        // Not again and again.
        watch.isTainted = false
        watch.keys = []
    }

    func willNavigate(_ tab: BrowserTab, _ action: WKNavigationAction) {
        guard action.targetFrame?.isMainFrame == true, action.navigationType != .reload else { return }
        let isPosted = (action.request.httpMethod ?? "GET").uppercased() != "GET"
        if watches[tab.id] == nil, !isPosted { return }
        watch(for: tab).nextIsPosted = isPosted
    }

    /// Another page is on show.
    func didCommit(_ tab: BrowserTab) {
        guard let watch = watches[tab.id] else { return }
        watch.frames = [:]
        (watch.isTainted, watch.isInLogin, watch.isBlind, watch.blindSigns) = (false, false, false, 0)
        watch.isPosted = watch.nextIsPosted
        guard paused[tab.id] != nil else { return watch.isRenewing = false }
        watch.awaitsPageSince = Date()
        watch.holdUntil = .distantPast
        if watch.isRenewing {
            watch.isRenewing = false
            if watch.saved != nil { watch.restoreUntil = Date().addingTimeInterval(3) }
        }
    }

    func forget(_ tab: BrowserTab) {
        guard let watch = watches.removeValue(forKey: tab.id) else { return }
        for cut in Array(watch.cuts.values) { cut() }
        resume(watch)
    }

    /// The person clicked an extension's button, maybe a password manager's, which can fill in a
    /// password without the field ever having focus: a page Claude ran a script in is replaced first.
    func extensionWillAct(in tab: BrowserTab?) async {
        guard let tab, let watch = watches[tab.id], watch.isTainted, !watch.isRenewing, paused[tab.id] == nil,
              let webView = tab.loadedWebView,
              case .value(let value) = await evaluate("return __yuriSignIn.snapshot()", in: webView, timeout: 1),
              let snapshot = Snapshot(value), snapshot.hasEmptyPassword, !snapshot.hasPassword else { return }
        pause(watch, .refreshed)
        renew(watch)
        for _ in 0..<50 where watch.isRenewing || watch.awaitsPageSince != nil { try? await Task.sleep(for: .milliseconds(100)) }
        watch.holdUntil = Date().addingTimeInterval(15)
    }

    // MARK: - Setup

    static func install(on configuration: WKWebViewConfiguration) {
        configuration.userContentController.addUserScript(SignInScript.userScript)
        configuration.userContentController.add(Messages(), contentWorld: SignInScript.world, name: SignInScript.handlerName)
    }

    private final class Messages: NSObject, WKScriptMessageHandler {
        func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let webView = message.webView, let tab = BrowserTab.owner(of: webView) else { return }
            SignInGuard.shared.receive(message.body, from: message.frameInfo, in: tab)
        }
    }
}
