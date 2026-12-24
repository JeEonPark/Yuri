import Foundation
import NaturalLanguage
import Observation
import Translation
import WebKit

/// Translates a tab's page the way Safari does, with Apple's on-device Translation (nothing is
/// sent to a web service):
///
/// - WebKit's text manipulation (the engine behind Safari's page translation) hands over the
///   page paragraph by paragraph. Each paragraph comes as tokens: its plain text runs and the
///   inline elements inside it (a link, bold text), each with an identifier.
/// - Each paragraph is translated whole, with every token marked on its words, so Translation
///   can reorder the sentence and still say which words belong to which token.
/// - The translated tokens go back to WebKit, which rebuilds the paragraph: a link follows its
///   translated words even when the word order changes ("Click [this link]" → "[이 링크를] 클릭").
/// - WebKit keeps reporting paragraphs the page adds later (infinite scroll, single-page apps).
///
/// WebKit cannot undo a translation, so "Show Original" reloads the page.
@MainActor
@Observable
final class PageTranslator {
    enum State: Equatable {
        case idle
        /// The first pass over the page is running.
        case translating
        case translated
        case failed(String)
    }

    private(set) var state: State = .idle
    /// The page's language (nil until detected).
    private(set) var pageLanguage: Locale.Language?
    /// Whether the page's language can be translated into the target (nil while checking).
    private(set) var isSupported: Bool?
    /// The language the current translation is from.
    private(set) var translatedFrom: Locale.Language?
    private(set) var translatedTo: Locale.Language?
    private(set) var done = 0
    private(set) var total = 0
    /// Drives the SwiftUI `translationTask` that hands out the translation session
    /// (it is also what shows macOS's download prompt for a language not yet installed).
    var configuration: TranslationSession.Configuration?
    /// Asks the address bar to open the translate popover (from the page menu).
    var popoverRequest = 0

    @ObservationIgnored weak var tab: BrowserTab?
    @ObservationIgnored private var queue: [TextManipulation.Paragraph] = []
    @ObservationIgnored private var isDraining = false
    /// WebKit has reported the paragraphs that were on the page when translation started.
    @ObservationIgnored private var initialScanDone = false
    /// After a translated page, the next page in the same language is translated too
    /// (until "Show Original").
    @ObservationIgnored private var keepTranslatingFrom: Locale.Language?
    /// Bumped on every new page, so late answers for the old page are dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var manipulation: TextManipulation?

    init(tab: BrowserTab) {
        self.tab = tab
    }

    /// Script world for reading the page's language (the page cannot see it).
    static let world = WKContentWorld.world(name: "YuriTranslate")

    /// The language pages are translated into.
    var target: Locale.Language {
        Locale.Language(identifier: tab?.store?.settings.translationTarget ?? BrowserSettings.defaultTranslationTarget)
    }

    var isActive: Bool { state == .translating || state == .translated }

    /// The page is in another language than the one pages are translated into.
    var isForeign: Bool {
        guard let pageLanguage else { return false }
        return !Self.same(pageLanguage, target)
    }

    // MARK: - Page lifecycle

    /// A new page was committed: the old page's translation is gone with it.
    func pageDidChange() {
        if isActive { keepTranslatingFrom = translatedFrom }
        generation += 1
        state = .idle
        pageLanguage = nil
        isSupported = nil
        queue = []
        done = 0
        total = 0
        initialScanDone = false
        configuration = nil
    }

    /// Works out the page's language after it loads; keeps translating if the previous page
    /// in this tab was translated from the same language.
    func pageDidLoad(in webView: WKWebView) async {
        let generation = generation
        let script = "({lang: document.documentElement.lang || '', text: (document.body ? document.body.innerText : '').slice(0, 4000)})"
        guard let info = try? await webView.callAsyncJavaScript("return \(script)", in: nil, contentWorld: Self.world) as? [String: Any],
              generation == self.generation else { return }
        guard let language = Self.detect(text: info["text"] as? String ?? "", declared: info["lang"] as? String ?? "") else {
            return
        }
        pageLanguage = language
        await checkSupport()
        guard generation == self.generation else { return }
        if isForeign, isSupported == true, let previous = keepTranslatingFrom, Self.same(previous, language), state == .idle {
            translate()
        }
    }

