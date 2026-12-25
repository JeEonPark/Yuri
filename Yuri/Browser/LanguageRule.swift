import WebKit

/// Sends a profile's website languages with everything its pages load, as a WebKit content
/// rule that sets Accept-Language.
///
/// Nothing is loaded again for it, so a link stays a link: loaded again by Yuri, WebKit took
/// it as typed by the person (Sec-Fetch-Site said "none"), which weakens sites' own checks.
/// It also covers what can't be loaded again: forms, pop-ups, pages' own redirects, and
/// frames, images and data.
///
/// A rule that changes headers does nothing until the page's preferences name it, with the
/// addresses it may change (`_setActiveContentRuleListActionPatterns:`, not public API; how
/// WebKit's own extensions do it). Where that is missing, or the rule can't be made,
/// `setsLanguages` is false and Yuri loads navigations again with the header (see
/// BrowserTab.requestWithProfileLanguages).
@MainActor
final class LanguageRule {
    private let profileID: UUID
    private let controller: WKUserContentController
    /// The rules wanted now, and the ones in place (made in the background from `source`).
    private var source: String?
    private var list: WKContentRuleList?
    private var compiling: Task<Void, Never>?
    private var hasFailed = false
    private var changesEverySite = false

    /// The same name for every version of a profile's rule: pages open during a change go on
    /// with the new one.
    private var identifier: String { "yuri-languages-\(profileID.uuidString)" }

    init(profileID: UUID, controller: WKUserContentController) {
        self.profileID = profileID
        self.controller = controller
    }

    /// The rule takes care of the profile's languages (it may still be on its way, see `ready`).
    var setsLanguages: Bool { changesEverySite && !hasFailed }

    // MARK: Making it

    /// `cleansUp`: the profile had other languages before, in this run. WebKit keeps the
    /// header of a page's request and sends it again on reload, so without languages of its
    /// own the profile then gets a rule that takes it off.
    func update(languages: [String], cleansUp: Bool) {
        guard Self.isAvailable else { return }
        let header = languages == WebsiteLanguages.webKitLanguages ? nil : WebsiteLanguages.acceptLanguageHeader(for: languages)
        changesEverySite = header != nil
        let hosts = languages.isEmpty ? [] : unchangedHosts
        let wanted = Self.source(header: header, removes: cleansUp, except: hosts)
        guard wanted != source || hasFailed else { return }
        source = wanted
        hasFailed = false
        guard let wanted else {
            compiling = nil
            replaceList(with: nil)
            return
        }
        let previous = compiling
        compiling = Task {
            // One at a time: they are written under the same name.
            await previous?.value
            guard source == wanted else { return }
            let made = await Self.compile(wanted, identifier: identifier)
            guard source == wanted else { return }
            replaceList(with: made)
            hasFailed = made == nil
            compiling = nil
        }
    }

    /// Pages wait for this before they load.
    func ready() async {
        while let compiling { await compiling.value }
    }

    private func replaceList(with new: WKContentRuleList?) {
        if let list { controller.remove(list) }
        list = new
        if let new { controller.add(new) }
    }

    /// Compiled rules are files; WebKit keeps the one in use open, so it is removed from the
    /// folder at once and none are ever left over (except by a crash: the folder starts empty).
    private static let store: WKContentRuleListStore? = {
        let directory = AppPaths.support.appending(path: "LanguageRules")
        try? FileManager.default.removeItem(at: directory)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return WKContentRuleListStore(url: directory)
    }()

    private static func compile(_ source: String, identifier: String) async -> WKContentRuleList? {
        guard let store else { return nil }
        do {
            let list = try await store.compileContentRuleList(forIdentifier: identifier, encodedContentRuleList: source)
            try? await store.removeContentRuleList(forIdentifier: identifier)
            return list
        } catch {
            NSLog("Yuri: the language rule could not be made: \(error)")
            return nil
        }
    }

    /// nil: nothing to change. On the hosts in `except` the header is taken off, not just left
    /// alone: a redirect there from another site arrives with the one set for that site.
    /// Without the header, WebKit sends its own.
    private static func source(header: String?, removes: Bool, except hosts: [String]) -> String? {
        func rule(_ filter: String, _ action: [String: Any]) -> [String: Any] {
            ["trigger": ["url-filter": filter], "action": action]
        }
        func change(_ operation: [String: String]) -> [String: Any] {
            let header = operation.merging(["header": "Accept-Language"]) { $1 }
            // Below an extension's own rules (1 and up): one that sets the header wins.
            return ["type": "modify-headers", "priority": 0, "request-headers": [header]]
        }
        var rules: [[String: Any]] = []
        if let header {
            rules.append(rule(".*", change(["operation": "set", "value": header])))
        } else if removes {
            rules.append(rule(".*", change(["operation": "remove"])))
        }
        for host in hosts {
            let filter = "^[a-z]+://([^/]*@)?\(host.replacing(".", with: "\\."))[:/]"
            rules.append(rule(filter, ["type": "ignore-previous-rules"]))
            rules.append(rule(filter, change(["operation": "remove"])))
        }
        guard !rules.isEmpty, let data = try? JSONSerialization.data(withJSONObject: rules, options: .sortedKeys) else { return nil }
        return String(data: data, encoding: .utf8)
    }

    // MARK: Turning it on for a page

    /// Hosts that get WebKit's own header: sites shown plain (see ChallengePages), and
    /// Cloudflare's check itself, which got it before this rule too.
    private var unchangedHosts: [String] {
        let simple = /[a-z0-9._-]+/
        return (ChallengePages.plainHosts(for: profileID) + [ChallengePages.checkHost]).filter { $0.wholeMatch(of: simple) != nil }
    }

    /// Lets the rule work in the page or frame about to load. `pageHost`: the page a frame is
    /// in; a site shown plain loads everything with WebKit's own header.
    func apply(to preferences: WKWebpagePreferences, for action: WKNavigationAction, pageHost: String?) {
        guard list != nil else { return }
        let hosts = unchangedHosts
        let isMainFrame = action.targetFrame?.isMainFrame ?? true
        let isPlain = [action.request.url?.host(), isMainFrame ? nil : pageHost].contains { host in
            host.map { hosts.contains($0.lowercased()) } ?? false
        }
        // Extensions that change headers are named here as well: theirs stay.
        var patterns = preferences.value(forKey: Self.patternsKey) as? [String: Set<String>] ?? [:]
        patterns[identifier] = isPlain ? Set(hosts.map { "*://\($0)/*" }) : ["*://*/*"]
        preferences.perform(Self.setPatterns, with: patterns as NSDictionary)
    }

    private static let patternsKey = "_activeContentRuleListActionPatterns"
    private static let setPatterns = NSSelectorFromString("_setActiveContentRuleListActionPatterns:")

    static let isAvailable: Bool = {
        #if DEBUG
        // Lets the way without the rule be tried.
        if UserDefaults.standard.bool(forKey: "YuriDebugNoLanguageRule") { return false }
        #endif
        return [setPatterns, NSSelectorFromString(patternsKey)].allSatisfy {
            class_getInstanceMethod(WKWebpagePreferences.self, $0) != nil
        }
    }()
}
