import AppKit
import WebKit
import Observation

/// A connection to one authenticator (a security key, or a phone over the hybrid tunnel).
@MainActor
protocol CTAPAuthenticator: AnyObject {
    /// What getTransports() reports for credentials made with this authenticator.
    var transports: [String] { get }
    /// Whether to ask for user verification (phones always verify; keys depend on PIN/biometrics).
    var performsUserVerification: Bool { get }
    /// Sends a CTAP2 command and returns the decoded response map (nil for an empty response).
    func send(_ command: UInt8, _ parameters: CBOR?) async throws -> CBOR?
    func close()
}

enum CTAPCommand {
    static let makeCredential: UInt8 = 0x01
    static let getAssertion: UInt8 = 0x02
    static let getInfo: UInt8 = 0x04
    static let clientPIN: UInt8 = 0x06
}

/// A CTAP2 status byte other than success.
struct CTAPError: Error {
    let status: UInt8

    var webAuthnError: WebAuthnError {
        switch status {
        case 0x19: .invalidState("A passkey for this account already exists on this authenticator.")   // CREDENTIAL_EXCLUDED
        case 0x2E: .notAllowed("This authenticator has no passkey for this site.")                     // NO_CREDENTIALS
        case 0x27, 0x2D: .notAllowed("The request was cancelled on the authenticator.")                // OPERATION_DENIED / KEEPALIVE_CANCEL
        case 0x31: .notAllowed("Incorrect PIN.")                                                       // PIN_INVALID
        case 0x32, 0x34: .notAllowed("The security key is locked. Remove and re-insert it.")           // PIN_BLOCKED / PIN_AUTH_BLOCKED
        case 0x35, 0x36: .notAllowed("This security key needs a PIN.")                                 // PIN_NOT_SET / PIN_REQUIRED
        case 0x26: .notSupported("The authenticator does not support the requested algorithm.")        // UNSUPPORTED_ALGORITHM
        default: .notAllowed(String(format: "The authenticator reported an error (0x%02X).", status))
        }
    }
}

/// Runs WebAuthn ceremonies: shows the "use your phone / security key" sheet, drives the
/// chosen authenticator, and builds the response for the page.
@MainActor
@Observable
final class WebAuthnCoordinator {
    enum Stage: Equatable {
        case choose
        case phone(qr: String?, status: String)
        case securityKey(status: String)
        case pin(message: String)
        case failed(String)
    }

    struct Session {
        let requestID: String
        let request: WebAuthnRequest
        var stage: Stage
    }

    private(set) var session: Session?

    /// Supplies a connection to a phone; set by the hybrid transport.
    @ObservationIgnored var phoneConnector: ((WebAuthnCoordinator, WebAuthnRequest) async throws -> CTAPAuthenticator)?
    /// Supplies a connection to a USB security key; set by the USB transport.
    @ObservationIgnored var securityKeyConnector: ((WebAuthnCoordinator) async throws -> CTAPAuthenticator)?

    @ObservationIgnored private var continuation: CheckedContinuation<[String: Any], Error>?
    @ObservationIgnored private var work: Task<Void, Never>?
    @ObservationIgnored private var timeout: Task<Void, Never>?
    @ObservationIgnored private var authenticator: CTAPAuthenticator?
    @ObservationIgnored private var pinContinuation: CheckedContinuation<String?, Never>?
    /// The page that asked, and the site it was on: the request ends when it goes away.
    @ObservationIgnored private(set) weak var requester: WKWebView?
    @ObservationIgnored private var requesterHost: String?
    /// Requests the page aborted before they reached `perform` (the abort can arrive first).
    @ObservationIgnored private var abortedRequestIDs: [String] = []

    // MARK: - Entry point from the bridge

