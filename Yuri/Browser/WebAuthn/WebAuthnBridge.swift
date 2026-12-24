import Foundation
import WebKit

/// Routes the page's navigator.credentials.create/get to Yuri's own WebAuthn client.
///
/// WebKit's built-in WebAuthn is unavailable to browsers without Apple's restricted
/// entitlement, so — like Chromium — Yuri runs the ceremony itself and talks to
/// authenticators (security keys, phones) directly.
///
/// Security: the calling origin comes only from WebKit's WKFrameInfo, never from the page,
/// and the RP ID must be the origin's host or a registrable parent of it.
@MainActor
final class WebAuthnBridge: NSObject, WKScriptMessageHandlerWithReply {
    static let handlerName = "yuriWebAuthn"
    weak var coordinator: WebAuthnCoordinator?

    init(coordinator: WebAuthnCoordinator) {
        self.coordinator = coordinator
    }

    func install(on configuration: WKWebViewConfiguration) {
        let controller = configuration.userContentController
        controller.addScriptMessageHandler(self, contentWorld: .page, name: Self.handlerName)
        controller.addUserScript(WKUserScript(
            source: Self.pageScript, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: .page
        ))
    }

    func userContentController(
        _ userContentController: WKUserContentController,
        didReceive message: WKScriptMessage,
        replyHandler: @escaping (Any?, String?) -> Void
    ) {
        let reply: (Result<[String: Any], WebAuthnError>) -> Void = { result in
            switch result {
            case .success(let value): replyHandler(value, nil)
            case .failure(let error): replyHandler(["error": ["name": error.name, "message": error.message]], nil)
            }
        }
        guard let body = message.body as? [String: Any], let op = body["op"] as? String,
              let requestID = body["id"] as? String else {
            return reply(.failure(.type("Malformed request.")))
        }
        if op == "cancel" {
            coordinator?.cancel(requestID: requestID, from: message.webView)
            return replyHandler([:], nil)
        }

        do {
            let request = try validatedRequest(op: op, body: body, message: message)
            guard let coordinator else { throw WebAuthnError.notAllowed() }
            Task { @MainActor in
                do {
                    let result = try await coordinator.perform(request, requestID: requestID, webView: message.webView)
                    reply(.success(result))
                } catch let error as WebAuthnError {
                    reply(.failure(error))
                } catch {
                    reply(.failure(.notAllowed()))
                }
            }
        } catch let error as WebAuthnError {
            reply(.failure(error))
        } catch {
            reply(.failure(.notAllowed()))
        }
    }

    // MARK: - Validation

    private func validatedRequest(op: String, body: [String: Any], message: WKScriptMessage) throws -> WebAuthnRequest {
        let frame = message.frameInfo
        let security = frame.securityOrigin
        let scheme = security.protocol.lowercased()
        let host = security.host.lowercased()

        // Secure contexts only (https, or http on localhost).
        let isLocalhost = host == "localhost" || host.hasSuffix(".localhost") || host == "127.0.0.1" || host == "::1"
        guard scheme == "https" || (scheme == "http" && isLocalhost), !host.isEmpty else {
            throw WebAuthnError.security("WebAuthn requires a secure context.")
        }
        let origin = Self.serializeOrigin(scheme: scheme, host: host, port: security.port)

        // Cross-origin iframes are not supported (Chrome gates them behind Permissions Policy).
        if !frame.isMainFrame, let top = message.webView?.url,
           let topScheme = top.scheme?.lowercased(), let topHost = top.host()?.lowercased(),
           Self.serializeOrigin(scheme: topScheme, host: topHost, port: top.port ?? 0) != origin {
            throw WebAuthnError.notAllowed("WebAuthn in cross-origin frames is not supported.")
        }

        guard let optionsJSON = body["options"] as? [String: Any] else { throw WebAuthnError.type("Missing options.") }
        let kind: WebAuthnRequest.Kind
        let requestedRPID: String?
        switch op {
        case "create":
            let options = try CreateOptions(json: optionsJSON)
            kind = .create(options)
            requestedRPID = options.rpID
        case "get":
            let options = try GetOptions(json: optionsJSON)
            kind = .get(options)
            requestedRPID = options.rpID
        default:
            throw WebAuthnError.notSupported("Unknown operation.")
        }

        let rpID = (requestedRPID ?? host).lowercased()
        guard Self.isValidRPID(rpID, forHost: host) else {
            throw WebAuthnError.security("The relying party ID is not a registrable domain suffix of, nor equal to, the current domain.")
        }
        return WebAuthnRequest(kind: kind, origin: origin, rpID: rpID)
    }

    static func serializeOrigin(scheme: String, host: String, port: Int) -> String {
        let defaultPort = scheme == "https" ? 443 : 80
        let hostPart = host.contains(":") ? "[\(host)]" : host
        return port == 0 || port == defaultPort ? "\(scheme)://\(hostPart)" : "\(scheme)://\(hostPart):\(port)"
    }

