import Foundation

/// What the address bar will do with the current input: open a link or run a search.
enum AddressSuggestion: Equatable {
    case open(URL)
    case search(query: String, url: URL)

    var url: URL {
        switch self {
        case .open(let url): url
        case .search(_, let url): url
        }
    }
}

enum AddressResolver {

    static func url(from input: String) -> URL? {
        suggestion(for: input)?.url
    }

    /// Decides whether input is a link (full URL, bare domain, localhost) or a search.
    static func suggestion(for input: String) -> AddressSuggestion? {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return nil }

        if !text.contains(" ") {
            if let url = URL(string: text), let scheme = url.scheme?.lowercased(),
               ["http", "https", "file", "about"].contains(scheme) {
                return .open(url)
            }
            if text.hasPrefix("localhost") || text.hasPrefix("127.0.0.1"), let url = URL(string: "http://\(text)") {
                return .open(url)
            }
            // An IP address (a router, a dev server on the network): opened, not searched.
            if isIPAddress(text), let url = URL(string: "http://\(text)") {
                return .open(url)
            }
            if looksLikeDomain(text), let url = URL(string: "https://\(text)") {
                return .open(url)
            }
        }
        guard let url = searchURL(for: text) else { return nil }
        return .search(query: text, url: url)
    }

    /// A search with the engine chosen in Settings.
    static func searchURL(for query: String) -> URL? {
        SearchEngine.current.searchURL(for: query)
    }

    /// "192.168.0.1", "10.0.0.5:8080/admin", "[::1]:3000": an IPv4 address (each part up to
    /// 255) or a bracketed IPv6 one, with an optional port and path.
    static func isIPAddress(_ text: String) -> Bool {
        let host: Substring
        if text.hasPrefix("[") {
            guard let close = text.firstIndex(of: "]") else { return false }
            host = text[text.index(after: text.startIndex)..<close]
            let rest = text[text.index(after: close)...]
            guard rest.isEmpty || rest.range(of: #"^(:\d{1,5})?(/.*)?$"#, options: .regularExpression) != nil else { return false }
            return host.contains(":") && host.allSatisfy { $0.isHexDigit || $0 == ":" || $0 == "." || $0 == "%" }
        }
        guard text.range(of: #"^\d{1,3}(\.\d{1,3}){3}(:\d{1,5})?(/.*)?$"#, options: .regularExpression) != nil else {
            return false
        }
        host = text.prefix { $0 != ":" && $0 != "/" }
        return host.split(separator: ".").allSatisfy { (Int($0) ?? 256) <= 255 }
    }

    private static func looksLikeDomain(_ text: String) -> Bool {
        let host = text.split(separator: "/", maxSplits: 1).first.map(String.init) ?? text
        let parts = host.split(separator: ".")
        guard parts.count >= 2, let tld = parts.last?.split(separator: ":").first else { return false }
        return tld.count >= 2 && tld.allSatisfy(\.isLetter)
    }
}
