import Foundation
import WebKit
import os

/// Cloudflare's "verify you are human" page runs without extensions.
///
/// With ad blockers installed the check failed every time, on the site's own page as well as
/// in its frame (challenges.cloudflare.com, closed to extensions for good, see
/// ExtensionManager.closedToExtensions); a private window, which runs no extensions, passed.
/// When a site answers with its challenge page (the response says `cf-mitigated: challenge`),
/// every extension loses access to that site until the site's own page comes back. The
/// denial also runs out by itself after a while, in case the page is left unsolved.
///
/// A site can also put the check inside its own page (a Turnstile widget): it
/// reads that page too, and failed there (code 600010) with the extensions on it, and again
/// in a profile whose language Yuri changes in pages (navigator.language said "ja" while
/// Workers and dates said WebKit's "ko-KR"). When it fails on a site Yuri changes, the site
/// is remembered as plain for the profile (no extensions, no language change, WebKit's own
/// header) and the page loads again that way.
@MainActor
enum ChallengePages {
    /// Where the check itself comes from.
    static let checkHost = "challenges.cloudflare.com"
    static let log = Logger(subsystem: "app.yuri.Yuri", category: "cloudflare")
    private static let pauseLimit: TimeInterval = 10 * 60

    private struct Pause {
        let pattern: WKWebExtension.MatchPattern
        /// Each extension's own setting for the site before, put back afterwards.
        let previous: [(context: WKWebExtensionContext, status: WKWebExtensionContext.PermissionStatus)]
    }

    /// Paused sites, by extension controller (one per profile) and host.
    private static var paused: [ObjectIdentifier: [String: Pause]] = [:]

    /// What the challenge reports to the page it sits in (passed, failed and its error code),
    /// written to the log. Listened to from a world of its own: the page sees nothing.
    static func install(on configuration: WKWebViewConfiguration, profileID: UUID) {
        let controller = configuration.userContentController
        controller.addUserScript(WKUserScript(source: listener, injectionTime: .atDocumentStart, forMainFrameOnly: true, in: world))
        controller.add(Reports(profileID: profileID), contentWorld: world, name: handlerName)
    }

    // MARK: Sites shown plain

    private static func defaultsKey(_ profileID: UUID) -> String { "ExtensionFreeSites-\(profileID.uuidString)" }

    /// Hosts of the profile where the check failed with Yuri's changes on: they get no
    /// extensions and no language change.
    static func plainHosts(for profileID: UUID) -> [String] {
        UserDefaults.standard.stringArray(forKey: defaultsKey(profileID)) ?? []
    }

    static func plainPatterns(for profileID: UUID) -> [WKWebExtension.MatchPattern] {
        plainHosts(for: profileID).compactMap { try? WKWebExtension.MatchPattern(string: "*://\($0)/*") }
    }

    /// The check failed on `host`'s own page: if Yuri changed that page (extensions, the
    /// profile's language), the site is shown plain from now on and the page loads again
    /// (once; a failure on a plain site has another cause).
    static func checkFailed(on host: String, in webView: WKWebView, profileID: UUID, profile: Profile?) {
        let controller = webView.configuration.webExtensionController
        let hasExtensions = controller.map { !$0.extensionContexts.isEmpty } ?? false
        let changesLanguage = profile.map { WebsiteLanguages.needsPageOverride($0.languages) } ?? false
        guard !host.isEmpty else { return }
        if !(hasExtensions || changesLanguage) || plainHosts(for: profileID).contains(host) {
            resetStateOnce(for: host, in: webView, profileID: profileID)
            return
        }
        guard let pattern = try? WKWebExtension.MatchPattern(string: "*://\(host)/*") else { return }
        UserDefaults.standard.set(plainHosts(for: profileID) + [host], forKey: defaultsKey(profileID))
        if let controller {
            for context in controller.extensionContexts {
                context.setPermissionStatus(.deniedExplicitly, for: pattern)
            }
            // A pause for this host (its challenge page) must not hand the extensions back.
            paused[ObjectIdentifier(controller)]?.removeValue(forKey: host)
        }
        profile?.updateLanguages()
        log.notice("\(LogSite.name(host), privacy: .public): the check failed with Yuri's changes on (extensions \(hasExtensions), language \(changesLanguage)); the site is shown plain from now on and loads again")
        webView.reload()
    }

    private static let world = WKContentWorld.world(name: "YuriChallenge")
    private static let handlerName = "yuriChallenge"
    private static let listener = """
    addEventListener('message', (event) => {
      // One the page made up can claim any origin.
      if (!event.isTrusted) return;
      const data = event.data;
      if (!data || typeof data !== 'object' || data.source !== 'cloudflare-challenge') return;
      let origin = '';
      try { origin = new URL(event.origin).hostname; } catch (e) {}
      if (!/(^|\\.)challenges\\.cloudflare\\.com$/.test(origin)) return;
      webkit.messageHandlers.\(handlerName).postMessage({
        event: String(data.event || ''), code: data.code === undefined ? '' : String(data.code), host: location.host,
      });
    }, true);
    """