    /// The RP ID must equal the host or be a parent domain of it that is not a public suffix.
    static func isValidRPID(_ rpID: String, forHost host: String) -> Bool {
        // "example.com." is not a registrable domain, nor are empty labels.
        guard !rpID.isEmpty, !rpID.hasPrefix("."), !rpID.hasSuffix("."), !rpID.contains("..") else { return false }
        if rpID == host { return true }
        guard host.hasSuffix("." + rpID), !isIPAddress(host) else { return false }
        return !PublicSuffix.isPublicSuffix(rpID)
    }

    private static func isIPAddress(_ host: String) -> Bool {
        host.contains(":") || host.split(separator: ".").allSatisfy { !$0.isEmpty && $0.allSatisfy(\.isNumber) }
    }

    // MARK: - Page script

    /// Replaces navigator.credentials.create/get for public-key requests and returns objects
    /// shaped like real PublicKeyCredentials (prototype chain, getters, toJSON()).
    static let pageScript = #"""
    (() => {
      'use strict';
    \#(NativeLook.prelude)
      const handler = window.webkit && window.webkit.messageHandlers && window.webkit.messageHandlers.yuriWebAuthn;
      if (!handler || !window.isSecureContext || !navigator.credentials || !window.PublicKeyCredential) return;

      const toBytes = (x) => x instanceof ArrayBuffer ? new Uint8Array(x) : new Uint8Array(x.buffer, x.byteOffset, x.byteLength);
      const b64 = (x) => {
        let s = ''; for (const b of toBytes(x)) s += String.fromCharCode(b);
        return btoa(s).replace(/\+/g, '-').replace(/\//g, '_').replace(/=+$/, '');
      };
      const unb64 = (s) => {
        s = s.replace(/-/g, '+').replace(/_/g, '/'); while (s.length % 4) s += '=';
        const bin = atob(s), out = new Uint8Array(bin.length);
        for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
        return out.buffer;
      };
      const descriptors = (list) => (list || []).map((c) => ({ type: c.type, id: b64(c.id), transports: c.transports }));
      const encodeCreate = (pk) => ({
        rp: { id: pk.rp.id, name: pk.rp.name },
        user: { id: b64(pk.user.id), name: pk.user.name, displayName: pk.user.displayName },
        challenge: b64(pk.challenge), pubKeyCredParams: pk.pubKeyCredParams, timeout: pk.timeout,
        excludeCredentials: descriptors(pk.excludeCredentials), authenticatorSelection: pk.authenticatorSelection,
        attestation: pk.attestation, extensions: pk.extensions ? { credProps: !!pk.extensions.credProps } : undefined,
      });
      const encodeGet = (pk) => ({
        rpId: pk.rpId, challenge: b64(pk.challenge), timeout: pk.timeout,
        allowCredentials: descriptors(pk.allowCredentials), userVerification: pk.userVerification,
      });
      const build = (proto, props) => {
        const o = Object.create(proto);
        for (const [k, v] of Object.entries(props)) Object.defineProperty(o, k, { value: v, enumerable: true });
        return o;
      };
      const toCredential = (r) => {
        let response, responseJSON;
        if (r.kind === 'create') {
          response = build(AuthenticatorAttestationResponse.prototype, {
            clientDataJSON: unb64(r.clientDataJSON), attestationObject: unb64(r.attestationObject),
            getTransports: () => r.transports.slice(),
            getAuthenticatorData: () => unb64(r.authenticatorData),
            getPublicKey: () => (r.publicKey ? unb64(r.publicKey) : null),
            getPublicKeyAlgorithm: () => r.publicKeyAlgorithm,
          });
          responseJSON = { clientDataJSON: r.clientDataJSON, attestationObject: r.attestationObject,
            authenticatorData: r.authenticatorData, transports: r.transports.slice(),
            publicKey: r.publicKey, publicKeyAlgorithm: r.publicKeyAlgorithm };
        } else {
          response = build(AuthenticatorAssertionResponse.prototype, {
            clientDataJSON: unb64(r.clientDataJSON), authenticatorData: unb64(r.authenticatorData),
            signature: unb64(r.signature), userHandle: r.userHandle ? unb64(r.userHandle) : null,
          });
          responseJSON = { clientDataJSON: r.clientDataJSON, authenticatorData: r.authenticatorData,
            signature: r.signature, userHandle: r.userHandle };
        }
        const extensions = r.clientExtensionResults || {};
        return build(PublicKeyCredential.prototype, {
          id: r.id, rawId: unb64(r.id), type: 'public-key', response, authenticatorAttachment: 'cross-platform',
          getClientExtensionResults: () => extensions,
          toJSON: () => ({ id: r.id, rawId: r.id, type: 'public-key', authenticatorAttachment: 'cross-platform',
            clientExtensionResults: extensions, response: responseJSON }),
        });
      };
      const aborted = (signal) => signal.reason !== undefined ? signal.reason : new DOMException('The operation was aborted.', 'AbortError');

      let counter = 0;
      const run = (op, options, signal) => new Promise((resolve, reject) => {
        if (signal && signal.aborted) return reject(aborted(signal));
        const id = `${Date.now()}-${++counter}`;
        const onAbort = () => { handler.postMessage({ op: 'cancel', id }).catch(() => {}); reject(aborted(signal)); };
        if (signal) signal.addEventListener('abort', onAbort, { once: true });
        handler.postMessage({ op, id, options }).then((r) => {
          if (signal) signal.removeEventListener('abort', onAbort);
          if (r && r.error) reject(new DOMException(r.error.message, r.error.name));
          else resolve(toCredential(r));
        }, () => {
          if (signal) signal.removeEventListener('abort', onAbort);
          reject(new DOMException('The operation either timed out or was not allowed.', 'NotAllowedError'));
        });
      });

      // On the prototype, where WebKit keeps them, reading as WebKit's own (see NativeLook).
      const proto = CredentialsContainer.prototype;
      const apply = Reflect.apply;
      const original = { create: proto.create, get: proto.get };
      const replaced = {
      create(options) {
        if (!options || !options.publicKey) return apply(original.create, this, arguments);
        let encoded;
        try { encoded = encodeCreate(options.publicKey); } catch (e) { return Promise.reject(new TypeError('Invalid publicKey creation options.')); }
        return run('create', encoded, options.signal);
      },
      get(options) {
        if (!options || !options.publicKey) return apply(original.get, this, arguments);
        if (options.mediation === 'conditional') {
          // No passkey autofill: stay pending until the page aborts, like a browser with nothing to offer.
          return new Promise((_, reject) => {
            if (options.signal) options.signal.addEventListener('abort', () => reject(aborted(options.signal)), { once: true });
          });
        }
        let encoded;
        try { encoded = encodeGet(options.publicKey); } catch (e) { return Promise.reject(new TypeError('Invalid publicKey request options.')); }
        return run('get', encoded, options.signal);
      },
      isUserVerifyingPlatformAuthenticatorAvailable() { return Promise.resolve(false); },
      getClientCapabilities() {
        return Promise.resolve({
          conditionalCreate: false, conditionalGet: false, hybridTransport: true,
          passkeyPlatformAuthenticator: false, userVerifyingPlatformAuthenticator: false,
          relatedOrigins: false, signalAllAcceptedCredentials: false,
          signalCurrentUserDetails: false, signalUnknownCredential: false,
        });
      },
      };
      const define = (target, name) => Object.defineProperty(target, name, {
        value: yuriNative(replaced[name], 0), writable: true, enumerable: true, configurable: true,
      });
      define(proto, 'create');
      define(proto, 'get');
      const PKC = window.PublicKeyCredential;
      define(PKC, 'isUserVerifyingPlatformAuthenticatorAvailable');
      define(PKC, 'getClientCapabilities');
    })();
    """#
}

/// Just enough of the Public Suffix List to stop a site from claiming a shared suffix
/// (e.g. "co.uk", "github.io") as its RP ID. Single-label suffixes ("com", "jp") are always public.
enum PublicSuffix {
    static let multiLabel: Set<String> = [
        "co.uk", "org.uk", "ac.uk", "gov.uk", "ltd.uk", "plc.uk", "me.uk", "net.uk",
        "co.jp", "ne.jp", "or.jp", "ac.jp", "go.jp", "ad.jp", "ed.jp", "gr.jp", "lg.jp",
        "co.kr", "or.kr", "ne.kr", "ac.kr", "go.kr", "re.kr", "pe.kr",
        "com.au", "net.au", "org.au", "edu.au", "gov.au", "id.au",
        "com.br", "com.cn", "net.cn", "org.cn", "gov.cn", "com.hk", "com.tw", "org.tw", "idv.tw",
        "com.sg", "com.my", "co.in", "net.in", "org.in", "co.id", "co.th", "in.th", "com.vn",
        "co.nz", "org.nz", "co.za", "com.mx", "com.ar", "com.tr", "com.ru", "com.ua", "co.il",
        "github.io", "gitlab.io", "vercel.app", "netlify.app", "pages.dev", "workers.dev",
        "herokuapp.com", "appspot.com", "web.app", "firebaseapp.com", "azurewebsites.net",
        "cloudfront.net", "s3.amazonaws.com", "blogspot.com", "glitch.me", "fly.dev", "onrender.com",
    ]

    static func isPublicSuffix(_ domain: String) -> Bool {
        !domain.contains(".") || multiLabel.contains(domain)
    }
}