    /// Whether the page's language can go into the current target (rechecked when it changes).
    func checkSupport() async {
        guard let pageLanguage else { return }
        let generation = generation
        let status = await LanguageAvailability().status(from: pageLanguage, to: target)
        guard generation == self.generation else { return }
        isSupported = status != .unsupported
    }

    // MARK: - Translate / show original

    func translate(from source: Locale.Language? = nil) {
        // Still translating: starting over mid-run left the page stuck at "Translating…".
        guard state != .translating else { return }
        guard let webView = tab?.loadedWebView, let source = source ?? pageLanguage else { return }
        let target = target
        guard !Self.same(source, target) else { return }
        let generation = generation
        state = .translating
        translatedFrom = source
        translatedTo = target
        keepTranslatingFrom = source
        done = 0
        total = 0
        queue = []
        initialScanDone = false
        let configuration = TranslationSession.Configuration(source: source, target: target)
        if self.configuration == configuration {
            self.configuration?.invalidate()
        } else {
            self.configuration = configuration
        }

        let manipulation = manipulation ?? TextManipulation()
        self.manipulation = manipulation
        manipulation.onParagraphs = { [weak self] paragraphs in
            guard let self, generation == self.generation else { return }
            self.enqueue(paragraphs)
        }
        let started = manipulation.start(in: webView) { [weak self] in
            guard let self, generation == self.generation else { return }
            self.initialScanDone = true
            self.finishIfDone()
        }
        if !started {
            state = .failed("This version of macOS can't translate pages in Yuri.")
            self.configuration = nil
        }
    }

    /// Back to the page as the site sent it. WebKit can't undo a translation, so the page
    /// is loaded again.
    func showOriginal() {
        keepTranslatingFrom = nil
        queue = []
        configuration = nil
        state = .idle
        done = 0
        total = 0
        tab?.loadedWebView?.reload()
    }

    private func enqueue(_ paragraphs: [TextManipulation.Paragraph]) {
        guard isActive else { return }
        queue.append(contentsOf: paragraphs)
        total += paragraphs.count
        if !isDraining { configuration?.invalidate() }
    }

    private func finishIfDone() {
        if state == .translating, initialScanDone, queue.isEmpty, !isDraining {
            state = .translated
        }
    }

    // MARK: - Translating

    /// Runs inside the view's `translationTask` with its session: translates whatever is queued.
    func drain(_ session: TranslationSession) async {
        guard !isDraining, let webView = tab?.loadedWebView, let manipulation else { return }
        isDraining = true
        let generation = generation
        let target = target
        var first = true
        /// Something on this page has been translated (so a later failing batch is skipped, not
        /// taken for a broken translator).
        var translatedAny = done > 0
        while !queue.isEmpty, !Task.isCancelled, generation == self.generation {
            // What is on screen goes first (again after every batch, so scrolling is followed).
            let onScreen = await prioritizeVisible(in: webView)
            guard generation == self.generation else { break }
            // What is in view goes in small batches, so it shows up quickly; the rest in larger
            // ones (about the same cost per paragraph either way).
            let size = onScreen > 0 ? min(onScreen, 10) : (first ? 10 : 30)
            let batch = Array(queue.prefix(size))
            first = false
            queue.removeFirst(batch.count)
            // Paragraphs already in the target language (a page mixing languages) stay as they are.
            let wanted = batch.filter { !Self.isAlready($0.text, in: target) }
            do {
                let translated = try await translate(wanted, with: session)
                guard generation == self.generation else { break }
                manipulation.complete(translated, in: webView)
                if !translated.isEmpty { translatedAny = true }
                done = min(total, done + batch.count)
            } catch {
                if Task.isCancelled {
                    // The tab went to the background: carry on when it is shown again.
                    queue.insert(contentsOf: batch, at: 0)
                    break
                }
                guard generation == self.generation else { break }
                if translatedAny {
                    // One batch the translator refused (odd text): skip it, go on with the page.
                    done = min(total, done + batch.count)
                    continue
                }
                state = .failed(Self.describe(error))
                queue = []
                configuration = nil
                break
            }
        }
        isDraining = false
        if generation == self.generation { finishIfDone() }
    }

