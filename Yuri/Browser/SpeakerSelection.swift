import WebKit

/// Choosing the speaker for Web Audio (AudioContext.setSinkId), as in Chrome.
///
/// WebKit can send an <audio> element to any speaker (HTMLMediaElement.setSinkId) but has no
/// setSinkId on AudioContext. Google Meet looks for the AudioContext one and, without it,
/// offers only "System Default Speaker Device" (it does the same in Firefox). This adds it:
/// while a context plays to a chosen speaker, everything that was connected to its
/// destination goes to a stream instead, played by an <audio> element on that speaker.
/// The default speaker plays straight to the destination again.
///
/// Microphones get a "default" entry first, as in Chrome, which Meet shows as "System
/// default". WebKit lists the system's default microphone first but has no such entry;
/// asking for "default" asks for no microphone in particular, which WebKit takes as that one.
///
/// Only on Google Meet: the changed audio functions are something bot checks look at, and no
/// other site has needed it.
enum SpeakerSelection {
    static var userScript: WKUserScript {
        WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    /// Speakers chosen without a click, as in Chrome. WebKit refused setSinkId outside a click
    /// ("A user gesture is required"); Meet sets the speaker it remembered as a call starts,
    /// and, refused, showed no speaker list at all. WebKit only lists speakers to a page that
    /// was given the microphone. (An internal WebKit setting, not public API.)
    static func allowChoosingWithoutClick(_ preferences: WKPreferences) {
        let list = (WKPreferences.self as AnyObject).perform(NSSelectorFromString("_internalDebugFeatures"))?
            .takeUnretainedValue() as? [AnyObject]
        guard let feature = list?.first(where: { ($0.value(forKey: "key") as? String) == "SpeakerSelectionRequiresUserGesture" })
        else { return }
        let selector = NSSelectorFromString("_setEnabled:forFeature:")
        guard preferences.responds(to: selector) else { return }
        typealias SetEnabled = @convention(c) (AnyObject, Selector, Bool, AnyObject) -> Void
        unsafeBitCast(preferences.method(for: selector), to: SetEnabled.self)(preferences, selector, false, feature)
    }

    static let source = """
    (() => {
      if (location.hostname !== 'meet.google.com') return;
    \(NativeLook.prelude)
      const apply = Reflect.apply;
      const media = window.MediaDevices && MediaDevices.prototype;
      if (media && media.enumerateDevices && media.getUserMedia) {
        const enumerate = media.enumerateDevices, getUserMedia = media.getUserMedia;
        const isDefault = (value) => value === 'default' || (Array.isArray(value) && value.includes('default')) ||
          (!!value && typeof value === 'object' && !Array.isArray(value) && (isDefault(value.exact) || isDefault(value.ideal)));
        const devices = {
          async enumerateDevices() {
            const list = await apply(enumerate, this, []);
            const index = list.findIndex((d) => d.kind === 'audioinput');
            // Only once the microphones are named (the page was given one), like Chrome.
            if (index < 0 || !list[index].label || list.some((d) => d.kind === 'audioinput' && d.deviceId === 'default')) return list;
            const first = list[index];
            const values = { deviceId: 'default', kind: 'audioinput', label: 'Default - ' + first.label, groupId: first.groupId };
            const entry = Object.create(Object.getPrototypeOf(first));
            for (const [key, value] of Object.entries(values)) Object.defineProperty(entry, key, { value, enumerable: true });
            Object.defineProperty(entry, 'toJSON', { value: () => Object.assign({}, values) });
            if (typeof first.getCapabilities === 'function') Object.defineProperty(entry, 'getCapabilities', { value: () => first.getCapabilities() });
            return [...list.slice(0, index), entry, ...list.slice(index)];
          },
          getUserMedia(constraints) {
            const audio = constraints && typeof constraints === 'object' ? constraints.audio : undefined;
            if (audio && typeof audio === 'object' && isDefault(audio.deviceId)) {
              const rest = Object.assign({}, audio);
              delete rest.deviceId;
              constraints = Object.assign({}, constraints, { audio: Object.keys(rest).length ? rest : true });
            }
            return apply(getUserMedia, this, [constraints]);
          },
        };
        for (const name of ['enumerateDevices', 'getUserMedia']) {
          Object.defineProperty(media, name, { value: yuriNative(devices[name], 0), writable: true, enumerable: true, configurable: true });
        }
      }
      const Context = window.AudioContext;
      if (!Context || 'setSinkId' in Context.prototype || !('setSinkId' in HTMLMediaElement.prototype)) return;
      const connect = AudioNode.prototype.connect, disconnect = AudioNode.prototype.disconnect;
      const routes = new WeakMap();
      const route = (context) => {
        let r = routes.get(context);
        if (!r) { r = { sinkId: '', mode: 'default', links: new Map(), out: null, audio: null, handler: null }; routes.set(context, r); }
        return r;
      };
      // Where sound sent to the context's destination really goes now.
      const current = (r, context) => r.mode === 'device' ? r.out : (r.mode === 'none' ? null : context.destination);
      const isSpeakers = (node) => node instanceof AudioDestinationNode && node.context instanceof Context;

      const replaced = {
        connect(destination, output, input) {
        if (!isSpeakers(destination)) return connect.apply(this, arguments);
        const r = route(destination.context);
        const args = [output ?? 0, input ?? 0];
        const where = current(r, destination.context);
        if (where) connect.call(this, where, ...args);
        let list = r.links.get(this);
        if (!list) r.links.set(this, list = []);
        if (!list.some(a => a[0] === args[0] && a[1] === args[1])) list.push(args);
        return destination;
        },

        disconnect(...args) {
        const r = this.context instanceof Context ? routes.get(this.context) : undefined;
        const list = r && r.links.get(this);
        if (!list) return disconnect.apply(this, args);
        if (args.length === 0) { r.links.delete(this); return disconnect.call(this); }
        if (typeof args[0] === 'number') {
          const left = list.filter(a => a[0] !== args[0]);
          left.length ? r.links.set(this, left) : r.links.delete(this);
          return disconnect.apply(this, args);
        }
        if (!isSpeakers(args[0])) return disconnect.apply(this, args);
        const [, output, input] = args;
        const left = list.filter(a => !((output === undefined || a[0] === output) && (input === undefined || a[1] === input)));
        left.length ? r.links.set(this, left) : r.links.delete(this);
        const where = current(r, this.context);
        if (where) { try { disconnect.call(this, where, ...args.slice(1)); } catch (e) {} }
        },

        async setSinkId(sinkId) {
        const r = route(this);
        const none = !!sinkId && typeof sinkId === 'object' && sinkId.type === 'none';
        const id = none ? '' : String(sinkId ?? '');
        const mode = none ? 'none' : (id === '' || id === 'default' ? 'default' : 'device');
        if (mode === 'device') {
          if (!r.audio) r.audio = new Audio();
          await r.audio.setSinkId(id);
          if (!r.out) { r.out = this.createMediaStreamDestination(); r.audio.srcObject = r.out.stream; }
        }
        const before = current(r, this);
        r.mode = mode;
        const after = current(r, this);
        if (before !== after) {
          for (const [node, list] of r.links) for (const args of list) {
            if (before) { try { disconnect.call(node, before, ...args); } catch (e) {} }
            if (after) { try { connect.call(node, after, ...args); } catch (e) {} }
          }
        }
        if (r.audio) { if (mode === 'device') r.audio.play().catch(() => {}); else r.audio.pause(); }
        r.sinkId = none ? { type: 'none' } : (mode === 'default' ? '' : id);
        this.dispatchEvent(new Event('sinkchange'));
        },

        get sinkId() { return routes.get(this)?.sinkId ?? ''; },
        get onsinkchange() { return routes.get(this)?.handler ?? null; },
        set onsinkchange(handler) {
          const r = route(this);
          if (r.handler) this.removeEventListener('sinkchange', r.handler);
          r.handler = typeof handler === 'function' ? handler : null;
          if (r.handler) this.addEventListener('sinkchange', r.handler);
        },
      };
      const own = (name) => Object.getOwnPropertyDescriptor(replaced, name);
      AudioNode.prototype.connect = yuriNative(replaced.connect, 1);
      AudioNode.prototype.disconnect = yuriNative(replaced.disconnect, 0);
      Object.defineProperty(Context.prototype, 'setSinkId', { configurable: true, writable: true, enumerable: true, value: yuriNative(replaced.setSinkId, 1) });
      Object.defineProperty(Context.prototype, 'sinkId', { configurable: true, enumerable: true, get: yuriNative(own('sinkId').get, 0) });
      Object.defineProperty(Context.prototype, 'onsinkchange', { configurable: true, enumerable: true,
        get: yuriNative(own('onsinkchange').get, 0), set: yuriNative(own('onsinkchange').set, 1) });

      // new AudioContext({ sinkId }) as well.
      window.AudioContext = yuriNative(new Proxy(Context, { construct(target, args, newTarget) {
        const options = args[0];
        let sinkId;
        if (options && typeof options === 'object' && 'sinkId' in options) {
          sinkId = options.sinkId;
          args = [Object.assign({}, options)];
          delete args[0].sinkId;
        }
        const context = Reflect.construct(target, args, newTarget);
        if (sinkId !== undefined) context.setSinkId(sinkId).catch(() => {});
        return context;
      } }));
    })();
    """
}
