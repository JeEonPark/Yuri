import WebKit

/// The searching and marking inside a page for ⌘F, in Yuri's own script world.
///
/// WebKit's own find counts text nobody can see (transparent, off screen, in a closed menu)
/// and shows where you are by selecting it, which shows nothing on text that can't be
/// selected, such as buttons and menus. This finds only text on the page as seen, in reading
/// order, across bold and links, and in open shadow trees; and marks it with CSS custom
/// highlights: painted over the text, with no element added and nothing selected. Text inside
/// a field, or straight in a button, can't be painted that way: that gets an outline. WebKit doesn't paint
/// highlights on text that can't be selected either, so a match makes its own text selectable
/// while it's marked.
///
/// One runs in each frame. PDFs aren't pages of text: `isSupported` is false there.
@MainActor
struct FindMarks {
    struct Matches {
        var count: Int
        /// The one to start at: at or after where the search was, else what's on screen.
        var start: Int
        var hasMore: Bool
    }

    let webView: WKWebView
    /// nil: the page itself.
    var frame: WKFrameInfo?

    /// The page, then its frames. (Listing frames isn't public API: `_frames:`.)
    static func all(in webView: WKWebView) async -> [FindMarks] {
        let page = FindMarks(webView: webView)
        let selector = NSSelectorFromString("_frames:")
        guard webView.responds(to: selector) else { return [page] }
        let tree: NSObject? = await withCheckedContinuation { continuation in
            typealias Frames = @convention(c) (AnyObject, Selector, @escaping @convention(block) (NSObject?) -> Void) -> Void
            unsafeBitCast(webView.method(for: selector), to: Frames.self)(webView, selector) { continuation.resume(returning: $0) }
        }
        func below(_ node: NSObject) -> [FindMarks] {
            guard node.responds(to: NSSelectorFromString("childFrames")) else { return [] }
            return ((node.value(forKey: "childFrames") as? [NSObject]) ?? []).flatMap { child -> [FindMarks] in
                guard child.responds(to: NSSelectorFromString("info")), let info = child.value(forKey: "info") as? WKFrameInfo else { return [] }
                return [FindMarks(webView: webView, frame: info)] + below(child)
            }
        }
        return [page] + (tree.map(below) ?? [])
    }

    var isSupported: Bool {
        get async { await run("return document.contentType !== 'application/pdf' && !!(window.CSS && CSS.highlights)") as? Bool ?? false }
    }

    /// Marks every match in yellow.
    func search(_ text: String) async -> Matches {
        matches(from: await run("return yuriFind.search(text)", ["text": text]))
    }

    /// Looks again (the page may have changed).
    func refresh() async -> Matches {
        matches(from: await run("return yuriFind.refresh()"))
    }

    /// Marks one match in orange and scrolls to it; −1: none in this frame.
    func go(to index: Int) async {
        _ = await run("yuriFind.go(index)", ["index": index])
    }

    /// Answers when the page changed its matches by itself; nil once the search is over.
    func change() async -> Matches? {
        guard let answer = await run("return await yuriFind.change()") as? [String: Any] else { return nil }
        return matches(from: answer)
    }

    /// Takes the marks off; `selecting`: leaves the current match selected.
    func clear(selecting: Bool) async {
        _ = await run("yuriFind.clear(selecting)", ["selecting": selecting])
    }

    private func matches(from answer: Any?) -> Matches {
        let answer = answer as? [String: Any] ?? [:]
        return Matches(count: answer["count"] as? Int ?? 0, start: answer["start"] as? Int ?? 0, hasMore: answer["more"] as? Bool ?? false)
    }

    private func run(_ body: String, _ arguments: [String: Any] = [:]) async -> Any? {
        try? await webView.callAsyncJavaScript(Self.script + body, arguments: arguments, in: frame, contentWorld: .defaultClient)
    }

