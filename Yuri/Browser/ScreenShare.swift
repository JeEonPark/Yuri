import Foundation
import WebKit
import os

/// Screen sharing (getDisplayMedia, e.g. presenting in Google Meet) at the screen's own
/// resolution.
///
/// When a page asks to share the screen without saying how big, WebKit captures at 1920×1080.
/// A large or high-resolution display (a 6K monitor is 6720×3780 pixels) is then shrunk to less
/// than a third on each side, and the people watching see blurry text. Chrome captures at the
/// display's size. This asks for the display's full size when the page leaves it open, and
/// marks the video as detail (text) so the encoder keeps sharpness over motion.
///
/// A page that only sets limits (Google Meet asks for "at most 2056×1329") got WebKit's small
/// default, 640 wide: blurry. Once the screen is picked, its real size is known (the track's
/// capabilities), so the capture is asked for the largest size within the page's limits, now and
/// whenever the page changes its constraints later.
///
/// Google Meet asks WebKit browsers for less than Chrome (at most 2056 wide at 5 frames a
/// second, as it does Safari and Firefox), so its limits are lifted there: the screen's full
/// size at up to 30 frames a second, as Meet gets from Chrome.
///
/// What the capture really got is written to the log (category "screen-share"), to check it.
enum ScreenShare {
    static let handlerName = "yuriScreenShare"
    static let log = Logger(subsystem: "app.yuri.Yuri", category: "screen-share")