    private final class Reports: NSObject, WKScriptMessageHandler {
        let profileID: UUID
        init(profileID: UUID) { self.profileID = profileID }

        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let event = body["event"] as? String ?? "", code = body["code"] as? String ?? ""
            // The page's host as WebKit knows it, not as the page says.
            let host = message.frameInfo.securityOrigin.host.lowercased()
            if event != "food" {
                ChallengePages.log.notice("\(LogSite.name(host), privacy: .public): challenge says \(event, privacy: .public)\(code.isEmpty ? "" : " (code \(code))", privacy: .public)")
            }
            if event == "fail", message.frameInfo.isMainFrame, let webView = message.webView {
                MainActor.assumeIsolated {
                    let profile = (webView.uiDelegate as? BrowserTab)?.profile
                    ChallengePages.checkFailed(on: host, in: webView, profileID: profileID, profile: profile)
                }
            }
        }
    }

    // MARK: What the profile remembers about Cloudflare

    /// Not public API (WKWebsiteDataRecordPrivate): what WebKit learned about sites (which
    /// are trackers, which were visited) and which servers speak HTTP/3. Neither is site
    /// data the page wrote, so clearing site data left them; profiles kept them apart.
    static let trackingDataTypes: Set<String> = [
        "_WKWebsiteDataTypeResourceLoadStatistics", "_WKWebsiteDataTypeAlternativeServices",
    ]

    /// Profiles and hosts already reset this run (a reset is tried once).
    private static var resetDone: Set<String> = []

    /// The check failed on a page Yuri leaves as it is (one profile kept failing on a
    /// site where another and a private window passed): what the profile remembers
    /// about Cloudflare goes, and the page loads again. Everything of cloudflare.com, and of
    /// the site only what WebKit learned about it: its sign-in cookies stay.
    private static func resetStateOnce(for host: String, in webView: WKWebView, profileID: UUID) {
        let store = webView.configuration.websiteDataStore
        // By profile: the web view's configuration (and its store object) is a new copy each time.
        let key = "\(profileID.uuidString)|\(host)"
        guard resetDone.insert(key).inserted else { return }
        log.notice("\(LogSite.name(host), privacy: .public): the check failed on a page Yuri leaves as it is; clearing what the profile remembers about Cloudflare and loading again")
        Task { @MainActor [weak webView] in
            let all = WKWebsiteDataStore.allWebsiteDataTypes().union(trackingDataTypes)
            let records = await store.dataRecords(ofTypes: all)
            let cloudflare = records.filter { $0.displayName == "cloudflare.com" }
            let site = records.filter { host == $0.displayName || host.hasSuffix("." + $0.displayName) }
            await store.removeData(ofTypes: all, for: cloudflare)
            await store.removeData(ofTypes: trackingDataTypes, for: site)
            log.notice("\(LogSite.name(host), privacy: .public): cleared \(cloudflare.count) Cloudflare and \(site.count) site records")
            webView?.reload()
        }
    }

    static func isChallenge(_ response: HTTPURLResponse) -> Bool {
        response.value(forHTTPHeaderField: "cf-mitigated")?.lowercased() == "challenge"
    }

    /// A page's own response arrived (before it is shown): its extensions are paused or
    /// given back.
    static func mainFrameResponse(_ response: HTTPURLResponse, controller: WKWebExtensionController?) {
        guard let controller, let host = response.url?.host()?.lowercased() else { return }
        let key = ObjectIdentifier(controller)
        if isChallenge(response) {
            guard paused[key]?[host] == nil,
                  let pattern = try? WKWebExtension.MatchPattern(string: "*://\(host)/*") else { return }
            let contexts = Array(controller.extensionContexts)
            let previous = contexts.map { (context: $0, status: $0.permissionStatus(for: pattern)) }
            let until = Date().addingTimeInterval(pauseLimit)
            for context in contexts {
                context.setPermissionStatus(.deniedExplicitly, for: pattern, expirationDate: until)
            }
            paused[key, default: [:]][host] = Pause(pattern: pattern, previous: previous)
            log.notice("\(LogSite.name(host), privacy: .public) shows Cloudflare's challenge: \(contexts.count) extensions paused there")
        } else if let pause = paused[key]?.removeValue(forKey: host) {
            for (context, status) in pause.previous {
                switch status {
                case .grantedExplicitly, .deniedExplicitly:
                    context.setPermissionStatus(status, for: pause.pattern)
                default:
                    context.setPermissionStatus(.unknown, for: pause.pattern)
                }
            }
            log.notice("\(LogSite.name(host), privacy: .public) passed Cloudflare's challenge: extensions back")
        }
    }
}
