import WebKit

/// Reads and works the page for Claude: its accessibility tree with element refs, finding
/// elements by words, its text, form fields. Runs in a content world of its own, so the page
/// can't see or touch it, and only when Claude asks (nothing is added to pages otherwise).
/// Positions come back in screenshot pixels: `factor` is screenshot pixels per CSS pixel
/// (0 when the page isn't on screen, and then positions are left out).
@MainActor
enum PageAgent {
    static let world = WKContentWorld.world(name: "YuriAgent")

    /// Calls `__yuriAgent[function](...arguments)` in the page's main frame.
    static func call(_ function: String, _ arguments: [Any], in webView: WKWebView) async throws -> Any? {
        let body = source + "\nreturn globalThis.__yuriAgent[name](...args);"
        return try await webView.callAsyncJavaScript(
            body, arguments: ["name": function, "args": arguments], in: nil, contentWorld: world
        )
    }

    static func string(_ function: String, _ arguments: [Any], in webView: WKWebView) async throws -> String {
        let value = try await call(function, arguments, in: webView)
        return value as? String ?? ""
    }

    static let source = #"""
    if (!globalThis.__yuriAgent) {
    const refs = new Map();
    const ids = new WeakMap();
    let nextRef = 1;
    const refOf = el => {
      let id = ids.get(el);
      if (!id) { id = 'ref_' + nextRef++; ids.set(el, id); refs.set(id, new WeakRef(el)); }
      return id;
    };
    const byRef = id => {
      const el = refs.get(String(id || '').trim())?.deref();
      if (!el || !el.isConnected) throw new Error(`No element ${id} on the page now (it changed). Call read_page or find again.`);
      return el;
    };
    const clean = s => (s || '').replace(/\s+/g, ' ').trim();
    const cut = (s, n) => s.length > n ? s.slice(0, n - 1) + '…' : s;
    const quote = s => JSON.stringify(s);

    const SKIP = new Set(['SCRIPT', 'STYLE', 'NOSCRIPT', 'TEMPLATE', 'HEAD', 'META', 'LINK', 'TITLE', 'BASE', 'PATH', 'DEFS', 'CLIPPATH', 'G']);
    const INPUT_ROLES = { button: 'button', submit: 'button', reset: 'button', image: 'button', checkbox: 'checkbox',
      radio: 'radio', range: 'slider', search: 'searchbox', number: 'spinbutton', file: 'button', color: 'button', hidden: null };
    const implicitRole = el => {
      const tag = el.tagName.toUpperCase();
      switch (tag) {
        case 'A': case 'AREA': return el.hasAttribute('href') ? 'link' : null;
        case 'BUTTON': case 'SUMMARY': return 'button';
        case 'INPUT': { const t = (el.getAttribute('type') || 'text').toLowerCase(); return t in INPUT_ROLES ? INPUT_ROLES[t] : 'textbox'; }
        case 'SELECT': return el.multiple || el.size > 1 ? 'listbox' : 'combobox';
        case 'TEXTAREA': return 'textbox';
        case 'OPTION': return 'option';
        case 'IMG': return el.getAttribute('alt') === '' ? null : 'img';
        case 'SVG': return (el.getAttribute('aria-label') || el.querySelector(':scope > title')) ? 'img' : null;
        case 'H1': case 'H2': case 'H3': case 'H4': case 'H5': case 'H6': return 'heading';
        case 'NAV': return 'navigation';
        case 'MAIN': return 'main';
        case 'HEADER': return el.closest('article, aside, main, nav, section') ? null : 'banner';
        case 'FOOTER': return el.closest('article, aside, main, nav, section') ? null : 'contentinfo';
        case 'ASIDE': return 'complementary';
        case 'FORM': return 'form';
        case 'SECTION': return el.hasAttribute('aria-label') || el.hasAttribute('aria-labelledby') ? 'region' : null;
        case 'ARTICLE': return 'article';
        case 'UL': case 'OL': return 'list';
        case 'LI': return 'listitem';
        case 'TABLE': return 'table';
        case 'TR': return 'row';
        case 'TH': return 'columnheader';
        case 'TD': return 'cell';
        case 'DIALOG': return 'dialog';
        case 'IFRAME': return 'iframe';
        case 'VIDEO': return 'video';
        case 'AUDIO': return 'audio';
        case 'PROGRESS': return 'progressbar';
        case 'FIELDSET': return 'group';
        case 'LABEL': return 'label';
      }
      return null;
    };
    const roleOf = el => clean(el.getAttribute('role')).split(' ')[0] || implicitRole(el);
    const INTERACTIVE = new Set(['button', 'link', 'textbox', 'searchbox', 'checkbox', 'radio', 'combobox', 'listbox',
      'option', 'slider', 'spinbutton', 'switch', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio', 'treeitem']);
    const STRUCTURE = new Set(['heading', 'img', 'navigation', 'main', 'banner', 'contentinfo', 'complementary', 'form',
      'region', 'article', 'list', 'listitem', 'table', 'row', 'columnheader', 'cell', 'dialog', 'alertdialog', 'alert',
      'iframe', 'video', 'audio', 'progressbar', 'group', 'menu', 'menubar', 'tablist', 'tabpanel', 'toolbar', 'tree',
      'grid', 'status', 'search', 'figure', 'label']);
    const NAMED_BY_CONTENT = new Set(['button', 'link', 'heading', 'tab', 'menuitem', 'menuitemcheckbox', 'menuitemradio',
      'option', 'treeitem', 'cell', 'columnheader', 'label', 'switch', 'checkbox', 'radio']);

    const styleOf = el => { try { return getComputedStyle(el); } catch { return null; } };
    const textOf = el => clean(el.innerText !== undefined ? el.innerText : el.textContent);
    const nameOf = (el, role) => {
      const label = clean(el.getAttribute('aria-label'));
      if (label) return label;
      const by = el.getAttribute('aria-labelledby');
      if (by) {
        const t = clean(by.split(/\s+/).map(id => el.getRootNode().getElementById?.(id)?.textContent || document.getElementById(id)?.textContent || '').join(' '));
        if (t) return t;
      }
      const tag = el.tagName.toUpperCase();
      if (tag === 'INPUT' || tag === 'TEXTAREA' || tag === 'SELECT') {
        const type = (el.getAttribute('type') || '').toLowerCase();
        if (tag === 'INPUT' && ['button', 'submit', 'reset'].includes(type)) return clean(el.value) || (type === 'submit' ? 'Submit' : type);
        if (tag === 'INPUT' && type === 'image') return clean(el.alt);
        if (tag === 'INPUT' && type === 'file') {
          const labels = el.labels ? clean([...el.labels].map(l => textOf(l)).join(' ')) : '';
          return labels || clean(el.getAttribute('title')) || (el.multiple ? 'Choose files' : 'Choose file');
        }
        const labels = el.labels ? [...el.labels].map(l => textOf(l)).join(' ') : '';
        if (clean(labels)) return clean(labels);
        return clean(el.getAttribute('placeholder')) || clean(el.getAttribute('title'));
      }
      if (tag === 'IMG') return clean(el.getAttribute('alt')) || clean(el.getAttribute('title'));
      if (tag === 'SVG') return clean(el.querySelector(':scope > title')?.textContent);
      if (tag === 'IFRAME') return clean(el.getAttribute('title')) || clean(el.getAttribute('name'));
      if (NAMED_BY_CONTENT.has(role)) {
        const t = textOf(el);
        if (t) return cut(t, 160);
        const img = el.querySelector('img[alt], svg[aria-label], [aria-label]');
        const alt = img && (clean(img.getAttribute('alt')) || clean(img.getAttribute('aria-label')));
        if (alt) return alt;
      }
      return clean(el.getAttribute('title'));
    };

    // The rendered tree: open shadow roots and slotted content, not the light DOM.
    const childrenOf = node => {
      if (node.shadowRoot) return [...node.shadowRoot.childNodes];
      if (node.tagName === 'SLOT') {
        const assigned = node.assignedNodes({ flatten: true });
        return assigned.length ? assigned : [...node.childNodes];
      }
      return [...node.childNodes];
    };

    const view = () => ({ w: innerWidth, h: innerHeight });
    const position = (el, factor) => {
      const r = el.getBoundingClientRect();
      if (r.width < 1 && r.height < 1) return ' (hidden)';
      if (!factor) return '';
      const { w, h } = view();
      if (r.bottom < 0 || r.right < 0 || r.top > h || r.left > w) return ' (offscreen)';
      const x = Math.round((Math.max(0, r.left) + Math.min(w, r.right)) / 2 * factor);
      const y = Math.round((Math.max(0, r.top) + Math.min(h, r.bottom)) / 2 * factor);
      return ` (${x},${y})`;
    };
    // Passwords (also shown ones), card numbers and one-time codes are never read out.
    const isSecret = el => el.type === 'password'
      || /(^|\s)(current-password|new-password|one-time-code|cc-number|cc-csc)(\s|$)/i.test(el.getAttribute('autocomplete') || '')
      || !['none', '', undefined].includes(styleOf(el)?.webkitTextSecurity);
    const states = (el, role) => {
      const out = [];
      const tag = el.tagName.toUpperCase();
      if (tag === 'INPUT' || tag === 'TEXTAREA') {
        const type = (el.getAttribute('type') || '').toLowerCase();
        if (type === 'checkbox' || type === 'radio') { if (el.checked) out.push('checked'); }
        else if (type === 'file') {
          out.push('file-input');
          if (el.files && el.files.length) out.push(`files=${quote([...el.files].map(f => f.name).join(', '))}`);
        } else if (!['button', 'submit', 'reset', 'image'].includes(type)) {
          out.push(isSecret(el) ? `value=${quote(el.value ? '••••' : '')}` : `value=${quote(cut(el.value || '', 120))}`);
          if (type && type !== 'text' && type !== 'search') out.push(`type=${type}`);
        }
        if (el.required) out.push('required');
      } else if (tag === 'SELECT') {
        const chosen = [...el.selectedOptions].map(o => clean(o.textContent)).join(', ');
        out.push(`value=${quote(cut(chosen, 80))}`);
      } else if (el.isContentEditable && role === 'textbox') {
        out.push(`value=${quote(cut(textOf(el), 120))}`);
      }
      const aria = (name, label = name) => { const v = el.getAttribute('aria-' + name); if (v === 'true') out.push(label); else if (v === 'false' && name === 'expanded') out.push('collapsed'); };
      aria('checked'); aria('pressed'); aria('selected'); aria('expanded');
      if (el.disabled || el.getAttribute('aria-disabled') === 'true') out.push('disabled');
      if (role === 'heading') out.push('level=' + (el.getAttribute('aria-level') || el.tagName.slice(1)));
      if (role === 'link') { const href = el.getAttribute('href'); if (href && !href.startsWith('javascript:')) out.push(`href=${quote(cut(href, 100))}`); }
      if (el === document.activeElement || (el.shadowRoot && el.shadowRoot.activeElement)) out.push('focused');
      return out.length ? ' ' + out.join(' ') : '';
    };

    // Clickable elements built from divs: the pointer cursor starts on them.
    const looksClickable = (el, style, parentStyle) => {
      if (el.hasAttribute('onclick') || el.getAttribute('draggable') === 'true') return true;
      const tabindex = el.getAttribute('tabindex');
      if (tabindex !== null && +tabindex >= 0 && el !== document.body) return true;
      return style && style.cursor === 'pointer' && (!parentStyle || parentStyle.cursor !== 'pointer');
    };

    const walk = (root, options, write) => {
      const visit = (node, depth, parentStyle, quiet) => {
        if (options.full()) return;
        if (node.nodeType === Node.TEXT_NODE) {
          if (!options.all || quiet) return;
          const t = clean(node.textContent);
          if (t) write(depth, `text ${quote(cut(t, 200))}`);
          return;
        }
        if (node.nodeType !== Node.ELEMENT_NODE && node.nodeType !== Node.DOCUMENT_FRAGMENT_NODE) return;
        if (node.nodeType === Node.DOCUMENT_FRAGMENT_NODE) { for (const c of childrenOf(node)) visit(c, depth, parentStyle, quiet); return; }
        const el = node;
        const tag = el.tagName.toUpperCase();
        if (SKIP.has(tag)) return;
        if (tag === 'INPUT' && (el.getAttribute('type') || '').toLowerCase() === 'hidden') return;
        if (el.getAttribute('aria-hidden') === 'true' || el.hidden) return;
        const style = styleOf(el);
        if (style && style.display === 'none') return;
        const shown = !style || (style.visibility !== 'hidden' && style.visibility !== 'collapse');
        const role = roleOf(el);
        const interactive = shown && (INTERACTIVE.has(role) || (el.isContentEditable && !el.parentElement?.isContentEditable)
          || looksClickable(el, style, parentStyle));
        const structural = shown && options.all && STRUCTURE.has(role);
        let childDepth = depth;
        let childQuiet = quiet;
        if (interactive || structural) {
          const effectiveRole = role || (el.isContentEditable ? 'textbox' : el.getAttribute('draggable') === 'true' ? 'draggable' : 'clickable');
          const name = nameOf(el, effectiveRole === 'clickable' || effectiveRole === 'draggable' ? 'button' : effectiveRole);
          if (!(effectiveRole === 'clickable' && !name && !el.querySelector('img, svg'))) {
            const line = `${effectiveRole}${name ? ' ' + quote(name) : ''} [${refOf(el)}]${states(el, effectiveRole)}${interactive || role === 'img' || role === 'heading' ? position(el, options.factor) : ''}`;
            write(depth, line);
            childDepth = depth + 1;
            if (name && (NAMED_BY_CONTENT.has(effectiveRole) || effectiveRole === 'clickable' || effectiveRole === 'draggable')) childQuiet = true;
          }
        }
        if (childDepth > options.depth) return;
        if (tag === 'SELECT' || tag === 'SVG' || tag === 'IFRAME') return;
        for (const c of childrenOf(el)) visit(c, childDepth, style, childQuiet);
      };
      visit(root, 0, null, false);
    };

    const render = (root, { all, depth, maxChars, factor }) => {
      const lines = [];
      let length = 0;
      let lastTextDepth = -1;
      const options = { all, depth, factor, full: () => length > maxChars };
      walk(root, options, (d, line) => {
        // Text right after text at the same depth joins it.
        if (line.startsWith('text ') && lastTextDepth === d && lines.length) {
          const previous = lines[lines.length - 1];
          if (previous.length < 400) {
            const merged = previous.slice(0, -1) + ' ' + line.slice(6);
            length += merged.length - previous.length;
            lines[lines.length - 1] = merged;
            return;
          }
        }
        lastTextDepth = line.startsWith('text ') ? d : -1;
        const text = '  '.repeat(d) + '- ' + line;
        lines.push(text);
        length += text.length + 1;
      });
      let out = lines.join('\n');
      if (length > maxChars) out = out.slice(0, maxChars) + '\n… (cut short: ask for less with filter "interactive", ref_id or depth)';
      return out || (all ? '(nothing readable on the page)' : '(nothing to click or type in on the page)');
    };

    const scrollState = () => {
      const se = document.scrollingElement || document.documentElement;
      return { y: Math.round(se.scrollTop), height: Math.round(se.scrollHeight), view: innerHeight, width: innerWidth };
    };

    const describe = el => {
      if (!el) return 'nothing';
      let target = el;
      for (let n = el; n && n !== document.body; n = n.parentElement || n.getRootNode()?.host) {
        const r = roleOf(n);
        if (INTERACTIVE.has(r)) { target = n; break; }
      }
      const role = roleOf(target) || target.tagName.toLowerCase();
      const name = nameOf(target, NAMED_BY_CONTENT.has(role) ? role : 'button') || cut(textOf(target), 60);
      return `${role}${name ? ' ' + quote(cut(name, 80)) : ''}`;
    };
    const deepElementAt = (x, y) => {
      let el = document.elementFromPoint(x, y);
      while (el && el.shadowRoot) {
        const inner = el.shadowRoot.elementFromPoint(x, y);
        if (!inner || inner === el) break;
        el = inner;
      }
      return el;
    };

    let hovered = null;
    const STOP = new Set(['the', 'a', 'an', 'to', 'of', 'for', 'in', 'on', 'at', 'and', 'or', 'with', 'that', 'this', 'element', 'please']);
    const HINTS = {
      button: ['button'], buttons: ['button'], btn: ['button'], link: ['link'], links: ['link'],
      field: ['textbox', 'searchbox', 'combobox'], box: ['textbox', 'searchbox', 'combobox', 'checkbox'], input: ['textbox', 'searchbox', 'combobox'],
      textbox: ['textbox'], bar: ['searchbox', 'textbox', 'combobox'], search: ['searchbox'], checkbox: ['checkbox'], check: ['checkbox'],
      dropdown: ['combobox', 'listbox'], select: ['combobox', 'listbox'], menu: ['menu', 'menuitem', 'combobox'], tab: ['tab'],
      image: ['img'], img: ['img'], picture: ['img'], icon: ['img', 'button'], heading: ['heading'], title: ['heading'],
      radio: ['radio'], toggle: ['switch', 'checkbox'], switch: ['switch'], slider: ['slider'],
      '버튼': ['button'], '링크': ['link'], '검색': ['searchbox'], '입력': ['textbox'], '체크': ['checkbox'], '메뉴': ['menu', 'menuitem'],
    };

    globalThis.__yuriAgent = {
      readPage(filter, refID, depth, maxChars, factor) {
        const root = refID ? byRef(refID) : document.body || document.documentElement;
        return render(root, { all: filter !== 'interactive', depth: depth || 30, maxChars: maxChars || 30000, factor });
      },

      find(query, factor) {
        const q = clean(query).toLowerCase();
        const words = q.split(/[^\p{L}\p{N}]+/u).filter(w => w && !STOP.has(w));
        const roles = new Set(words.flatMap(w => HINTS[w] || []));
        const candidates = [];
        const consider = (el, role, interactive) => {
          // Only actionable elements and headings are named by their content (a div's text
          // would be everything inside it); others match on their own text.
          const name = (interactive || NAMED_BY_CONTENT.has(role)
            ? nameOf(el, NAMED_BY_CONTENT.has(role) ? role : 'button')
            : clean(el.getAttribute('aria-label') || el.getAttribute('alt') || '')).toLowerCase();
          const extra = [el.getAttribute('placeholder'), el.getAttribute('title'), el.getAttribute('aria-label'), el.getAttribute('name'),
            el.id, el.getAttribute('data-testid'), el.value && typeof el.value === 'string' && !isSecret(el) ? el.value : ''].filter(Boolean).join(' ').toLowerCase();
          const own = interactive ? '' : [...el.childNodes].filter(n => n.nodeType === 3).map(n => n.textContent).join(' ').replace(/\s+/g, ' ').trim().toLowerCase();
          let score = 0;
          if (q && name === q) score += 8; else if (q && name.includes(q)) score += 5;
          if (q && own && own.includes(q)) score += 4;
          for (const w of words) {
            if (HINTS[w] && !name.includes(w)) continue;
            if (name.includes(w)) score += 3;
            else if (extra.includes(w)) score += 2;
            else if (own.includes(w)) score += 2;
            else if (name.length >= 2 && w.includes(name)) score += 2;
          }
          const onlyRoles = words.length > 0 && words.every(w => HINTS[w]);
          if (!score && !(onlyRoles && roles.has(role))) return;
          if (roles.has(role)) score += 2;
          if (interactive) score += 1;
          candidates.push({ el, role, score });
        };
        const visit = node => {
          if (node.nodeType === Node.DOCUMENT_FRAGMENT_NODE) { for (const c of childrenOf(node)) visit(c); return; }
          if (node.nodeType !== Node.ELEMENT_NODE) return;
          const el = node;
          if (SKIP.has(el.tagName.toUpperCase()) || el.getAttribute('aria-hidden') === 'true') return;
          const style = styleOf(el);
          if (style && style.display === 'none') return;
          const role = roleOf(el) || (el.isContentEditable ? 'textbox' : el.getAttribute('draggable') === 'true' ? 'draggable' : null);
          const interactive = INTERACTIVE.has(role) || (el.isContentEditable && !el.parentElement?.isContentEditable)
            || looksClickable(el, style, el.parentElement && styleOf(el.parentElement));
          // A label with a field: the field itself is the match (it's named by the label).
          const isFieldLabel = el.tagName.toUpperCase() === 'LABEL' && el.control;
          if (style?.visibility !== 'hidden' && !isFieldLabel) consider(el, role || (interactive ? 'clickable' : el.tagName.toLowerCase()), interactive);
          for (const c of childrenOf(el)) visit(c);
        };
        visit(document.body || document.documentElement);
        candidates.sort((a, b) => b.score - a.score);
        // Far weaker matches than the best one are noise.
        const best = candidates.length ? candidates[0].score : 0;
        candidates.splice(0, candidates.length, ...candidates.filter(c => c.score * 3 >= best));
        // An element and its own label text both match: keep the outer, actionable one.
        const picked = [];
        for (const c of candidates) {
          if (picked.length >= 15) break;
          if (picked.some(p => p.el.contains(c.el) && p.score >= c.score)) continue;
          picked.push(c);
        }
        if (!picked.length) return `Nothing on the page matches ${quote(query)}. Try other words, or read_page.`;
        return picked.map(({ el, role }) => {
          const name = nameOf(el, NAMED_BY_CONTENT.has(role) ? role : 'button') || cut(textOf(el), 100);
          return `- ${role}${name ? ' ' + quote(cut(name, 120)) : ''} [${refOf(el)}]${states(el, role)}${position(el, factor)}`;
        }).join('\n');
      },

      pageText(maxChars) {
        const main = document.querySelector('main, [role=main], article');
        const mainText = main ? main.innerText.trim() : '';
        const useMain = mainText.length > 400;
        let text = (useMain ? mainText : (document.body?.innerText || '')).replace(/\n{3,}/g, '\n\n').trim();
        let note = useMain ? '\n\n(This is the page\'s main content; menus and sidebars are left out. read_page shows everything.)' : '';
        if (text.length > maxChars) { text = text.slice(0, maxChars); note = `\n\n… (cut short at ${maxChars} characters)` + note; }
        return text + note;
      },

      // Where to click an element: scrolled into view first if it isn't.
      pointOf(refID) {
        const el = byRef(refID);
        let r = el.getBoundingClientRect();
        if (r.top < 0 || r.left < 0 || r.bottom > innerHeight || r.right > innerWidth) {
          el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
          r = el.getBoundingClientRect();
        }
        if (r.width < 1 && r.height < 1) throw new Error(`${refID} has no size on the page (hidden). Use a visible element.`);
        const x = Math.max(0, r.left) + (Math.min(innerWidth, r.right) - Math.max(0, r.left)) / 2;
        const y = Math.max(0, r.top) + (Math.min(innerHeight, r.bottom) - Math.max(0, r.top)) / 2;
        const top = deepElementAt(x, y);
        const covered = top && top !== el && !el.contains(top) && !top.contains(el) ? describe(top) : null;
        return { x, y, width: innerWidth, covered, what: describe(el) };
      },

      describeAt(x, y) { return describe(deepElementAt(x, y)); },

      scrollTo(refID) {
        const el = byRef(refID);
        el.scrollIntoView({ block: 'center', inline: 'center', behavior: 'instant' });
        return describe(el);
      },

      scrollState,

      // JavaScript hover for pages in a background window (WebKit doesn't follow the pointer there).
      hover(x, y) {
        const el = deepElementAt(x, y);
        if (!el) return 'nothing';
        const init = { bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, view: window };
        const chain = n => { const out = []; for (; n; n = n.parentElement || n.getRootNode()?.host) out.push(n); return out; };
        if (hovered && hovered !== el && hovered.isConnected) {
          const keep = new Set(chain(el));
          hovered.dispatchEvent(new PointerEvent('pointerout', init));
          hovered.dispatchEvent(new MouseEvent('mouseout', init));
          for (const n of chain(hovered)) if (!keep.has(n)) {
            n.dispatchEvent(new PointerEvent('pointerleave', { ...init, bubbles: false }));
            n.dispatchEvent(new MouseEvent('mouseleave', { ...init, bubbles: false }));
          }
        }
        if (hovered !== el) {
          const old = new Set(hovered && hovered.isConnected ? chain(hovered) : []);
          el.dispatchEvent(new PointerEvent('pointerover', init));
          el.dispatchEvent(new MouseEvent('mouseover', init));
          for (const n of chain(el).reverse()) if (!old.has(n)) {
            n.dispatchEvent(new PointerEvent('pointerenter', { ...init, bubbles: false }));
            n.dispatchEvent(new MouseEvent('mouseenter', { ...init, bubbles: false }));
          }
        }
        el.dispatchEvent(new PointerEvent('pointermove', init));
        el.dispatchEvent(new MouseEvent('mousemove', init));
        hovered = el;
        return describe(el);
      },

      // HTML drag and drop starts a system drag session, which follows the real pointer; for
      // draggable things the drag is played as page events instead.
      isDraggable(x, y) {
        const el = deepElementAt(x, y);
        if (!el) return false;
        const marked = el.closest('[draggable]');
        if (marked) return marked.getAttribute('draggable') === 'true';
        return !!el.closest('a[href], img');
      },

      dragAndDrop(x0, y0, x1, y1) {
        const source = deepElementAt(x0, y0);
        if (!source) return 'nothing to drag';
        const data = new DataTransfer();
        const init = (x, y) => ({ bubbles: true, cancelable: true, composed: true, clientX: x, clientY: y, dataTransfer: data });
        source.dispatchEvent(new DragEvent('dragstart', init(x0, y0)));
        let over = null;
        for (let i = 1; i <= 6; i++) {
          const x = x0 + (x1 - x0) * i / 6, y = y0 + (y1 - y0) * i / 6;
          const target = deepElementAt(x, y);
          if (target && target !== over) {
            over?.dispatchEvent(new DragEvent('dragleave', init(x, y)));
            target.dispatchEvent(new DragEvent('dragenter', init(x, y)));
            over = target;
          }
          over?.dispatchEvent(new DragEvent('dragover', init(x, y)));
        }
        over?.dispatchEvent(new DragEvent('drop', init(x1, y1)));
        source.dispatchEvent(new DragEvent('dragend', init(x1, y1)));
        return `${describe(source)} onto ${describe(over)}`;
      },

      focusInfo() {
        let el = document.activeElement;
        while (el && el.shadowRoot && el.shadowRoot.activeElement) el = el.shadowRoot.activeElement;
        if (!el || el === document.body || el === document.documentElement) return null;
        const tag = el.tagName.toUpperCase();
        const editable = tag === 'TEXTAREA' || tag === 'IFRAME' || el.isContentEditable
          || (tag === 'INPUT' && !['button', 'submit', 'reset', 'checkbox', 'radio', 'file', 'image', 'range', 'color'].includes((el.type || '').toLowerCase()));
        return { editable, what: describe(el) };
      },

      setValue(refID, value) {
        let el = byRef(refID);
        if (el.tagName.toUpperCase() === 'LABEL' && el.control) el = el.control;
        const tag = el.tagName.toUpperCase();
        const fire = type => el.dispatchEvent(new Event(type, { bubbles: true }));
        const text = String(value);
        if (tag === 'SELECT') {
          const v = text.toLowerCase();
          const options = [...el.options];
          const option = options.find(o => o.value.toLowerCase() === v) || options.find(o => clean(o.textContent).toLowerCase() === v)
            || options.find(o => clean(o.textContent).toLowerCase().includes(v));
          if (!option) throw new Error(`No option ${quote(text)}. Options: ${options.slice(0, 40).map(o => clean(o.textContent)).join(' | ')}`);
          el.focus();
          el.value = option.value;
          option.selected = true;
          fire('input'); fire('change');
          return `Selected ${quote(clean(option.textContent))} in ${describe(el)}`;
        }
        const type = (el.getAttribute('type') || '').toLowerCase();
        const role = roleOf(el);
        if (type === 'checkbox' || type === 'radio' || role === 'checkbox' || role === 'switch' || role === 'radio') {
          const want = value === true || /^(true|1|yes|on|checked)$/i.test(text);
          const isOn = tag === 'INPUT' ? el.checked : el.getAttribute('aria-checked') === 'true';
          if (isOn !== want) el.click();
          return `${describe(el)} is ${want ? 'checked' : 'unchecked'}`;
        }
        if (tag === 'INPUT' || tag === 'TEXTAREA') {
          el.focus();
          // The element's own setter, under any the page added (React tracks values that way).
          const prototype = tag === 'TEXTAREA' ? HTMLTextAreaElement.prototype : HTMLInputElement.prototype;
          Object.getOwnPropertyDescriptor(prototype, 'value').set.call(el, text);
          el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertReplacementText', data: text }));
          fire('change');
          return `Set ${describe(el)} to ${quote(cut(isSecret(el) ? '••••' : text, 80))}`;
        }
        if (el.isContentEditable) {
          el.focus();
          el.textContent = text;
          el.dispatchEvent(new InputEvent('input', { bubbles: true, inputType: 'insertReplacementText', data: text }));
          return `Set ${describe(el)}`;
        }
        throw new Error(`${refID} is ${describe(el)}, not a form field. Use computer to click or type instead.`);
      },
    };
    }
    """#
}