    /// Moves the queued paragraphs that are on screen (or just below) to the front, and the
    /// hidden ones (menus not open, collapsed sections) to the back. The page tells which text
    /// is in view; paragraphs are matched by their text.
    /// Returns how many queued paragraphs are in view.
    @discardableResult
    private func prioritizeVisible(in webView: WKWebView) async -> Int {
        guard queue.count > 1 else { return 0 }
        // Samples points across the screen (cheap, unlike measuring every text on the page,
        // which held up scrolling) and returns the texts of the elements found there.
        let script = """
        const seen = new Set(), done = new Set();
        // Every 12 points down (a line of text is taller), at a few points across.
        for (let y = 4; y < innerHeight; y += 12) {
          for (const x of [0.04, 0.15, 0.35, 0.6, 0.85]) {
            let element = document.elementFromPoint(innerWidth * x, y);
            for (let depth = 0; element && depth < 3; depth++, element = element.parentElement) {
              if (done.has(element)) break;
              done.add(element);
              for (const node of element.childNodes) {
                if (node.nodeType !== 3) continue;
                const text = node.nodeValue.replace(/\\s+/g, ' ').trim();
                if (text.length > 1) seen.add(text.slice(0, 120));
              }
            }
          }
        }
        return [...seen];
        """
        guard let texts = try? await webView.callAsyncJavaScript(script, in: nil, contentWorld: Self.world) as? [String] else { return 0 }
        let onScreen = Set(texts)
        func key(_ paragraph: TextManipulation.Paragraph) -> Int {
            // Matched on the paragraph's longest stretch of text: short ones ("Read", "Reply",
            // a repeated link title) are all over a page.
            let longest = paragraph.tokens.map { Self.normalized($0.content) }.max { $0.count < $1.count } ?? ""
            if !longest.isEmpty, onScreen.contains(longest) { return 0 }
            return paragraph.tokens.contains(where: \.isVisible) ? 1 : 2
        }
        let keyed = queue.map { (key($0), $0) }
        let inView = keyed.filter { $0.0 == 0 }.map(\.1)
        queue = inView + keyed.filter { $0.0 == 1 }.map(\.1) + keyed.filter { $0.0 == 2 }.map(\.1)
        return inView.count
    }

    private static func normalized(_ text: String) -> String {
        String(text.split(whereSeparator: \.isWhitespace).joined(separator: " ").prefix(120))
    }

    /// Translates paragraphs whole. A paragraph that is a single run of text goes in a batch;
    /// one with links or other inline elements goes on its own with each token's words marked
    /// (as a link to "yuri-token:<id>"), and the translation says which translated words carry
    /// which mark. (Batches don't return marked text, so those can't be batched.)
    private func translate(_ paragraphs: [TextManipulation.Paragraph], with session: TranslationSession) async throws -> [TextManipulation.Paragraph] {
        guard !paragraphs.isEmpty else { return [] }
        let plain = paragraphs.filter { $0.tokens.count == 1 }
        let rich = paragraphs.filter { $0.tokens.count > 1 }
        // Languages written without spaces between words.
        let unspaced: Set<String> = ["ja", "zh", "th", "lo", "km", "my"]
        let spaced = !unspaced.contains(translatedFrom?.languageCode?.identifier ?? "")
        var lastError: Error?
        // Short single-run paragraphs (dates, names, labels) failing must not take the rest down.
        var results: [TextManipulation.Paragraph] = []
        do {
            results = try await translatePlain(plain, with: session)
        } catch {
            if Task.isCancelled { throw error }
            lastError = error
        }
        // Rich paragraphs in one batch, their elements marked ⟦n⟧…⟦/n⟧ in the text; the
        // few whose marks don't come back intact are done one by one below.
        var leftover: [TextManipulation.Paragraph] = []
        if !rich.isEmpty {
            let requests = rich.enumerated().map { index, paragraph in
                TranslationSession.Request(sourceText: Self.bracketed(paragraph, spaced: spaced), clientIdentifier: String(index))
            }
            do {
                var translated = Set<Int>()
                for response in try await session.translations(from: requests) {
                    guard let index = response.clientIdentifier.flatMap(Int.init), rich.indices.contains(index),
                          let paragraph = Self.unbracketed(response.targetText, into: rich[index]) else { continue }
                    results.append(paragraph)
                    translated.insert(index)
                }
                leftover = rich.indices.filter { !translated.contains($0) }.map { rich[$0] }
            } catch {
                if Task.isCancelled { throw error }
                leftover = rich
            }
        }
        for paragraph in leftover {
            if Task.isCancelled { throw CancellationError() }
            do {
                if #available(macOS 26.4, *),
                   let text = try await session.translate(Self.marked(paragraph, spaced: spaced)).attributedTargetText {
                    results.append(Self.unmarked(text, into: paragraph))
                } else {
                    results += try await translateTokenByToken([paragraph], with: session)
                }
            } catch {
                if Task.isCancelled { throw error }
                lastError = error
            }
        }
        // Nothing at all could be translated: something is wrong with the session itself.
        if results.isEmpty, let lastError { throw lastError }
        return results
    }

