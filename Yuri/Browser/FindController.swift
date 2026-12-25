import AppKit
import WebKit
import Observation

/// Find in page (⌘F): the find bar's state and the searching itself.
/// The searching and marking inside the page is FindMarks' (every match yellow, the current
/// one orange); in a PDF it's WebKit's own.
@MainActor
@Observable
final class FindController {
    var isVisible = false
    var query = ""
    /// Matches on the page (visible text only); 0 when nothing matches.
    var matchCount = 0
    /// The page has more matches than are counted.
    var hasMoreMatches = false
    /// 1-based position of the highlighted match.
    var currentMatch = 0
    /// Incremented to (re)focus the find field.
    var focusRequest = 0
    /// The field was asked to take the keyboard and hasn't yet (it may still be on its way
    /// into the window).
    @ObservationIgnored private(set) var needsFocus = false

    /// The page to search: a window's current tab, or a mini window's page.
    @ObservationIgnored var page: () -> WKWebView? = { nil }
    /// Searches and steps run one after another, so quick ⌘G presses never skip a match
    /// or leave the counter out of step with the page.
    @ObservationIgnored private var queue: Task<Void, Never>?
    /// Bumped by every new search; queued work for an older one is dropped.
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var typingPause: Task<Void, Never>?
    /// The page with matches marked in it.
    @ObservationIgnored private weak var markedPage: WKWebView?
    /// The page and its frames, with how many matches each has (empty for a PDF).
    @ObservationIgnored private var parts: [(marks: FindMarks, matches: FindMarks.Matches)] = []
    @ObservationIgnored private var watching: Task<Void, Never>?
    @ObservationIgnored private let results = FindResults()

    private var webView: WKWebView? { page() }

    func show() {
        // No page, no find bar.
        guard webView != nil else { return }
        isVisible = true
        requestFocus()
        if !query.isEmpty { restart() }
    }

    private func requestFocus() {
        needsFocus = true
        focusRequest += 1
    }

    /// The field has the keyboard: what was typed since ⌘F goes into it.
    func didFocus(in window: NSWindow) {
        needsFocus = false
        FindTypeAhead.release(in: window)
    }

    func hide() {
        guard isVisible else { return }
        needsFocus = false
        generation += 1
        typingPause?.cancel()
        isVisible = false
        clearMarks(selecting: true)
        // The last match stays selected, like other browsers; the keyboard goes back to the page.
        if let webView {
            webView.window?.makeFirstResponder(webView)
        }
    }

