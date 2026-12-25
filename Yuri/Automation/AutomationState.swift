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

    /// The user pressed Stop: calls fail until Claude goes quiet.
    private(set) var isStopped = false
    @ObservationIgnored private var lastRefusedCall = Date.distantPast
    /// Cancels the call in progress when Stop is pressed.
    @ObservationIgnored var onStop: [() -> Void] = []

    func clientConnected() {
        connections += 1
        ClaudeAccess.shared.noteConnected()
    }
    func clientDisconnected() { connections = max(0, connections - 1) }

    func isActive(_ tab: BrowserTab) -> Bool { activeTabs[tab.id] != nil }

    /// Whether a call may run. After Stop, every call is refused until Claude has made none for
    /// a moment (a refused call starts the wait again).
    func admitsCall() -> Bool {
        guard isStopped else { return true }
        if Date().timeIntervalSince(lastRefusedCall) > Self.stopQuietPeriod {
            isStopped = false
            return true
        }
        lastRefusedCall = Date()
        return false
    }

    func stop() {
        isStopped = true
        lastRefusedCall = Date()
        let cancels = onStop
        onStop = []
        for cancel in cancels { cancel() }
        endAll()
    }

    /// Nothing is Claude's any more (Stop, or Claude was turned off).
    func endAll() {
        for id in Array(activeTabs.keys) { end(id) }
    }

    /// The running call should go no further: Stop, Claude turned off, or the call cancelled.
    var shouldHalt: Bool { isStopped || !ClaudeAccess.shared.isEnabled || Task.isCancelled }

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