    /// Single-run paragraphs, in one batch; one at a time if the batch is refused, so a single
    /// odd string doesn't stop the page.
    private func translatePlain(_ paragraphs: [TextManipulation.Paragraph], with session: TranslationSession) async throws -> [TextManipulation.Paragraph] {
        guard !paragraphs.isEmpty else { return [] }
        let requests = paragraphs.enumerated().map { index, paragraph in
            TranslationSession.Request(sourceText: paragraph.tokens[0].content, clientIdentifier: String(index))
        }
        func translated(_ paragraph: TextManipulation.Paragraph, _ text: String) -> TextManipulation.Paragraph {
            var paragraph = paragraph
            paragraph.tokens[0].content = Self.keepingSpaces(of: paragraph.tokens[0].content, text)
            return paragraph
        }
        do {
            let responses = try await session.translations(from: requests)
            return responses.compactMap { response in
                guard let index = response.clientIdentifier.flatMap(Int.init), paragraphs.indices.contains(index) else { return nil }
                return translated(paragraphs[index], response.targetText)
            }
        } catch {
            if Task.isCancelled { throw error }
            var results: [TextManipulation.Paragraph] = []
            var lastError: Error = error
            for paragraph in paragraphs {
                if Task.isCancelled { throw CancellationError() }
                do {
                    results.append(translated(paragraph, try await session.translate(paragraph.tokens[0].content).targetText))
                } catch {
                    lastError = error
                }
            }
            if results.isEmpty { throw lastError }
            return results
        }
    }

    /// Before macOS 26.4 (no marked text): each token on its own.
    private func translateTokenByToken(_ paragraphs: [TextManipulation.Paragraph], with session: TranslationSession) async throws -> [TextManipulation.Paragraph] {
        var results: [TextManipulation.Paragraph] = []
        for var paragraph in paragraphs {
            let indices = paragraph.tokens.indices.filter {
                !paragraph.tokens[$0].isExcluded && paragraph.tokens[$0].content.contains(where: \.isLetter)
            }
            let requests = indices.map { TranslationSession.Request(sourceText: paragraph.tokens[$0].content, clientIdentifier: String($0)) }
            for response in try await session.translations(from: requests) {
                guard let index = response.clientIdentifier.flatMap(Int.init) else { continue }
                paragraph.tokens[index].content = Self.keepingSpaces(of: paragraph.tokens[index].content, response.targetText)
            }
            results.append(paragraph)
        }
        return results
    }

    // MARK: - Marking tokens

    private static let markScheme = "yuri-token"

    /// Marks the words of each inline element (a link, bold text) in the paragraph. The
    /// paragraph's own text is left unmarked: the translation can split and reorder it freely.
    ///
    /// WebKit trims the spaces at token edges ("Click" "this link" "to continue"), so for a
    /// language written with spaces they are put back between tokens; otherwise the translator
    /// would read "Clickthis link".
    @available(macOS 26.4, *)
    private static func marked(_ paragraph: TextManipulation.Paragraph, spaced: Bool) -> AttributedString {
        var text = AttributedString()
        var previous: Character?
        for token in paragraph.tokens {
            if spaced, let previous, !previous.isWhitespace, let first = token.content.first, !first.isWhitespace,
               !first.isPunctuation || first == "(" {
                text += AttributedString(" ")
            }
            previous = token.content.last ?? previous
            var run = AttributedString(token.content)
            if token.isInline || token.isExcluded {
                run.link = URL(string: "\(markScheme):\(token.id)")
            }
            // (Excluded text is marked, not skipped: the translator then keeps it in place as a
            // unit, and its original text is put back afterwards anyway. Skipping it made the
            // translator glue it to the words around it.)
            text += run
        }
        return text
    }