    static var userScript: WKUserScript {
        let source = """
        (() => {
        \(NativeLook.prelude)
          const proto = window.MediaDevices && MediaDevices.prototype;
          const original = proto && proto.getDisplayMedia;
          if (!original) return;
          const apply = Reflect.apply;
          const report = (message) => {
            try { window.webkit.messageHandlers.\(handlerName).postMessage(message); } catch (e) {}
          };
          const trackProto = window.MediaStreamTrack && MediaStreamTrack.prototype;
          const originalApply = trackProto && trackProto.applyConstraints;
          const displayTracks = new WeakSet();
          // Meet's limits for WebKit are lower than what it asks of Chrome: lifted (see above).
          const liftsLimits = location.hostname === 'meet.google.com';
          const lifted = (video) => {
            if (!liftsLimits || !video || typeof video !== 'object') return video;
            const next = Object.assign({}, video);
            for (const key of ['width', 'height']) {
              if (next[key] && typeof next[key] === 'object') {
                next[key] = Object.assign({}, next[key]);
                delete next[key].max;
                if (!Object.keys(next[key]).length) delete next[key];
              } else if (typeof next[key] === 'number') delete next[key];
            }
            const rate = typeof next.frameRate === 'number' ? next.frameRate
              : (next.frameRate && typeof next.frameRate === 'object') ? (next.frameRate.max || next.frameRate.ideal || 0) : 0;
            if (rate < 30) next.frameRate = { ideal: 30, max: 30 };
            return next;
          };
          const limit = (c) => (typeof c === 'number') ? c
            : (c && typeof c === 'object') ? (typeof c.exact === 'number' ? c.exact : typeof c.max === 'number' ? c.max : undefined)
            : undefined;
          const hasTarget = (c) => typeof c === 'number' || (c && typeof c === 'object' && (c.ideal !== undefined || c.exact !== undefined));
          // The page's constraints, with the largest size its limits allow for this screen.
          const sharpened = (track, constraints) => {
            const caps = track.getCapabilities ? track.getCapabilities() : {};
            const fullWidth = caps.width && caps.width.max, fullHeight = caps.height && caps.height.max;
            const video = lifted(Object.assign({}, constraints || {}));
            if (!fullWidth || !fullHeight || hasTarget(video.width) || hasTarget(video.height)) return null;
            const scale = Math.min(1, (limit(video.width) || fullWidth) / fullWidth, (limit(video.height) || fullHeight) / fullHeight);
            const width = Math.round(fullWidth * scale), height = Math.round(fullHeight * scale);
            const asObject = (c) => (c && typeof c === 'object') ? Object.assign({}, c) : {};
            video.width = Object.assign(asObject(video.width), { ideal: width });
            video.height = Object.assign(asObject(video.height), { ideal: height });
            return video;
          };
          const settingsOf = (track) => {
            const got = track.getSettings(), caps = track.getCapabilities ? track.getCapabilities() : {};
            return { width: got.width || 0, height: got.height || 0, frameRate: got.frameRate || 0,
                     fullWidth: (caps.width && caps.width.max) || 0, fullHeight: (caps.height && caps.height.max) || 0 };
          };
          if (originalApply) {
            const replacedApply = { applyConstraints(constraints) {
              if (!displayTracks.has(this)) return apply(originalApply, this, arguments);
              const better = sharpened(this, constraints);
              return apply(originalApply, this, [better || lifted(constraints)]).then(result => {
                report(Object.assign({ phase: 'page changed constraints', asked: JSON.stringify(constraints || {}), host: location.host,
                                       hint: this.contentHint || '' }, settingsOf(this)));
                return result;
              });
            } };
            Object.defineProperty(trackProto, 'applyConstraints', {
              value: yuriNative(replacedApply.applyConstraints, 0), writable: true, enumerable: true, configurable: true,
            });
          }
          const replaced = { getDisplayMedia(constraints) {
            let request = (constraints && typeof constraints === 'object') ? Object.assign({}, constraints) : {};
            let video = request.video;
            if (video === undefined || video === true) video = {};
            const asked = (video && typeof video === 'object') ? JSON.stringify(video) : String(video);
            // The page's own constraints, for sizing to the screen once it's picked.
            const pageVideo = (video && typeof video === 'object') ? Object.assign({}, video) : {};
            if (video && typeof video === 'object') {
              video = lifted(Object.assign({}, video));
              // Only a size the page left open: its own limits stay as they are.
              const width = Math.round(screen.width * devicePixelRatio);
              const height = Math.round(screen.height * devicePixelRatio);
              if (video.width === undefined) video.width = { ideal: width };
              if (video.height === undefined) video.height = { ideal: height };
              request.video = video;
            }
            return apply(original, this, [request]).then(async stream => {
              for (const track of stream.getVideoTracks()) {
                displayTracks.add(track);
                try { if (!track.contentHint) track.contentHint = 'detail'; } catch (e) {}
                // Now the screen is known: as large as the page's limits allow.
                try {
                  const better = sharpened(track, pageVideo);
                  if (better && originalApply) await apply(originalApply, track, [better]);
                } catch (e) {}
                try {
                  report(Object.assign({ phase: 'started', asked, host: location.host, hint: track.contentHint || '' }, settingsOf(track)));
                  setTimeout(() => {
                    if (track.readyState === 'live') report(Object.assign({ phase: 'after 5s', asked, host: location.host, hint: track.contentHint || '' }, settingsOf(track)));
                  }, 5000);
                } catch (e) {}
              }
              return stream;
            });
          } };
          // On the prototype, where WebKit keeps it, reading as WebKit's own (see NativeLook).
          Object.defineProperty(proto, 'getDisplayMedia', {
            value: yuriNative(replaced.getDisplayMedia, 0), writable: true, enumerable: true, configurable: true,
          });
        })();
        """
        return WKUserScript(source: source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page)
    }

    /// Writes what a screen share really captured to the log.
    final class Reports: NSObject, WKScriptMessageHandler {
        func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
            guard let body = message.body as? [String: Any] else { return }
            let width = body["width"] as? Int ?? 0, height = body["height"] as? Int ?? 0
            let rate = body["frameRate"] as? Double ?? 0
            let host = body["host"] as? String ?? "-", asked = body["asked"] as? String ?? "-"
            let hint = body["hint"] as? String ?? ""
            let phase = body["phase"] as? String ?? "-"
            let full = "\(body["fullWidth"] as? Int ?? 0)x\(body["fullHeight"] as? Int ?? 0)"
            ScreenShare.log.notice("""
                \(LogSite.name(host), privacy: .public) [\(phase, privacy: .public)] shares the screen at \(width)x\(height) of \(full, privacy: .public) \(rate, format: .fixed(precision: 0))fps, hint \(hint, privacy: .public); page asked \(asked, privacy: .public)
                """)
        }
    }
}