    private static let script = #"""
    if (!globalThis.yuriFind) globalThis.yuriFind = (() => {
      const LIMIT = 10000;
      const SKIPPED = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'SELECT', 'IFRAME', 'FRAME', 'OBJECT', 'VIDEO', 'AUDIO', 'CANVAS', 'HEAD']);
      const TEXT_FIELDS = new Set(['text', 'search', 'url', 'email', 'tel', 'number', 'submit', 'button', 'reset', '']);
      const FIELD = 'data-yuri-find', TEXT = 'data-yuri-find-text';
      const CSS_TEXT = `
        ::highlight(yuri-find) { background-color: #ffe600; color: #000; -webkit-text-fill-color: #000; }
        ::highlight(yuri-find-current) { background-color: #ff9500; color: #000; -webkit-text-fill-color: #000; }
        ::highlight(yuri-find-clear) { background-color: rgb(255 230 0 / 0.5); }
        ::highlight(yuri-find-clear-current) { background-color: rgb(255 149 0 / 0.6); }
        [${TEXT}] { -webkit-user-select: text !important; user-select: text !important; }
        [${FIELD}] { outline: 3px solid #ffe600 !important; outline-offset: 0 !important; }
        [${FIELD}="current"] { outline-color: #ff9500 !important; }`;
      // WebKit slows down with thousands of marks: past this many, those near the screen.
      const PAINTED = 600;
      let near = [0, 0], scrolled = 0;
      let needle = '', matches = [], current = -1, more = false;
      let sheets = new Map(), observer = null, timer = 0, waiting = null;

      const parentOf = (node) => node.assignedSlot || node.parentElement || (node.getRootNode().host ?? null);
      const fold = (text) => text.toLowerCase();

      // A node's text as compared: lower case, any run of spaces as one. `map` gives back the
      // place in the node, when it isn't simply the same.
      const prepare = (data, afterSpace) => {
        const lower = fold(data);
        if (lower.length === data.length && !/[^\S ]| {2}/.test(lower) && !(afterSpace && lower[0] === ' ')) return { text: lower, map: null };
        let text = '', space = afterSpace;
        const map = [];
        for (let i = 0; i < data.length; i++) {
          if (/\s/.test(data[i])) {
            if (!space) { text += ' '; map.push(i); }
            space = true;
          } else {
            space = false;
            for (const c of fold(data[i])) { text += c; map.push(i); }
          }
        }
        return { text, map };
      };