    /// The paragraph as plain text with its elements marked ⟦n⟧…⟦/n⟧ (n = token position),
    /// so it can go in a batch.
    private static func bracketed(_ paragraph: TextManipulation.Paragraph, spaced: Bool) -> String {
        var text = ""
        var previous: Character?
        for (index, token) in paragraph.tokens.enumerated() {
            if spaced, let previous, !previous.isWhitespace, let first = token.content.first, !first.isWhitespace,
               !first.isPunctuation || first == "(" {
                text += " "
            }
            previous = token.content.last ?? previous
            text += token.isInline || token.isExcluded ? "⟦\(index + 1)⟧\(token.content)⟦/\(index + 1)⟧" : token.content
        }
        return text
    }

    /// ⟦n⟧…⟦/n⟧: of the marks tried, the one Apple's translator most often keeps intact while
    /// still translating the words inside (54 of 60 sentences, against 24 for [[n]]).
    private static let bracket = #/⟦(\d+)⟧([\s\S]*?)⟦\/\1⟧/#

    /// Reads a bracketed translation back; nil when the marks didn't survive intact.
    private static func unbracketed(_ translated: String, into paragraph: TextManipulation.Paragraph) -> TextManipulation.Paragraph? {
        var stretches: [(id: String?, text: String)] = []
        var rest = translated[...]
        var seen = Set<Int>()
        while let match = rest.firstMatch(of: bracket) {
            let before = String(rest[..<match.range.lowerBound])
            if !before.isEmpty { stretches.append((nil, before)) }
            guard let number = Int(match.output.1), paragraph.tokens.indices.contains(number - 1) else { return nil }
            seen.insert(number - 1)
            stretches.append((paragraph.tokens[number - 1].id, String(match.output.2)))
            rest = rest[match.range.upperBound...]
        }
        if !rest.isEmpty { stretches.append((nil, String(rest))) }
        // Every element must come back, and no stray marks may be left in the text.
        let marked = Set(paragraph.tokens.indices.filter { paragraph.tokens[$0].isInline || paragraph.tokens[$0].isExcluded })
        guard seen == marked, !stretches.contains(where: { $0.id == nil && ($0.text.contains("⟦") || $0.text.contains("⟧")) }) else {
            return nil
        }
        // The translator sometimes leaves the words inside a mark untranslated ("this link"):
        // those paragraphs are done again with the slower, exact method.
        for stretch in stretches {
            guard let id = stretch.id, let token = paragraph.tokens.first(where: { $0.id == id }), !token.isExcluded else { continue }
            let original = token.content.trimmingCharacters(in: .whitespacesAndNewlines)
            if original.count > 2, original.contains(where: \.isLetter),
               stretch.text.trimmingCharacters(in: .whitespacesAndNewlines) == original {
                return nil
            }
        }
        return assign(stretches, into: paragraph)
    }

    /// Reads the translation back into tokens, in the translated order: marked words go to
    /// their element's token, the unmarked stretches in between go to the paragraph's own text
    /// tokens in order.
    @available(macOS 26.4, *)
    private static func unmarked(_ translated: AttributedString, into paragraph: TextManipulation.Paragraph) -> TextManipulation.Paragraph {
        // The translation as stretches: (element token id, or nil for paragraph text, text).
        var stretches: [(id: String?, text: String)] = []
        for run in translated.runs {
            let piece = String(translated[run.range].characters)
            var id = run.link.flatMap { $0.scheme == markScheme ? String($0.absoluteString.dropFirst(markScheme.count + 1)) : nil }
            if let marked = id, !paragraph.tokens.contains(where: { $0.id == marked }) { id = nil }
            if let last = stretches.last, last.id == id {
                stretches[stretches.count - 1].text += piece
            } else {
                stretches.append((id, piece))
            }
        }

        return assign(stretches, into: paragraph)
    }

