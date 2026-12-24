/// The start of every script Yuri runs in the page's own world (where the page can see what
/// it changes).
///
/// Bot checks (Cloudflare's "verify you are human") look for browsers whose built-in
/// functions were replaced by scripts: a replaced function prints its source instead of
/// "[native code]", has the wrong length, or sits on the object instead of its prototype.
/// Yuri's own additions (passkeys, screen sharing, website languages, speaker choice) looked
/// exactly like that, and the check kept failing. `yuriNative(fn, length)` makes a
/// replacement read like WebKit's own function. The check's own frame
/// (challenges.cloudflare.com) gets none of Yuri's scripts.
///
/// Each script carries its own copy inside its own closure, so the page sees no shared state;
/// the copies chain through Function.prototype.toString.
enum NativeLook {
    /// Goes first inside a script's `(() => { … })()`: it may return from it.
    static let prelude = """
      if (location.hostname === 'challenges.cloudflare.com') return;
      const yuriNative = (() => {
        const masked = new WeakMap();
        const previous = Function.prototype.toString;
        const apply = Reflect.apply;
        const replacement = { toString() {
          const name = masked.get(this);
          if (name !== undefined) return 'function ' + name + '() {\\n    [native code]\\n}';
          return apply(previous, this, arguments);
        } }.toString;
        masked.set(replacement, 'toString');
        Object.defineProperty(Function.prototype, 'toString', { value: replacement, writable: true, configurable: true, enumerable: false });
        return (fn, length) => {
          // WebKit prints a getter as "function languages()", though its name is "get languages".
          masked.set(fn, String(fn.name).replace(/^[gs]et /, ''));
          if (length !== undefined) Object.defineProperty(fn, 'length', { value: length, configurable: true });
          return fn;
        };
      })();
    """
}