      const scan = () => {
        const found = [], roots = new Set([document]);
        const seen = new Map(), clipped = new Map();
        let run = [], text = '';
        more = false;

        // Seen at all: not hidden, and not inside a box squeezed to nothing.
        const isSeen = (element) => {
          let answer = seen.get(element);
          if (answer === undefined) {
            answer = !element.checkVisibility || element.checkVisibility({ opacityProperty: true, visibilityProperty: true, checkOpacity: true, checkVisibilityCSS: true });
            for (let e = element; answer && e; e = parentOf(e)) if (isSqueezed(e)) answer = false;
            seen.set(element, answer);
          }
          return answer;
        };
        const isSqueezed = (element) => {
          let answer = clipped.get(element);
          if (answer === undefined) {
            const style = getComputedStyle(element);
            answer = style.display !== 'inline' && style.display !== 'contents' && element !== document.documentElement && element !== document.body
              && ((style.overflowX !== 'visible' && element.clientWidth <= 1) || (style.overflowY !== 'visible' && element.clientHeight <= 1));
            clipped.set(element, answer);
          }
          return answer;
        };
        const styled = (cache, test) => (element) => {
          let answer = cache.get(element);
          if (answer === undefined) cache.set(element, answer = test(getComputedStyle(element), element));
          return answer;
        };
        const isLocked = styled(new Map(), (style, element) => element.hasAttribute(TEXT) || style.webkitUserSelect === 'none' || style.userSelect === 'none');
        // Letters cut out of a background (gradient text): a solid mark would cover them.
        const isClear = styled(new Map(), style => /^rgba\(.*, 0\)$|^transparent$/.test(style.webkitTextFillColor));
        // Where one could scroll to it: not cut off, not parked left of or above the page.
        const isReachable = (rects, element) => {
          const rect = [...rects].find(r => r.width > 1 && r.height > 1);
          if (!rect) return false;
          if (rect.right > 0 && rect.bottom > 0) return true;
          let x = scrollX, y = scrollY;
          for (let e = element; e; e = parentOf(e)) if (e !== document.scrollingElement) { x += e.scrollLeft; y += e.scrollTop; }
          return rect.right + x > 0 && rect.bottom + y > 0;
        };

        const place = (at, isEnd) => {
          let low = 0, high = run.length - 1;
          const wanted = isEnd ? at - 1 : at;
          while (low < high) { const middle = (low + high + 1) >> 1; if (run[middle].start <= wanted) low = middle; else high = middle - 1; }
          const piece = run[low], offset = wanted - piece.start;
          return [piece.node, (piece.map ? piece.map[offset] : offset) + (isEnd ? 1 : 0)];
        };
        // The end of a line or block: what it holds is searched as one text.
        const flush = () => {
          if (text.length >= needle.length) {
            for (let i = text.indexOf(needle); i !== -1; i = text.indexOf(needle, i + needle.length)) {
              if (found.length >= LIMIT) { more = true; break; }
              const [startNode, start] = place(i, false), [endNode, end] = place(i + needle.length, true);
              const element = startNode.parentElement || startNode.getRootNode().host;
              if (!element || !isSeen(element)) continue;
              const range = document.createRange();
              range.setStart(startNode, start);
              range.setEnd(endNode, end);
              if (!isReachable(range.getClientRects(), element)) continue;
              if (element.tagName === 'BUTTON') {
                if (found.at(-1)?.field !== element) found.push({ field: element, element });
                continue;
              }
              // Text that can't be selected (made so for the mark), in each piece of the match.
              const locked = [...new Set([startNode, endNode].map(n => n.parentElement).filter(Boolean))].filter(isLocked);
              found.push({ range, element, locked, isClear: isClear(element) });
            }
          }
          run = [];
          text = '';
        };

        const walk = (node) => {
          if (more) return;
          if (node.nodeType === Node.TEXT_NODE) {
            if (!node.data) return;
            const piece = prepare(node.data, text.endsWith(' '));
            if (piece.text) { run.push({ node, start: text.length, map: piece.map }); text += piece.text; }
            return;
          }
          if (node.nodeType !== Node.ELEMENT_NODE) return;
          const tag = node.tagName.toUpperCase();
          if (tag === 'BR') return flush();
          if (SKIPPED.has(tag)) return;
          if (tag === 'INPUT' || tag === 'TEXTAREA') {
            flush();
            if ((tag === 'TEXTAREA' || TEXT_FIELDS.has(node.type)) && prepare(node.value, false).text.includes(needle)
                && isSeen(node) && isReachable(node.getClientRects(), node)) found.push({ field: node, element: node });
            return;
          }
          const display = getComputedStyle(node).display;
          // Inert: what's behind a page's dialog, out of use.
          if (display === 'none' || node.inert) return;
          const isInline = display === 'inline' || display === 'contents';
          if (!isInline) flush();
          if (node.shadowRoot) { roots.add(node.shadowRoot); for (const child of node.shadowRoot.childNodes) walk(child); }
          else {
            const assigned = tag === 'SLOT' ? node.assignedNodes() : [];
            for (const child of assigned.length ? assigned : node.childNodes) walk(child);
          }
          if (!isInline) flush();
        };
        if (needle && innerWidth > 1 && innerHeight > 1) { walk(document.body || document.documentElement); flush(); }
        return { found, roots };
      };