    /// Builds the translated paragraph from its stretches (element token id, or nil for the
    /// paragraph's own text): marked stretches go to their token, the others to the paragraph's
    /// text tokens in order.
    private static func assign(_ stretches: [(id: String?, text: String)], into paragraph: TextManipulation.Paragraph) -> TextManipulation.Paragraph {
        var plain = paragraph.tokens.filter { !$0.isInline && !$0.isExcluded }[...]
        var tokens: [TextManipulation.Token] = []
        var used = Set<String>()
        var carried = ""
        for stretch in stretches {
            if let id = stretch.id {
                if used.contains(id), let index = tokens.firstIndex(where: { $0.id == id }) {
                    // The element came back in two places: keep it in one.
                    if !tokens[index].isExcluded { tokens[index].content += stretch.text }
                } else if var token = paragraph.tokens.first(where: { $0.id == id }) {
                    if token.isExcluded {
                        // Excluded tokens (code, translate="no") go back exactly as they were;
                        // a particle the translation attached ("npm install을") moves on to the
                        // text after it.
                        if stretch.text.hasPrefix(token.content) {
                            carried = String(stretch.text.dropFirst(token.content.count))
                        }
                    } else {
                        token.content = stretch.text
                    }
                    tokens.append(token)
                    used.insert(id)
                }
            } else if var token = plain.popFirst() {
                token.content = carried + stretch.text
                carried = ""
                tokens.append(token)
                used.insert(token.id)
            } else if !tokens.isEmpty, !tokens[tokens.count - 1].isExcluded {
                // More stretches than text tokens: this one joins the words before it.
                tokens[tokens.count - 1].content += stretch.text
            } else if let index = tokens.lastIndex(where: { !$0.isExcluded }) {
                tokens[index].content += stretch.text
            }
        }
        // Tokens the translation didn't use: excluded ones are kept as they were, others emptied.
        for token in paragraph.tokens where !used.contains(token.id) {
            var kept = token
            if !token.isExcluded { kept.content = "" }
            tokens.append(kept)
        }
        var result = paragraph
        result.tokens = tokens
        return result
    }

    private static func keepingSpaces(of original: String, _ translated: String) -> String {
        let leading = original.prefix { $0.isWhitespace }
        let trailing = String(original.reversed().prefix { $0.isWhitespace }.reversed())
        return leading + translated.trimmingCharacters(in: .whitespaces) + trailing
    }

    // MARK: - Helpers

    /// The page's language from its text; the declared `lang` only when the text is too short.
    static func detect(text: String, declared: String) -> Locale.Language? {
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        if text.count >= 40, let dominant = recognizer.dominantLanguage, dominant != .undetermined {
            return Locale.Language(identifier: dominant.rawValue)
        }
        let declared = declared.trimmingCharacters(in: .whitespaces)
        return declared.isEmpty ? nil : Locale.Language(identifier: declared)
    }

    static func same(_ a: Locale.Language, _ b: Locale.Language) -> Bool {
        guard let codeA = a.languageCode, let codeB = b.languageCode else { return false }
        guard codeA == codeB else { return false }
        // Simplified and Traditional Chinese are different targets.
        if codeA.identifier == "zh", let scriptA = a.script, let scriptB = b.script { return scriptA == scriptB }
        return true
    }

    /// Text already in the target language is left alone; so is text without letters.
    private static func isAlready(_ text: String, in target: Locale.Language) -> Bool {
        guard text.contains(where: \.isLetter) else { return true }
        guard text.count >= 12 else { return false }
        let recognizer = NLLanguageRecognizer()
        recognizer.processString(text)
        guard let (language, confidence) = recognizer.languageHypotheses(withMaximum: 1).first,
              confidence > 0.8 else { return false }
        return same(Locale.Language(identifier: language.rawValue), target)
    }

    private static func describe(_ error: Error) -> String {
        if let error = error as? TranslationError, let reason = error.failureReason ?? error.errorDescription {
            return reason
        }
        return error.localizedDescription
    }
}

