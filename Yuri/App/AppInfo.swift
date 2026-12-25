import Foundation

/// Who made Yuri, where it lives, and which version this is.
enum AppInfo {
    static let repository = "JeEonPark/Yuri"
    static let maker = "DevJonny"
    static let makerSite = URL(string: "https://devjonny.me")!
    static let source = URL(string: "https://github.com/\(repository)")!
    static let help = URL(string: "https://github.com/\(repository)#readme")!
    static let claudeCode = URL(string: "https://claude.com/claude-code")!
    static let releases = URL(string: "https://github.com/\(repository)/releases")!
    static let newIssue = URL(string: "https://github.com/\(repository)/issues/new")!

    static var version: String {
        Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0"
    }
}

/// Site names in the system log. The log outlives a browsing session and other apps can read
/// it, so what the person visits stays out of it. To follow a problem on your own Mac:
/// `defaults write app.yuri.Yuri YuriLogsSites -bool true`, then open Yuri again.
enum LogSite {
    nonisolated static let isShown = UserDefaults.standard.bool(forKey: "YuriLogsSites")

    nonisolated static func name(_ host: String?) -> String {
        isShown ? host ?? "-" : "(site)"
    }
}