      const style = (roots) => {
        for (const root of roots) {
          let sheet = sheets.get(root);
          if (!sheet) {
            sheet = new CSSStyleSheet();
            sheet.replaceSync(CSS_TEXT);
            sheets.set(root, sheet);
          }
          if (![...root.adoptedStyleSheets].includes(sheet)) root.adoptedStyleSheets = [...root.adoptedStyleSheets, sheet];
        }
      };

      const paint = () => {
        const [all, one, clear, clearOne] = [0, 1, 0, 1].map(priority => Object.assign(new Highlight(), { priority }));
        const fields = new Set(), texts = new Set();
        const [from, to] = matches.length > PAINTED ? near : [0, matches.length];
        matches.slice(from, to).forEach((match, n) => {
          const i = from + n;
          if (match.field) { fields.add(match.field); match.field.setAttribute(FIELD, i === current ? 'current' : ''); }
          else {
            const see = match.isClear ? [clear, clearOne] : [all, one];
            see[i === current ? 1 : 0].add(match.range);
            for (const element of match.locked) texts.add(element);
          }
        });
        for (const element of texts) if (!element.hasAttribute(TEXT)) element.setAttribute(TEXT, '');
        for (const root of sheets.keys()) {
          for (const field of root.querySelectorAll('[' + FIELD + ']')) if (!fields.has(field)) field.removeAttribute(FIELD);
          for (const element of root.querySelectorAll('[' + TEXT + ']')) if (!texts.has(element)) element.removeAttribute(TEXT);
        }
        CSS.highlights.set('yuri-find', all);
        CSS.highlights.set('yuri-find-current', one);
        CSS.highlights.set('yuri-find-clear', clear);
        CSS.highlights.set('yuri-find-clear-current', clearOne);
      };

      const rectOf = (match) => match.field ? match.field.getBoundingClientRect() : match.range.getBoundingClientRect();
      // In the page itself: something in a shadow tree is where its host is.
      const outermost = (node) => { while (node.getRootNode() instanceof ShadowRoot) node = node.getRootNode().host; return node; };
      const follows = (at, node) => {
        if (at.getRootNode() !== node.getRootNode()) { at = outermost(at); node = outermost(node); }
        return !!(at.compareDocumentPosition(node) & Node.DOCUMENT_POSITION_FOLLOWING);
      };
      // The same match, or the first one after where it was (its text was replaced).
      const find = (old) => {
        if (old) {
          const same = matches.findIndex(m => old.field ? m.field === old.field
            : m.range && m.range.startContainer === old.range.startContainer && m.range.startOffset === old.range.startOffset);
          if (same >= 0) return same;
          const at = old.field || (old.range.startContainer.isConnected ? old.range.startContainer : null);
          if (at && at.isConnected) {
            const next = matches.findIndex(m => follows(at, m.field || m.range.startContainer));
            if (next >= 0) return next;
          }
          return Math.min(current, matches.length - 1);
        }
        return onScreen();
      };
      const onScreen = () => Math.max(0, matches.findIndex(m => { const r = rectOf(m); return r.bottom > 0 && r.right > 0; }));
      // The matches on screen and some around them, to paint; false when they're painted already.
      const lookNear = () => {
        if (matches.length <= PAINTED) return false;
        const first = onScreen();
        let last = first;
        while (last + 1 < matches.length && rectOf(matches[last + 1]).top < innerHeight) last++;
        if (first >= near[0] && last < near[1] && near[1] <= matches.length) return false;
        near = [Math.max(0, first - PAINTED / 3), Math.min(matches.length, last + 1 + PAINTED / 3)];
        return true;
      };
      const onScroll = () => {
        if (matches.length <= PAINTED || scrolled) return;
        scrolled = setTimeout(() => {
          scrolled = 0;
          if (lookNear()) paint();
        }, 60);
      };
      const answer = (start) => ({ count: matches.length, start, more });

