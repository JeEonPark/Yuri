import WebKit

/// "Pause" and "Allow ads on this site" in ad blockers, at once.
///
/// An ad blocker turns itself off by adding a rule that allows everything on a page
/// (declarativeNetRequest's `allowAllRequests`), or everything at all (`allow` with no
/// condition: uBlock's Pause). WebKit compiles an extension's whole list
/// again for every such change: 20 to 40 seconds with uBlock's, while its popup waited and
/// its buttons seemed dead. Yuri keeps those rules itself instead (the shim in
/// ExtensionCompatibility hands them over) and leaves the extension's list out when loading a
/// page they allow, the way Safari turns content blockers off for a site.
///
/// Only rules that mean "this site" or "everywhere"; any other goes to WebKit as before.
@MainActor
final class ExtensionAllowRules {
    /// The "app" the shim sends its messages to.
    nonisolated static let applicationID = "app.yuri.allow-rules"

    /// By extension, then "Dynamic" (kept) or "Session" (until the extension starts again).
    private var rules: [String: [String: [[String: Any]]]] = [:]
    private let file: URL

    init(directory: URL) {
        file = directory.appending(path: "allow-rules.json")
        if let data = try? Data(contentsOf: file) {
            rules = (try? JSONSerialization.jsonObject(with: data)) as? [String: [String: [[String: Any]]]] ?? [:]
        }
    }

    func extensionStarts(_ id: String) { rules[id]?["Session"] = nil }

    func forget(_ id: String) {
        guard rules.removeValue(forKey: id) != nil else { return }
        save()
    }

    /// The shim's message: which rules to drop and add. Answers with the ones kept here, the
    /// ones dropped here and all of them now.
    func handle(_ message: Any, from id: String) -> [String: Any] {
        guard let message = message as? [String: Any], let kind = message["kind"] as? String, kind == "Dynamic" || kind == "Session" else { return [:] }
        var kept = rules[id]?[kind] ?? []
        let dropping = Set((message["remove"] as? [Any] ?? []).compactMap(Self.int))
        let dropped = kept.compactMap { Self.int($0["id"]) }.filter(dropping.contains)
        kept.removeAll { Self.int($0["id"]).map(dropping.contains) == true }
        let added = (message["add"] as? [[String: Any]] ?? []).filter { Scope($0) != nil }
        kept += added
        if !dropped.isEmpty || !added.isEmpty {
            rules[id, default: [:]][kind] = kept
            save()
        }
        return ["held": added.compactMap { Self.int($0["id"]) }, "dropped": dropped, "rules": kept]
    }

    /// The extensions whose lists stay out of a page.
    func extensionsAllowing(_ url: URL) -> Set<String> {
        guard let host = url.host()?.lowercased(), !rules.isEmpty else { return [] }
        return Set(rules.filter { $0.value.values.joined().contains { Scope($0)?.covers(host) == true } }.keys)
    }

    /// Loads a page without those extensions' lists. Not public API
    /// (`WKWebpagePreferences._setContentRuleListsEnabled:exceptions:`).
    func apply(to preferences: WKWebpagePreferences, for url: URL) {
        let allowing = extensionsAllowing(url)
        let selector = NSSelectorFromString("_setContentRuleListsEnabled:exceptions:")
        guard !allowing.isEmpty, preferences.responds(to: selector) else { return }
        typealias Set = @convention(c) (AnyObject, Selector, Bool, NSSet) -> Void
        unsafeBitCast(preferences.method(for: selector), to: Set.self)(preferences, selector, true, allowing as NSSet)
    }

    /// Where Yuri can do without WebKit's rules at all.
    nonisolated static var isAvailable: Bool {
        class_getInstanceMethod(WKWebpagePreferences.self, NSSelectorFromString("_setContentRuleListsEnabled:exceptions:")) != nil
    }

    private func save() {
        let kept = rules.compactMapValues { kinds in kinds["Dynamic"].flatMap { $0.isEmpty ? nil : ["Dynamic": $0] } }
        guard let data = try? JSONSerialization.data(withJSONObject: kept) else { return }
        try? data.write(to: file, options: .atomic)
    }

    private static func int(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }

    /// The pages a rule allows: everywhere, or some sites (with their subdomains).
    enum Scope: Equatable {
        case everywhere
        case sites([String])

        /// nil: more than that; not for Yuri to keep.
        init?(_ rule: [String: Any]) {
            let type = (rule["action"] as? [String: Any])?["type"] as? String
            if type == "allow", (rule["condition"] as? [String: Any])?.isEmpty == true {
                self = .everywhere
                return
            }
            guard type == "allowAllRequests", let condition = rule["condition"] as? [String: Any],
                  (condition["resourceTypes"] as? [String])?.contains("main_frame") == true,
                  Set(condition.keys).isSubset(of: ["urlFilter", "resourceTypes", "requestDomains", "isUrlFilterCaseSensitive"]) else { return nil }
            var filterSites: [String]?
            if let filter = condition["urlFilter"] as? String, !filter.isEmpty, filter.contains(where: { $0 != "*" }) {
                // "||example.com^", "||example.com/*^": the whole site.
                guard filter.hasPrefix("||") else { return nil }
                let host = filter.dropFirst(2).prefix { !"/^*:?|".contains($0) }
                guard !host.isEmpty, filter.dropFirst(2 + host.count).allSatisfy({ "/^*|".contains($0) }) else { return nil }
                filterSites = [host.lowercased()]
            }
            switch (filterSites, condition["requestDomains"] as? [String]) {
            case (nil, nil): self = .everywhere
            case (let sites?, nil), (nil, let sites?): self = .sites(sites.map { $0.lowercased() })
            default: return nil
            }
        }

        func covers(_ host: String) -> Bool {
            switch self {
            case .everywhere: true
            case .sites(let sites): sites.contains { host == $0 || host.hasSuffix("." + $0) }
            }
        }
    }
}