    /// ⌘E: search for the page's selected text.
    func useSelection() async {
        guard let webView,
              let text = try? await webView.evaluateJavaScript("window.getSelection().toString()") as? String else { return }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return show() }
        query = String(trimmed.prefix(200))
        isVisible = true
        requestFocus()
        restart()
    }

    /// The query changed: search again, after a short pause in typing.
    func queryChanged() {
        generation += 1
        let current = generation
        typingPause?.cancel()
        typingPause = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self, current == generation else { return }
            enqueue { await $0.search(generation: current) }
        }
    }

    func next() {
        guard !query.isEmpty else { return show() }
        // Closed with a search in it: marked again first, from where the page is.
        if !isVisible { return show() }
        step(backwards: false)
    }

    func previous() {
        guard !query.isEmpty else { return show() }
        // Closed with a search in it: marked again first, from where the page is.
        if !isVisible { return show() }
        step(backwards: true)
    }

    /// The tab changed: its page has its own matches.
    func tabDidChange() {
        generation += 1
        typingPause?.cancel()
        isVisible = false
        needsFocus = false
        matchCount = 0
        currentMatch = 0
        clearMarks(selecting: false)
    }

    // MARK: - Searching

    private func enqueue(_ work: @escaping @MainActor (FindController) async -> Void) {
        let previous = queue
        queue = Task { [weak self] in
            await previous?.value
            guard let self else { return }
            await work(self)
        }
    }

    /// The searched tab loaded another page: the counts are for that page now.
    func pageDidLoad(in webView: WKWebView) {
        guard isVisible, webView === self.webView else { return }
        restart()
    }

    private func restart() {
        generation += 1
        let current = generation
        enqueue { await $0.search(generation: current) }
    }

    private func search(generation current: Int) async {
        guard current == generation, let webView else { return }
        let text = query
        guard !text.isEmpty else {
            matchCount = 0
            currentMatch = 0
            await Self.removeMarks(from: webView, parts: parts, selecting: false)
            parts = []
            return
        }
        markedPage = webView
        watching?.cancel()
        guard await FindMarks(webView: webView).isSupported else {
            parts = []
            return show(await findInDocument(text, backwards: false, in: webView), generation: current)
        }
        var parts: [(marks: FindMarks, matches: FindMarks.Matches)] = []
        for marks in await FindMarks.all(in: webView) {
            parts.append((marks, await marks.search(text)))
        }
        // Even if dropped now: these are the parts with marks to take off.
        self.parts = parts
        guard current == generation else { return }
        updateCount()
        guard let first = parts.firstIndex(where: { $0.matches.count > 0 }) else {
            currentMatch = 0
            watch(generation: current)
            return
        }
        await go(toPart: first, index: parts[first].matches.start)
        watch(generation: current)
    }

    private func step(backwards: Bool) {
        let current = generation
        enqueue { find in
            guard current == find.generation, find.isVisible, let webView = find.webView else { return }
            guard !find.parts.isEmpty else {
                guard find.matchCount > 0 else { return }
                return find.show(await find.findInDocument(find.query, backwards: backwards, in: webView), generation: current)
            }
            // The page may have changed since: step from where the current match is now.
            let position = find.position(of: find.currentMatch)
            for i in find.parts.indices { find.parts[i].matches = await find.parts[i].marks.refresh() }
            guard current == find.generation else { return }
            find.updateCount()
            guard find.matchCount > 0 else { return find.currentMatch = 0 }
            var number = 1
            if let position {
                let part = find.parts[position.part]
                let before = find.parts[..<position.part].reduce(0) { $0 + $1.matches.count }
                number = before + min(part.matches.start, max(0, part.matches.count - 1)) + 1 + (backwards ? -1 : 1)
            }
            if number > find.matchCount { number = 1 }
            if number < 1 { number = find.matchCount }
            guard let next = find.position(of: number) else { return }
            await find.go(toPart: next.part, index: next.index)
        }
    }

    /// Which part of the page a match (from 1) is in, and which of its matches it is.
    private func position(of number: Int) -> (part: Int, index: Int)? {
        var left = number - 1
        guard left >= 0 else { return nil }
        for (i, part) in parts.enumerated() {
            if left < part.matches.count { return (i, left) }
            left -= part.matches.count
        }
        return nil
    }

    private func go(toPart target: Int, index: Int) async {
        currentMatch = parts[..<target].reduce(0) { $0 + $1.matches.count } + index + 1
        for (i, part) in parts.enumerated() where i == target || part.matches.count > 0 {
            await part.marks.go(to: i == target ? index : -1)
        }
    }

    private func updateCount() {
        matchCount = parts.reduce(0) { $0 + $1.matches.count }
        hasMoreMatches = parts.contains { $0.matches.hasMore }
    }

    /// Keeps the counter right while the page changes by itself (messages arriving, a list
    /// loading as it scrolls).
    private func watch(generation current: Int) {
        guard let page = parts.first?.marks else { return }
        watching = Task { [weak self] in
            while !Task.isCancelled, let change = await page.change() {
                guard let self, !Task.isCancelled, current == self.generation, !self.parts.isEmpty else { return }
                let position = self.position(of: self.currentMatch)
                self.parts[0].matches = change
                self.updateCount()
                if let position, position.part > 0 {
                    self.currentMatch = self.parts[..<position.part].reduce(0) { $0 + $1.matches.count } + position.index + 1
                } else if position != nil {
                    self.currentMatch = change.count > 0 ? change.start + 1 : 0
                }
            }
        }
    }

    /// After whatever search is still running (it would mark the page again).
    private func clearMarks(selecting: Bool) {
        watching?.cancel()
        guard let page = markedPage else { return }
        markedPage = nil
        enqueue { [weak page] find in
            // Searched again meanwhile.
            guard let page, find.markedPage !== page else { return }
            let parts = find.parts
            find.parts = []
            await Self.removeMarks(from: page, parts: parts, selecting: selecting)
        }
    }

    private static func removeMarks(from webView: WKWebView, parts: [(marks: FindMarks, matches: FindMarks.Matches)], selecting: Bool) async {
        for part in parts { await part.marks.clear(selecting: selecting) }
        let hide = NSSelectorFromString("_hideFindUI")
        if parts.isEmpty, webView.responds(to: hide) { webView.perform(hide) }
    }

    // MARK: - PDFs

    private static let limit = 10_000

    private func show(_ found: FindResults.Found?, generation current: Int) {
        guard current == generation else { return }
        matchCount = found?.count ?? 0
        hasMoreMatches = found?.hasMore ?? false
        currentMatch = found.map { ($0.index ?? 0) + 1 } ?? 0
    }

    /// WebKit's own find (not public API: `_findString:options:maxCount:`), which marks every
    /// match in yellow.
    private func findInDocument(_ text: String, backwards: Bool, in webView: WKWebView) async -> FindResults.Found? {
        let selector = NSSelectorFromString("_findString:options:maxCount:")
        let setDelegate = NSSelectorFromString("_setFindDelegate:")
        guard webView.responds(to: selector), webView.responds(to: setDelegate) else {
            let configuration = WKFindConfiguration()
            configuration.backwards = backwards
            let result = try? await webView.find(text, configuration: configuration)
            return result?.matchFound == true ? .init(count: 1, index: 0, hasMore: false) : nil
        }
        webView.perform(setDelegate, with: results)
        // _WKFindOptions: any case, backwards, around the end, point it out, mark every match,
        // say which one.
        let options: UInt = 1 << 0 | (backwards ? 1 << 3 : 0) | 1 << 4 | 1 << 6 | 1 << 7 | 1 << 9
        typealias Find = @convention(c) (AnyObject, Selector, NSString, UInt, UInt) -> Void
        let start = unsafeBitCast(webView.method(for: selector), to: Find.self)
        return await results.next(limit: Self.limit) {
            start(webView, selector, text as NSString, options, UInt(Self.limit))
        }
    }
}