      const look = () => {
        const old = current >= 0 ? matches[current] : null;
        const result = scan();
        matches = result.found;
        style(result.roots);
        const start = matches.length ? find(old) : 0;
        current = old && matches.length ? start : -1;
        near = [0, 0];
        lookNear();
        paint();
        return answer(start);
      };

      const reveal = (match) => {
        const outside = (low, high, from, to) => low < from || high > to;
        for (let e = parentOf(match.field || match.element) && match.element; e; e = parentOf(e)) {
          if (e === document.scrollingElement || e === document.body || e === document.documentElement) continue;
          const canY = e.scrollHeight > e.clientHeight + 1, canX = e.scrollWidth > e.clientWidth + 1;
          if (!canY && !canX) continue;
          const s = getComputedStyle(e), box = e.getBoundingClientRect(), r = rectOf(match);
          if (canY && s.overflowY !== 'visible' && outside(r.top, r.bottom, box.top, box.bottom)) e.scrollTop += (r.top + r.bottom) / 2 - (box.top + box.bottom) / 2;
          if (canX && s.overflowX !== 'visible' && outside(r.left, r.right, box.left, box.right)) e.scrollLeft += (r.left + r.right) / 2 - (box.left + box.right) / 2;
        }
        // Room for a page's own header and Yuri's find bar.
        const r = rectOf(match);
        const down = outside(r.top, r.bottom, Math.min(90, innerHeight / 4), innerHeight - 20) ? (r.top + r.bottom - innerHeight) / 2 : 0;
        const right = outside(r.left, r.right, 0, innerWidth) ? (r.left + r.right - innerWidth) / 2 : 0;
        if (down || right) scrollBy({ top: down, left: right, behavior: 'instant' });
        try { if (frameElement) frameElement.scrollIntoView({ block: 'nearest', inline: 'nearest', behavior: 'instant' }); } catch (e) {}
      };

      const watch = () => {
        if (observer) return;
        // Soon after a change (replaced text has lost its mark), but on a page that never
        // stops changing only a small part of the time.
        let gap = 0, last = 0;
        observer = new MutationObserver(() => {
          if (timer) return;
          timer = setTimeout(() => {
            timer = 0;
            const began = performance.now(), before = matches.length, was = current, result = look();
            last = performance.now();
            gap = Math.max(50, (last - began) * 10);
            if ((before !== matches.length || was !== current) && waiting) { waiting({ ...result, start: Math.max(0, current) }); waiting = null; }
          }, Math.max(10, last + gap - performance.now()));
        });
        addEventListener('scroll', onScroll, { capture: true, passive: true });
        observer.observe(document, { childList: true, characterData: true, subtree: true });
      };
      const settle = () => { if (waiting) waiting(null); waiting = null; };

      return {
        search(text) {
          needle = prepare(text, false).text;
          const result = look();
          if (needle) watch();
          return result;
        },
        refresh: () => look(),
        go(index) {
          current = index >= 0 && index < matches.length ? index : -1;
          if (current >= 0) reveal(matches[current]);
          lookNear();
          paint();
        },
        change() {
          settle();
          return new Promise(resolve => { if (observer) waiting = resolve; else resolve(null); });
        },
        clear(selecting) {
          const match = matches[current];
          needle = ''; matches = []; current = -1;
          if (observer) observer.disconnect();
          removeEventListener('scroll', onScroll, { capture: true });
          clearTimeout(scrolled); scrolled = 0;
          observer = null;
          clearTimeout(timer); timer = 0;
          settle();
          paint();
          for (const name of ['', '-current', '-clear', '-clear-current']) CSS.highlights.delete('yuri-find' + name);
          for (const [root, sheet] of sheets) root.adoptedStyleSheets = [...root.adoptedStyleSheets].filter(s => s !== sheet);
          sheets = new Map();
          if (selecting && match && match.range) { const s = getSelection(); s.removeAllRanges(); s.addRange(match.range); }
        },
      };
    })();

    """#
}
