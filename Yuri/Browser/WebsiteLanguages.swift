import Foundation
import WebKit

/// A language websites can be asked for.
struct WebsiteLanguage: Identifiable, Hashable {
    let code: String
    var id: String { code }

    /// "Korean", "English (United States)".
    var englishName: String {
        Locale(identifier: "en").localizedString(forIdentifier: code) ?? code
    }

    /// The language's name in itself: "한국어".
    var nativeName: String {
        Locale(identifier: code).localizedString(forIdentifier: code) ?? code
    }
}

/// Per-profile website languages, Chrome style: an ordered list, most preferred first.
///
/// WebKit only sends one app-wide language and has no per-web-view setting, so Yuri applies
/// a profile's list itself: as the Accept-Language of every page it loads (what servers use
/// to pick a page's language) and as navigator.language(s) inside pages.
enum WebsiteLanguages {
    /// Chrome's header format: ["ko-KR", "en-US"] → "ko-KR,ko;q=0.9,en-US;q=0.8,en;q=0.7".
    /// nil for an empty list (WebKit's default applies).
    nonisolated static func acceptLanguageHeader(for languages: [String]) -> String? {
        guard !languages.isEmpty else { return nil }
        var expanded: [String] = []
        for code in languages where !expanded.contains(code) {
            expanded.append(code)
            // A regional language also accepts its base language, unless the list has it elsewhere.
            if let base = code.split(separator: "-").first.map(String.init), base != code,
               !languages.contains(base), !expanded.contains(base) {
                expanded.append(base)
            }
        }
        return expanded.enumerated().map { index, code in
            guard index > 0 else { return code }
            let q = max(1.0 - Double(index) * 0.1, 0.1)
            return String(format: "%@;q=%.1f", code, q)
        }.joined(separator: ",")
    }

    /// What WebKit itself uses (set at launch, see `applyToWebKit`); empty: macOS's list.
    @MainActor static private(set) var webKitLanguages: [String] = []

    /// WebKit takes its languages from the app when its first page process starts, and
    /// keeps them: every request a page makes (data it fetches, images, frames), and its
    /// dates and numbers, use them. Yuri's per-profile header only reaches the page itself,
    /// so with macOS set to English first, sites fetched their content in English.
    /// This gives WebKit the first profile's list, for this run only (nothing is saved, and
    /// Yuri's own menus stay in the app's language). Call before any web view exists.
    @MainActor
    static func applyToWebKit(_ languages: [String]) {
        guard !languages.isEmpty else { return }
        webKitLanguages = languages
        var arguments = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        // An -AppleLanguages given on the command line wins.
        guard arguments["AppleLanguages"] == nil else { return }
        arguments["AppleLanguages"] = languages
        UserDefaults.standard.removeVolatileDomain(forName: UserDefaults.argumentDomain)
        UserDefaults.standard.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)
    }

    /// Whether a profile with `languages` needs navigator.language(s) changed in its pages:
    /// not when WebKit already uses them. (A changed value is a bot-check signal: Workers and
    /// dates still show WebKit's language, so it is kept to the profiles that need it.)
    @MainActor
    static func needsPageOverride(_ languages: [String]) -> Bool {
        !languages.isEmpty && languages.first != webKitLanguages.first
    }

    /// Makes navigator.language(s) report the first of `languages`, shaped like WebKit's own:
    /// one language, read through getters that look native (see NativeLook). Pages of the
    /// hosts in `except` keep WebKit's own.
    @MainActor
    static func userScript(for languages: [String], except hosts: [String] = []) -> WKUserScript {
        let json: (Any) -> String = { (try? JSONSerialization.data(withJSONObject: $0)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]" }
        let list = json(Array(languages.prefix(1)))
        let source = """
        (() => {
          if (\(json(hosts)).includes(location.hostname)) return;
        \(NativeLook.prelude)
          const languages = \(list);
          if (!languages.length) return;
          const proto = Navigator.prototype;
          const frozen = Object.freeze(languages.slice());
          const getters = { get languages() { return frozen; }, get language() { return frozen[0]; } };
          for (const name of ['languages', 'language']) {
            const descriptor = Object.getOwnPropertyDescriptor(proto, name);
            if (!descriptor) continue;
            Object.defineProperty(proto, name, { ...descriptor, get: yuriNative(Object.getOwnPropertyDescriptor(getters, name).get, 0) });
          }
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    /// Languages offered in "Add Languages": every language macOS knows, plus common regional variants.
    static let catalog: [WebsiteLanguage] = {
        var codes = Set<String>()
        for identifier in Locale.availableIdentifiers {
            if let code = Locale(identifier: identifier).language.languageCode?.identifier, code.count == 2 {
                codes.insert(code)
            }
        }
        codes.formUnion([
            "en-US", "en-GB", "en-AU", "en-CA", "en-IN", "es-ES", "es-419", "es-MX", "fr-FR", "fr-CA",
            "pt-BR", "pt-PT", "zh-CN", "zh-TW", "zh-HK", "de-DE", "de-CH", "it-IT", "ko-KR", "ja-JP",
        ])
        return codes.map(WebsiteLanguage.init(code:))
            .filter { $0.englishName != $0.code }
            .sorted { $0.englishName.localizedStandardCompare($1.englishName) == .orderedAscending }
    }()
}
