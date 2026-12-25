import AppKit
import Observation

/// What Claude is doing in Yuri, for the page overlay (outline, cursor, Stop) and the sidebar.
@MainActor
@Observable
final class AutomationState {
    static let shared = AutomationState()

    /// A tab Claude acted in stays marked this long after its last action (Claude thinks
    /// between actions; the outline shouldn't blink off each time).
    static let linger: Duration = .seconds(20)
    /// After Stop, calls keep failing until Claude has been quiet this long (its turn ended);
    /// the next request the user makes works again.
    static let stopQuietPeriod: TimeInterval = 8
    /// A Claude that was working when Stop was pressed (its last call no longer ago than this)
    /// is told at its next call, unless that comes later than this: then it had finished, and the
    /// call is for something new.
    static let stopExpiry: TimeInterval = 3 * 60

    /// Tabs Claude is working in (tab id → until when it shows as such).
    private(set) var activeTabs: [UUID: Date] = [:]
    /// Claude's cursor in a tab's page (view points from the top left).
    private(set) var cursor: [UUID: CGPoint] = [:]
    /// Bumped on each click, so the overlay can ripple at the cursor.
    private(set) var clicks: [UUID: Int] = [:]
    /// What Claude is doing right now, shown on the overlay ("Clicking", "Typing"…).
    private(set) var activity: [UUID: String] = [:]
    /// Calls running now, per tab.
    @ObservationIgnored private var running: [UUID: Int] = [:]
    @ObservationIgnored private var expiryTasks: [UUID: Task<Void, Never>] = [:]
    private(set) var connections = 0

    /// How often the user pressed Stop, and when last. Each session keeps which one it heard of.
    @ObservationIgnored private(set) var stopCount = 0
    @ObservationIgnored private var stoppedAt = Date.distantPast

    func clientConnected() {
        connections += 1
        ClaudeAccess.shared.noteConnected()
    }
    func clientDisconnected() { connections = max(0, connections - 1) }

    func isActive(_ tab: BrowserTab) -> Bool { activeTabs[tab.id] != nil }

    /// Whether a session's call may run. After Stop, its calls are refused until it has heard of
    /// the Stop and then made none for a moment (a refused call starts the wait again).
    func admitsCall(from session: AutomationSession) -> Bool {
        let now = Date()
        if session.heardStops == stopCount {
            return now.timeIntervalSince(session.lastRefusal) > Self.stopQuietPeriod
        }
        let wasWorking = stoppedAt.timeIntervalSince(session.lastCall) < Self.stopExpiry
        guard now.timeIntervalSince(stoppedAt) > (wasWorking ? Self.stopExpiry : Self.stopQuietPeriod) else { return false }
        session.heardStops = stopCount
        return true
    }

    /// The session's call is answered with the stop message. An answer to a call Claude itself
    /// cancelled is thrown away unread, so that one doesn't count as heard.
    func noteRefusal(to session: AutomationSession) {
        session.lastRefusal = Date()
        if !Task.isCancelled { session.heardStops = stopCount }
    }

    func stop() {
        stopCount += 1
        stoppedAt = Date()
        SignInGuard.shared.cutAll()
        endAll()
    }

    /// Nothing is Claude's any more (Stop, or Claude was turned off).
    func endAll() {
        for id in Array(activeTabs.keys) { end(id) }
    }

    /// The running call should go no further: Stop, Claude turned off, or the call cancelled.
    var shouldHalt: Bool { AutomationTools.stopsBeforeCall != stopCount || !ClaudeAccess.shared.isEnabled || Task.isCancelled }

    /// A call starts working in `tab`.
    func begin(_ tab: BrowserTab, _ what: String) {
        running[tab.id, default: 0] += 1
        activity[tab.id] = what
        activeTabs[tab.id] = .distantFuture
        expiryTasks[tab.id]?.cancel()
        expiryTasks[tab.id] = nil
    }

    /// The call in `tab` is done; the tab stays marked for a while.
    func finish(_ tab: BrowserTab) {
        let id = tab.id
        running[id] = max(0, (running[id] ?? 1) - 1)
        guard running[id] == 0, activeTabs[id] != nil else { return }
        activity[id] = nil
        activeTabs[id] = Date().addingTimeInterval(20)
        expiryTasks[id]?.cancel()
        expiryTasks[id] = Task { [weak self] in
            try? await Task.sleep(for: Self.linger)
            guard !Task.isCancelled else { return }
            self?.end(id)
        }
    }

    private func end(_ id: UUID) {
        activeTabs[id] = nil
        activity[id] = nil
        cursor[id] = nil
        running[id] = nil
        expiryTasks[id]?.cancel()
        expiryTasks[id] = nil
    }

    func moveCursor(in tab: BrowserTab, to point: CGPoint) {
        cursor[tab.id] = point
    }

    func click(in tab: BrowserTab, at point: CGPoint) {
        cursor[tab.id] = point
        clicks[tab.id, default: 0] += 1
    }

    // MARK: - Dialogs and file choosers in tabs Claude works in

    /// A page dialog waiting for an answer (shown as a sheet on the tab's window, so Yuri keeps
    /// answering Claude while it's up).
    struct OpenDialog {
        enum Kind: String {
            case alert, confirm, prompt
            var article: String { self == .alert ? "an alert" : "a \(rawValue)" }
        }
        let kind: Kind
        let message: String
        let defaultText: String?
        let answer: (_ accept: Bool, _ text: String?) -> Void
    }

    @ObservationIgnored var dialogs: [UUID: OpenDialog] = [:]
    /// Files Claude chose for the next file chooser in a tab (file_upload).
    @ObservationIgnored var pendingUploads: [UUID: [URL]] = [:]
    @ObservationIgnored var uploadAnswered: [UUID: () -> Void] = [:]
}
