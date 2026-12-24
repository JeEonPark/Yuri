import AppKit
import Foundation
import Observation
import WebKit

/// What a site can ask to use. The decision is remembered per profile and per site.
enum SitePermission: String, CaseIterable, Codable, Identifiable {
    // Raw values are persisted.
    case camera, microphone, location, popups

    var id: String { rawValue }

    var name: String {
        switch self {
        case .camera: "Camera"
        case .microphone: "Microphone"
        case .location: "Location"
        case .popups: "Pop-ups"
        }
    }

    var symbol: String {
        switch self {
        case .camera: "video.fill"
        case .microphone: "mic.fill"
        case .location: "location.fill"
        case .popups: "macwindow.on.rectangle"
        }
    }

    /// The prompt's wording: "example.com wants to use your camera".
    var phrase: String {
        switch self {
        case .camera: "use your camera"
        case .microphone: "use your microphone"
        case .location: "know your location"
        case .popups: "open pop-up windows"
        }
    }
}

/// A remembered answer. No entry means the site is asked.
enum SitePermissionDecision: String, Codable {
    // Raw values are persisted.
    case allow, block
}

/// What the person picked in the prompt.
enum PermissionAnswer {
    /// Allowed and remembered for the site.
    case allow
    /// Allowed for this request only; the site asks again next time.
    case allowOnce
    /// Refused and remembered for the site.
    case block
    /// Refused this time (the prompt was dismissed, or the page went away).
    case dismiss
}

/// A site's request waiting for an answer, shown over its page.
@MainActor
@Observable
final class PermissionRequest: Identifiable {
    enum Subject {
        case site([SitePermission])
        /// Screen sharing: asked every time, never remembered (like other browsers).
        case screen
    }

    let id = UUID()
    let origin: String
    let host: String
    let subject: Subject
    @ObservationIgnored private var continuation: CheckedContinuation<PermissionAnswer, Never>?

    init(origin: String, host: String, subject: Subject, continuation: CheckedContinuation<PermissionAnswer, Never>) {
        self.origin = origin
        self.host = host
        self.subject = subject
        self.continuation = continuation
    }

    var message: String {
        switch subject {
        case .site(let permissions):
            let phrases = permissions.map(\.phrase)
            let joined = phrases.count == 2 ? "\(phrases[0]) and \(permissions[1].name.lowercased())" : phrases.joined(separator: ", ")
            return "\(host) wants to \(joined)"
        case .screen:
            return "\(host) wants to share your screen"
        }
    }

    var symbols: [String] {
        switch subject {
        case .site(let permissions): permissions.map(\.symbol)
        case .screen: ["rectangle.on.rectangle"]
        }
    }

    var isRemembered: Bool {
        if case .screen = subject { false } else { true }
    }

    func answer(_ answer: PermissionAnswer) {
        continuation?.resume(returning: answer)
        continuation = nil
    }
}

/// A page wants to open another app ("Open “Slack”?"), as in Chrome. Shown over the page
/// until answered; "always" remembers the app's kind of link for the site.
@MainActor
final class AppLinkRequest: Identifiable {
    let id = UUID()
    let url: URL
    /// The link's scheme ("slack"), what is remembered.
    let scheme: String
    let origin: String
    let host: String
    let appName: String
    let appIcon: NSImage
    /// "Always allow" is offered: the asking frame has an origin of its own.
    var canRemember: Bool { !origin.isEmpty }

    init(url: URL, scheme: String, origin: String, host: String, appURL: URL) {
        self.url = url
        self.scheme = scheme
        self.origin = origin
        self.host = host
        appName = FileManager.default.displayName(atPath: appURL.path)
            .replacingOccurrences(of: ".app", with: "")
        appIcon = NSWorkspace.shared.icon(forFile: appURL.path)
    }
}

extension WKSecurityOrigin {
    /// "https://example.com" (with the port when it is not the scheme's default).
    var key: String {
        let defaultPort = (`protocol` == "https" && port == 443) || (`protocol` == "http" && port == 80) || port == 0
        return defaultPort ? "\(`protocol`)://\(host)" : "\(`protocol`)://\(host):\(port)"
    }
}

extension Profile {
    func decision(for permission: SitePermission, origin: String) -> SitePermissionDecision? {
        sitePermissions[origin]?[permission]
    }

    /// Sets (or with nil, forgets) a site's remembered answer.
    func setDecision(_ decision: SitePermissionDecision?, for permission: SitePermission, origin: String) {
        var site = sitePermissions[origin] ?? [:]
        site[permission] = decision
        sitePermissions[origin] = site.isEmpty ? nil : site
    }

    /// The site may open this kind of link (slack:, zoommtg:…) in its app without asking.
    func allowsAppLinks(_ scheme: String, from origin: String) -> Bool {
        allowedAppLinks[origin]?.contains(scheme) == true
    }

    func setAllowsAppLinks(_ allowed: Bool, scheme: String, from origin: String) {
        var schemes = allowedAppLinks[origin] ?? []
        if allowed { schemes.insert(scheme) } else { schemes.remove(scheme) }
        allowedAppLinks[origin] = schemes.isEmpty ? nil : schemes
    }

    /// Persisted form: origin → permission → decision.
    var savedSitePermissions: [String: [String: String]]? {
        guard !sitePermissions.isEmpty else { return nil }
        return sitePermissions.mapValues { site in
            Dictionary(uniqueKeysWithValues: site.map { ($0.key.rawValue, $0.value.rawValue) })
        }
    }

    func restoreSitePermissions(_ saved: [String: [String: String]]?) {
        sitePermissions = (saved ?? [:]).mapValues { site in
            Dictionary(uniqueKeysWithValues: site.compactMap { key, value in
                guard let permission = SitePermission(rawValue: key),
                      let decision = SitePermissionDecision(rawValue: value) else { return nil }
                return (permission, decision)
            })
        }.filter { !$0.value.isEmpty }
    }
}