/// WebKit's text manipulation (not public API: `_startTextManipulationsWithConfiguration:` and
/// friends on WKWebView, the engine behind Safari's page translation), wrapped for Swift.
/// Every call checks that WebKit still has it.
@MainActor
final class TextManipulation: NSObject {
    struct Token {
        let id: String
        var content: String
        let isExcluded: Bool
        /// The element the text sits in (P, A, B, …).
        let tag: String
        /// Shown on the page (not hidden with CSS).
        var isVisible = true

        /// Text inside an inline element of its paragraph (a link, bold text).
        var isInline: Bool { Self.inlineTags.contains(tag) }

        static let inlineTags: Set<String> = [
            "A", "ABBR", "B", "BDI", "BDO", "BUTTON", "CITE", "CODE", "DATA", "DEL", "DFN", "EM", "FONT", "I",
            "INS", "KBD", "LABEL", "MARK", "Q", "S", "SAMP", "SMALL", "SPAN", "STRONG", "SUB", "SUP", "TIME",
            "U", "VAR",
        ]
    }

    struct Paragraph {
        let id: String
        var tokens: [Token]
        let isSubframe: Bool
        let isCrossSiteSubframe: Bool

        var text: String { tokens.filter { !$0.isExcluded }.map(\.content).joined() }
    }

    /// Paragraphs found on the page: first what is there, then whatever the page adds.
    var onParagraphs: (([Paragraph]) -> Void)?

    private static let startSelector = NSSelectorFromString("_startTextManipulationsWithConfiguration:completion:")
    private static let completeSelector = NSSelectorFromString("_completeTextManipulationForItems:completion:")
    private static let setDelegateSelector = NSSelectorFromString("_setTextManipulationDelegate:")

    /// Starts reporting the page's paragraphs. False when WebKit lacks the API.
    func start(in webView: WKWebView, scanned: @escaping () -> Void) -> Bool {
        guard webView.responds(to: Self.startSelector), webView.responds(to: Self.setDelegateSelector),
              let configuration = Self.make("_WKTextManipulationConfiguration") else { return false }
        webView.perform(Self.setDelegateSelector, with: self)
        configuration.setValue(true, forKey: "includeSubframes")
        configuration.setValue(Self.exclusionRules(), forKey: "exclusionRules")
        typealias Start = @convention(c) (AnyObject, Selector, AnyObject, @convention(block) () -> Void) -> Void
        let completion: @convention(block) () -> Void = {
            DispatchQueue.main.async { scanned() }
        }
        unsafeBitCast(webView.method(for: Self.startSelector), to: Start.self)(webView, Self.startSelector, configuration, completion)
        return true
    }

    /// Puts translated paragraphs back into the page.
    func complete(_ paragraphs: [Paragraph], in webView: WKWebView) {
        guard !paragraphs.isEmpty, webView.responds(to: Self.completeSelector) else { return }
        let items = paragraphs.compactMap(Self.item(for:))
        typealias Complete = @convention(c) (AnyObject, Selector, AnyObject, @convention(block) (NSArray?) -> Void) -> Void
        let completion: @convention(block) (NSArray?) -> Void = { _ in }
        unsafeBitCast(webView.method(for: Self.completeSelector), to: Complete.self)(webView, Self.completeSelector, items as NSArray, completion)
    }

    // MARK: Delegate (_WKTextManipulationDelegate)

    @objc(_webView:didFindTextManipulationItems:)
    func webView(_ webView: WKWebView, didFindTextManipulationItems items: [NSObject]) {
        let paragraphs = items.compactMap(Self.paragraph(from:))
        guard !paragraphs.isEmpty else { return }
        onParagraphs?(paragraphs)
    }

    @objc(_webView:didFindTextManipulationItem:)
    func webView(_ webView: WKWebView, didFindTextManipulationItem item: NSObject) {
        self.webView(webView, didFindTextManipulationItems: [item])
    }

    // MARK: Bridging