    func perform(_ request: WebAuthnRequest, requestID: String, webView: WKWebView?) async throws -> [String: Any] {
        if let index = abortedRequestIDs.firstIndex(of: requestID) {
            abortedRequestIDs.remove(at: index)
            throw WebAuthnError.abort()
        }
        // Only the page being looked at may ask, as in Chrome ("the document is not focused"):
        // a background tab or a window behind other apps can't put the sheet up.
        guard let webView, webView.window?.isKeyWindow == true, !webView.isHiddenOrHasHiddenAncestor else {
            throw WebAuthnError.notAllowed("The document is not focused.")
        }
        guard session == nil else { throw WebAuthnError.notAllowed("Another passkey request is already in progress.") }
        return try await withCheckedThrowingContinuation { continuation in
            self.continuation = continuation
            requester = webView
            requesterHost = webView.url?.host()
            session = Session(requestID: requestID, request: request, stage: .choose)
            // The page is in a window without the sheet (a mini window): the browser window
            // that shows it comes forward.
            if let window = presentingWindow, window !== webView.window {
                window.makeKeyAndOrderFront(nil)
            }
            let deadline = ContinuousClock.now + .seconds(request.timeout)
            timeout = Task { [weak self] in
                var misses = 0
                while ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(500))
                    guard !Task.isCancelled, let self else { return }
                    // Twice in a row: a page moving between windows is briefly in none.
                    misses = self.requesterIsGone ? misses + 1 : 0
                    if misses >= 2 { return self.finish(.failure(WebAuthnError.notAllowed())) }
                }
                guard !Task.isCancelled else { return }
                self?.finish(.failure(WebAuthnError.notAllowed()))
            }
        }
    }

    /// The asking page was closed, hidden (another tab selected) or left for another site.
    private var requesterIsGone: Bool {
        guard let requester, requester.window != nil else { return true }
        return requester.url?.host() != requesterHost
    }

    /// The browser window the sheet shows in: the asking page's own, or else (a mini window,
    /// the floating call window) a browser window sharing this coordinator.
    var presentingWindow: NSWindow? {
        let windows = BrowserStore.liveStores.filter { $0.webAuthn === self }.compactMap(\.window)
        if let own = requester?.window, windows.contains(own) { return own }
        return windows.first { $0.isVisible } ?? windows.first
    }

    /// Whether the sheet belongs in this window.
    func presents(in window: NSWindow?) -> Bool {
        guard session != nil else { return false }
        guard let target = presentingWindow else { return true }
        return target === window
    }

    func cancel(requestID: String, from webView: WKWebView?) {
        guard session?.requestID == requestID else {
            // Not started yet (or another page's): remembered so it doesn't start later.
            abortedRequestIDs.append(requestID)
            if abortedRequestIDs.count > 16 { abortedRequestIDs.removeFirst() }
            return
        }
        // Only the page that asked can abort its request.
        guard webView === requester else { return }
        finish(.failure(WebAuthnError.abort()))
    }

    /// The user closed the sheet.
    func cancelByUser() {
        finish(.failure(WebAuthnError.notAllowed()))
    }

    // MARK: - Choices from the sheet

    func usePhone() {
        guard let session, let phoneConnector else {
            return update(.failed("Phone sign-in isn't available yet."))
        }
        update(.phone(qr: nil, status: "Preparing…"))
        let request = session.request
        work?.cancel()
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let authenticator = try await phoneConnector(self, request)
                try await self.run(with: authenticator)
            } catch {
                // After Back the screen belongs to the next choice.
                if !Task.isCancelled { self.fail(error) }
            }
        }
    }

    func useSecurityKey() {
        guard session != nil, let securityKeyConnector else {
            return update(.failed("Security keys aren't available yet."))
        }
        update(.securityKey(status: "Insert your security key and touch it."))
        work?.cancel()
        work = Task { [weak self] in
            guard let self else { return }
            do {
                let authenticator = try await securityKeyConnector(self)
                try await self.run(with: authenticator)
            } catch {
                if !Task.isCancelled { self.fail(error) }
            }
        }
    }

    func backToChoices() {
        // A PIN prompt being left: its wait ends (as if cancelled) so the task can finish.
        submitPIN(nil)
        work?.cancel()
        authenticator?.close()
        authenticator = nil
        update(.choose)
    }

    // MARK: - Hooks for transports

    /// Progress text and the QR code for the phone flow.
    /// `qr: nil` keeps the current code; `qr: ""` hides it once the phone is connecting.
    func showPhone(qr: String?, status: String) {
        guard session != nil else { return }
        if qr == "" {
            update(.phone(qr: nil, status: status))
        } else if case .phone(let current, _) = session?.stage {
            update(.phone(qr: qr ?? current, status: status))
        } else {
            update(.phone(qr: qr, status: status))
        }
    }

    func showSecurityKey(status: String) {
        update(.securityKey(status: status))
    }

    /// Asks the user for their security key PIN; nil if they cancel.
    func requestPIN(message: String) async -> String? {
        guard !Task.isCancelled, session != nil else { return nil }
        // An older prompt still waiting is answered "cancelled" rather than left hanging.
        submitPIN(nil)
        update(.pin(message: message))
        return await withCheckedContinuation { pinContinuation = $0 }
    }

    func submitPIN(_ pin: String?) {
        let continuation = pinContinuation
        pinContinuation = nil
        continuation?.resume(returning: pin)
    }

    // MARK: - Running the ceremony

    private func run(with authenticator: CTAPAuthenticator) async throws {
        // Back or Cancel came while connecting: this authenticator is no longer wanted.
        guard !Task.isCancelled, let request = session?.request else {
            authenticator.close()
            return
        }
        self.authenticator = authenticator
        let uv = authenticator.performsUserVerification
        let result: [String: Any]
        switch request.kind {
        case .create(let options):
            let response = try await authenticator.send(CTAPCommand.makeCredential, request.makeCredentialCBOR(userVerification: uv))
            guard let response else { throw WebAuthnError.notAllowed("Empty response from the authenticator.") }
            result = try WebAuthnResponseBuilder.registration(
                from: response, request: request, options: options, transports: authenticator.transports
            )
        case .get(let options):
            let response = try await authenticator.send(CTAPCommand.getAssertion, request.getAssertionCBOR(userVerification: uv))
            guard let response else { throw WebAuthnError.notAllowed("Empty response from the authenticator.") }
            result = try WebAuthnResponseBuilder.assertion(from: response, request: request, options: options)
        }
        guard !Task.isCancelled else { return }
        finish(.success(result))
    }

    private func fail(_ error: Error) {
        guard session != nil, !(error is CancellationError) else { return }
        let message: String = switch error {
        case let error as CTAPError: error.webAuthnError.message
        case let error as WebAuthnError: error.message
        default: error.localizedDescription
        }
        update(.failed(message))
    }

    private func update(_ stage: Stage) {
        session?.stage = stage
    }

    private func finish(_ result: Result<[String: Any], Error>) {
        guard let continuation else { return }
        self.continuation = nil
        timeout?.cancel()
        work?.cancel()
        authenticator?.close()
        authenticator = nil
        submitPIN(nil)
        session = nil
        requester = nil
        requesterHost = nil
        switch result {
        case .success(let value): continuation.resume(returning: value)
        case .failure(let error as CTAPError): continuation.resume(throwing: error.webAuthnError)
        case .failure(let error): continuation.resume(throwing: error)
        }
    }
}
