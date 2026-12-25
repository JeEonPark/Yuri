import WebKit

/// Watches for passwords being filled in (see SignInGuard). Runs in every frame, in a content
/// world of its own: the page and extensions can't see it, change it or send its messages. It
/// says nothing until a password, card or code field is involved, and never sends a value.
@MainActor
enum SignInScript {
    static let handlerName = "yuriSignIn"

    /// Sees into closed shadow roots, where some sign-in forms are. (Not public API:
    /// `_WKContentWorldConfiguration`. Without it, a password in one is noticed only as it is
    /// typed, by SignInGuard's own check, and Claude then waits for a new page or Resume.)
    static let world: WKContentWorld = {
        let name = "YuriSignIn"
        let make = NSSelectorFromString("_worldWithConfiguration:")
        let type: AnyObject = WKContentWorld.self
        guard let configurationType = NSClassFromString("_WKContentWorldConfiguration") as? NSObject.Type,
              configurationType.instancesRespond(to: NSSelectorFromString("setAllowAccessToClosedShadowRoots:")),
              type.responds(to: make) else { return .world(name: name) }
        let configuration = configurationType.init()
        configuration.setValue(name, forKey: "name")
        configuration.setValue(true, forKey: "allowAccessToClosedShadowRoots")
        return type.perform(make, with: configuration)?.takeUnretainedValue() as? WKContentWorld ?? .world(name: name)
    }()