/// WebKit's answers to a search (_WKFindDelegate), one search at a time.
@MainActor
final class FindResults: NSObject {
    struct Found {
        var count: Int
        /// The match selected now, from 0 (WebKit doesn't always know).
        var index: Int?
        var hasMore: Bool
    }

    private var waiting: CheckedContinuation<Found?, Never>?
    private var limit = 0
    private var round = 0

    /// Starts a search and waits for its answer (not forever: a page can crash).
    func next(limit: Int, _ start: () -> Void) async -> Found? {
        answer(nil)
        self.limit = limit
        round += 1
        let current = round
        return await withCheckedContinuation { continuation in
            waiting = continuation
            start()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(5))
                if let self, self.round == current { self.answer(nil) }
            }
        }
    }

    private func answer(_ found: Found?) {
        waiting?.resume(returning: found)
        waiting = nil
    }

    @objc(_webView:didFindMatches:forString:withMatchIndex:)
    func didFind(_ webView: WKWebView, matches: UInt, text: String, index: Int) {
        // Past the limit, WebKit answers with its largest number.
        let hasMore = matches > UInt(limit)
        let count = hasMore ? limit : max(1, Int(matches))
        answer(Found(count: count, index: (0..<count).contains(index) && !hasMore ? index : nil, hasMore: hasMore))
    }

    @objc(_webView:didFailToFindString:)
    func didFail(_ webView: WKWebView, text: String) {
        answer(nil)
    }
}
