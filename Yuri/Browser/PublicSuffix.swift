import Foundation

/// Domains anyone can get a name under ("co.uk", "github.io"): sites there are strangers.
enum PublicSuffix {
    /// macOS's own list, the one its cookies go by. (`_CFHostIsDomainTopLevel` is not public API.)
    private static let systemCheck: (@convention(c) (CFString) -> Bool)? = {
        let framework = "/System/Library/Frameworks/CFNetwork.framework/CFNetwork"
        guard let library = dlopen(framework, RTLD_LAZY), let symbol = dlsym(library, "_CFHostIsDomainTopLevel") else { return nil }
        return unsafeBitCast(symbol, to: (@convention(c) (CFString) -> Bool).self)
    }()

    /// The common ones, should macOS's list go away.
    static let multiLabel: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "ltd.uk", "plc.uk", "me.uk", "net.uk",
        "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp", "ad.jp", "ed.jp", "gr.jp", "lg.jp",
        "co.kr", "or.kr", "ne.kr", "ac.kr", "go.kr", "re.kr", "pe.kr",
        "com.au", "net.au", "org.au", "edu.au", "gov.au", "id.au",
        "com.br", "com.cn", "net.cn", "org.cn", "gov.cn", "com.hk", "com.tw", "org.tw", "idv.tw",
        "com.sg", "com.my", "co.in", "net.in", "org.in", "co.id", "co.th", "in.th", "com.vn",
        "co.nz", "org.nz", "co.za", "com.mx", "com.ar", "com.tr", "com.ru", "com.ua", "co.il",
        "github.io", "gitlab.io", "vercel.app", "netlify.app", "pages.dev", "workers.dev",
        "herokuapp.com", "appspot.com", "web.app", "firebaseapp.com", "azurewebsites.net",
        "cloudfront.net", "s3.amazonaws.com", "blogspot.com", "glitch.me", "fly.dev", "onrender.com",
    ]

    static func isPublicSuffix(_ domain: String) -> Bool {
        !domain.contains(".") || multiLabel.contains(domain) || systemCheck?(domain as CFString) == true
    }

    static func isIPAddress(_ host: String) -> Bool {
        host.contains(":") || host.split(separator: ".").allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }
}