    /// Code, preformatted text and anything marked not to translate stays as it is.
    private static func exclusionRules() -> [NSObject] {
        typealias ForName = @convention(c) (UnsafeRawPointer, Selector, ObjCBool, NSString) -> UnsafeRawPointer?
        typealias ForAttribute = @convention(c) (UnsafeRawPointer, Selector, ObjCBool, NSString, NSString) -> UnsafeRawPointer?
        let ruleClass = "_WKTextManipulationExclusionRule"
        var rules: [NSObject] = []
        for element in ["pre", "code", "kbd", "samp", "var", "textarea"] {
            if let rule = create(ruleClass, "initExclusion:forElement:", { imp, object, selector in
                unsafeBitCast(imp, to: ForName.self)(object, selector, true, element as NSString)
            }) {
                rules.append(rule)
            }
        }
        if let rule = create(ruleClass, "initExclusion:forClass:", { imp, object, selector in
            unsafeBitCast(imp, to: ForName.self)(object, selector, true, "notranslate")
        }) {
            rules.append(rule)
        }
        if let rule = create(ruleClass, "initExclusion:forAttribute:value:", { imp, object, selector in
            unsafeBitCast(imp, to: ForAttribute.self)(object, selector, true, "translate", "no")
        }) {
            rules.append(rule)
        }
        return rules
    }

    /// `[[Class alloc] init…]` with Objective-C's ownership: init takes the allocated object
    /// and returns one owned here. (Going through `perform(_:)` leaked every object made:
    /// each translated paragraph's item and tokens stayed in memory.)
    private static func create(
        _ className: String, _ initializer: String,
        _ call: (IMP, UnsafeRawPointer, Selector) -> UnsafeRawPointer?
    ) -> NSObject? {
        let selector = NSSelectorFromString(initializer)
        guard let cls = NSClassFromString(className), cls.instancesRespond(to: selector),
              let initialize = class_getMethodImplementation(cls, selector),
              let allocated = (cls as AnyObject).perform(NSSelectorFromString("alloc"))?.toOpaque(),
              let result = call(initialize, UnsafeRawPointer(allocated), selector) else { return nil }
        return Unmanaged<NSObject>.fromOpaque(result).takeRetainedValue()
    }

    private static func make(_ className: String) -> NSObject? {
        typealias Initialize = @convention(c) (UnsafeRawPointer, Selector) -> UnsafeRawPointer?
        return create(className, "init") { imp, object, selector in
            unsafeBitCast(imp, to: Initialize.self)(object, selector)
        }
    }

    private static func paragraph(from item: NSObject) -> Paragraph? {
        guard let id = item.value(forKey: "identifier") as? String,
              let tokens = item.value(forKey: "tokens") as? [NSObject] else { return nil }
        return Paragraph(
            id: id,
            tokens: tokens.compactMap { token in
                guard let id = token.value(forKey: "identifier") as? String else { return nil }
                let info = token.value(forKey: "userInfo") as? [String: Any]
                return Token(id: id, content: token.value(forKey: "content") as? String ?? "",
                             isExcluded: (token.value(forKey: "excluded") as? Bool) ?? false,
                             tag: (info?["_WKTextManipulationTokenUserInfoTagNameKey"] as? String)?.uppercased() ?? "",
                             isVisible: (info?["_WKTextManipulationTokenUserInfoVisibilityKey"] as? Bool) ?? true)
            },
            isSubframe: (item.value(forKey: "isSubframe") as? Bool) ?? false,
            isCrossSiteSubframe: (item.value(forKey: "isCrossSiteSubframe") as? Bool) ?? false
        )
    }

    private static func item(for paragraph: Paragraph) -> NSObject? {
        let tokens: [NSObject] = paragraph.tokens.compactMap { token in
            guard let object = make("_WKTextManipulationToken") else { return nil }
            object.setValue(token.id, forKey: "identifier")
            object.setValue(token.content, forKey: "content")
            object.setValue(token.isExcluded, forKey: "excluded")
            object.setValue(["_WKTextManipulationTokenUserInfoTagNameKey": token.tag], forKey: "userInfo")
            return object
        }
        typealias Initialize = @convention(c) (UnsafeRawPointer, Selector, NSString, NSArray, ObjCBool, ObjCBool) -> UnsafeRawPointer?
        return create("_WKTextManipulationItem", "initWithIdentifier:tokens:isSubframe:isCrossSiteSubframe:") { imp, object, selector in
            unsafeBitCast(imp, to: Initialize.self)(object, selector, paragraph.id as NSString, tokens as NSArray,
                                                    ObjCBool(paragraph.isSubframe), ObjCBool(paragraph.isCrossSiteSubframe))
        }
    }
}