    static let userScript = WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: world)

    static let source = #"""
    if (!globalThis.__yuriSignIn) globalThis.__yuriSignIn = (() => {
      const id = Math.random().toString(36).slice(2) + Math.random().toString(36).slice(2);
      const passwords = new WeakSet();   // was type=password once ("Show password" makes it text)
      const touched = new WeakSet();     // edited since the page came, by anyone
      const excused = new WeakMap();     // field → value the user let Claude go on with
      const typed = new Map();           // what password fields held: a field swapped in for one is known by it
      const replaced = new Set();        // the same, before an untrusted event said it changed
      let excusedFocus = null, userFocus = null, lastGesture = -1e9, tainted = false;

      const TEXTUAL = new Set(['text', 'password', 'tel', 'number', 'email', 'search', 'url']);
      const hintsOf = el => (el.getAttribute('autocomplete') || '').toLowerCase().split(/\s+/);
      const kindOf = el => {
        if (!el || el.nodeType !== 1) return null;
        const isInput = el.localName === 'input';
        if (!isInput && el.localName !== 'textarea') return null;
        if (isInput && !TEXTUAL.has(el.type)) return null;
        const hints = hintsOf(el);
        if (hints.some(h => h === 'cc-number' || h === 'cc-csc' || h === 'one-time-code')) return 'code';
        if (el.type === 'password') { passwords.add(el); return 'password'; }
        if (passwords.has(el) || hints.includes('current-password')) return 'password';
        // new-password is also put on ordinary fields, to keep browsers from filling them.
        if (hints.includes('new-password') && /pass|pwd|비밀번호|パスワード|密码/i.test([el.name, el.id, el.placeholder, el.getAttribute('aria-label')].join(' '))) return 'password';
        if (el.value && [...typed.values(), ...replaced].includes(el.value)) return 'password';
        const security = (el.ownerDocument.defaultView || window).getComputedStyle(el).webkitTextSecurity;
        return security && security !== 'none' ? 'password' : null;
      };
      const isShown = el => {
        const box = el.getBoundingClientRect();
        return box.width > 1 && box.height > 1 && (!el.checkVisibility || el.checkVisibility({ opacityProperty: true, visibilityProperty: true }));
      };
      const documentIn = frame => { try { return frame.contentDocument; } catch { return null; } };
      const agentIn = frame => { try { return frame.contentWindow.__yuriSignIn; } catch { return null; } };

      // Every field in the document, its shadow roots, and frames it can reach.
      const walk = (root, field, agent) => {
        for (const el of root.querySelectorAll('*')) {
          if (el.shadowRoot) walk(el.shadowRoot, field, agent);
          const name = el.localName;
          if (name === 'input' || name === 'textarea') field(el);
          else if (agent && (name === 'iframe' || name === 'frame')) {
            const other = agentIn(el);
            const inside = other ? null : documentIn(el);
            if (other) agent(other); else if (inside) walk(inside, field, agent);
          }
        }
      };
      const activeField = () => {
        let el = document.activeElement;
        while (el) {
          const inner = el.shadowRoot ? el.shadowRoot.activeElement
            : (el.localName === 'iframe' || el.localName === 'frame') ? documentIn(el)?.activeElement : null;
          if (!inner) break;
          el = inner;
        }
        return el;
      };
      // The user name right before a password field: signing in starts there.
      const isLoginField = el => {
        if (el?.localName !== 'input' || !['text', 'email', 'tel'].includes(el.type) || kindOf(el)) return false;
        if (hintsOf(el).includes('username')) return true;
        const fields = [...(el.form ? el.form.elements : el.getRootNode().querySelectorAll('input'))]
          .filter(f => f.localName === 'input' && TEXTUAL.has(f.type));
        const next = fields[fields.indexOf(el) + 1];
        return !!next && next.type === 'password' && isShown(next);
      };

      // field: a protected field has focus; focus: its kind, unless Resume was pressed there.
      // hot: a password is filled in; code: a card number or code is; cold: a password is there,
      // but out of sight or put there by the site; empty: a password field is on show, empty.
      const snapshot = () => {
        const s = { doc: id, ready: document.readyState !== 'loading', hidden: document.hidden, tainted,
                    focus: '', field: false, byUser: false, login: false, hot: false, code: false, cold: false, empty: false, reach: true };
        try { s.reach = !!top.document; } catch { s.reach = false; }
        const active = activeField();
        s.field = !!kindOf(active);
        if (active && active !== excusedFocus) {
          s.focus = kindOf(active) || '';
          s.byUser = !!s.focus && active === userFocus;
          s.login = !s.focus && active === userFocus && isLoginField(active);
        }
        walk(document, el => {
          const kind = kindOf(el);
          if (!kind) return;
          const value = el.value;
          if (!value) { if (kind === 'password' && isShown(el)) s.empty = true; return; }
          if (excused.get(el) === value) return;
          const fromSite = !touched.has(el) && value === el.getAttribute('value');
          if (kind === 'code') { if (!fromSite && isShown(el)) s.code = true; return; }
          // A site's own stand-in for a saved password.
          if (!touched.has(el) && /^[*•●∙·]+$/.test(value)) return;
          const shown = isShown(el) || el === active;
          if (shown && (!fromSite || el.type !== 'password')) s.hot = true; else s.cold = true;
        }, other => {
          const inner = other.snapshot();
          for (const key of ['hot', 'code', 'cold', 'empty']) s[key] ||= inner[key];
        });
        return s;
      };
      const isHeld = s => s.hot || s.code || (s.focus === 'password' && s.byUser);

      const post = () => webkit.messageHandlers.yuriSignIn.postMessage(snapshot());
      const seen = new WeakSet();
      const roots = new WeakSet();
      // Untrusted events count: password managers fill fields with them. But the page can make
      // them up as well, so they never end a pause or keep one from starting.
      const onEvent = event => {
        if (seen.has(event)) return;
        seen.add(event);
        const path = event.composedPath();
        // Focus moving inside a shadow root isn't told outside it.
        for (const node of path) if (node.nodeType === 11 && !roots.has(node)) { roots.add(node); listen(node); }
        const el = path[0];
        const type = event.type;
        if (type === 'pointerdown' || type === 'keydown') {
          if (!event.isTrusted) return;
          lastGesture = performance.now();
          if (type === 'keydown' && el !== userFocus && kindOf(el)) { userFocus = el; excusedFocus = null; post(); }
          return;
        }
        if (type === 'focusout') {
          if (el === excusedFocus) excusedFocus = null;
          if (el === userFocus && event.isTrusted) userFocus = null;
          if (kindOf(el) || isLoginField(el)) setTimeout(post, 0);
          return;
        }
        const kind = kindOf(el);
        if (type === 'focusin') {
          const isRecent = performance.now() - lastGesture < 800;
          if (event.isTrusted) userFocus = isRecent ? el : null;
          else if (isRecent && el === activeField()) userFocus = el;
          if (kind || (userFocus && isLoginField(el))) post();
          return;
        }
        if (!kind) return;
        touched.add(el);
        excusedFocus = null;
        if (!event.isTrusted && typed.has(el) && typed.get(el) !== el.value) replaced.add(typed.get(el));
        if (kind === 'password' && el.value.length >= 4) typed.set(el, el.value); else typed.delete(el);
        post();
      };
      const listen = target => {
        for (const type of ['pointerdown', 'keydown', 'focusin', 'focusout', 'input', 'change']) target.addEventListener(type, onEvent, true);
      };
      listen(window);
      document.addEventListener('visibilitychange', () => { if (kindOf(activeField())) post(); });
      // Back on a page left with the focus in the field: nobody is typing there now.
      addEventListener('pagehide', event => { if (event.isTrusted) { userFocus = null; lastGesture = -1e9; } });
      addEventListener('pageshow', event => { if (event.persisted) post(); });

      const fieldsToKeep = () => {
        const counts = {};
        const list = [];
        const add = el => {
          if (el.type === 'hidden' || el.type === 'file') return;
          const name = [el.localName, el.type, el.id, el.name].join('|');
          counts[name] = (counts[name] || 0) + 1;
          list.push({ el, key: name + '|' + counts[name] });
        };
        walk(document, add);
        for (const el of document.querySelectorAll('select')) add(el);
        return list;
      };

      return {
        snapshot,
        // Before Claude's script: `gate` is the event the script asks with as it starts, answered
        // in the same moment, so nothing can be filled in between the check and the script.
        arm() {
          const s = snapshot();
          if (isHeld(s) || s.cold) return s;
          s.gate = 'yuri' + Math.random().toString(36).slice(2);
          document.addEventListener(s.gate, event => {
            const now = snapshot();
            if (isHeld(now) || now.cold) return;
            tainted = true;
            event.preventDefault();
          }, { once: true });
          return s;
        },
        // Resume: what is filled in now no longer holds Claude (until it changes).
        excuse(codesOnly) {
          walk(document, el => {
            const kind = kindOf(el);
            if (kind && (!codesOnly || kind === 'code')) excused.set(el, el.value);
          }, other => other.excuse(codesOnly));
          if (!codesOnly) { excusedFocus = activeField(); userFocus = null; typed.clear(); replaced.clear(); }
          return snapshot();
        },
        // The other fields, to fill in again after a reload.
        save() {
          const active = activeField();
          let focus = null;
          const values = [];
          for (const { el, key } of fieldsToKeep()) {
            if (el === active) focus = key;
            if (kindOf(el)) continue;
            if (el.type === 'checkbox' || el.type === 'radio') {
              if (el.checked !== el.defaultChecked) values.push({ key, checked: el.checked });
            } else if (el.localName === 'select' ? true : el.value !== el.defaultValue || el.value) values.push({ key, value: el.value });
          }
          return JSON.stringify({ focus, values });
        },
        // Returns whether everything is back, the focus too.
        restore(text) {
          const saved = JSON.parse(text);
          const fields = new Map(fieldsToKeep().map(f => [f.key, f.el]));
          let done = true;
          for (const { key, value, checked } of saved.values) {
            const el = fields.get(key);
            if (!el) { done = false; continue; }
            if (checked !== undefined) { if (el.checked !== checked) el.click(); continue; }
            if (el.value === value) continue;
            el.value = value;
            el.dispatchEvent(new InputEvent('input', { bubbles: true, composed: true, inputType: 'insertReplacementText', data: value }));
            el.dispatchEvent(new Event('change', { bubbles: true }));
          }
          const focus = saved.focus && fields.get(saved.focus);
          if (!focus || !done) return false;
          focus.focus();
          userFocus = focus;
          return true;
        },
      };
    })();
    """#
}
