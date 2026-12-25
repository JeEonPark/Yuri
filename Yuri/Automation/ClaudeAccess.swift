import Foundation
import Observation

/// Which tabs Claude may see. None, until the person shares one (the ✦ by a tab in the
/// sidebar); tabs Claude opens itself are shared from the start, and so are tabs Claude's
/// actions open (a pop-up from its click). Tabs the person opens are never shared on their
/// own. A bookmark's or favorite's tab is shared with its bookmark, so it stays shared whenever
/// it's opened. Private windows are never shared, nor is any tab while it shows a file from
/// this Mac: a page could talk Claude into opening one and sending it somewhere.
/// Claude isn't told about other tabs at all, and can't read, screenshot or act in them.
@MainActor
@Observable
final class ClaudeAccess {
    static let shared = ClaudeAccess()

    private enum Keys {
        static let items = "ClaudeSharedTabs"
        static let used = "ClaudeHasConnected"
        static let enabled = "ClaudeEnabled"
        /// From when tabs were hidden instead of shared.
        static let old = ["ClaudeHiddenTabs", "ClaudeHiddenProfiles", "ClaudeHiddenSites"]
    }

    /// Whether Claude may use Yuri at all: off until turned on in Settings (on for those who
    /// used it before there was a switch). Also read by the bridge, a process of its own.
    nonisolated static var isTurnedOn: Bool {
        let defaults = UserDefaults.standard
        return defaults.bool(forKey: defaults.object(forKey: Keys.enabled) != nil ? Keys.enabled : Keys.used)
    }

    /// While off, Yuri doesn't listen for Claude. Turning it off ends everything: whoever is
    /// connected is hung up on, and no tab stays shared for when it's turned on again.
    var isEnabled: Bool {
        didSet {
            defaults.set(isEnabled, forKey: Keys.enabled)
            if !isEnabled {
                sharedItems = []
                save()
                AutomationState.shared.endAll()
            }
            applyEnabled()
        }
    }

    func applyEnabled() {
        if isEnabled { AutomationServer.shared.start() } else { AutomationServer.shared.stop() }
    }

    private let defaults = UserDefaults.standard
    /// Shared tabs and bookmarks, by id (both survive a relaunch).
    private(set) var sharedItems: Set<UUID>
    /// Claude Code has connected at least once (Claude's buttons show from then on).
    private(set) var hasConnected: Bool

    private init() {
        sharedItems = Set((defaults.stringArray(forKey: Keys.items) ?? []).compactMap(UUID.init(uuidString:)))
        hasConnected = defaults.bool(forKey: Keys.used)
        isEnabled = Self.isTurnedOn
        for key in Keys.old { defaults.removeObject(forKey: key) }
    }

    // MARK: - Asking

    /// Claude may see and use the tab (none while it's turned off).
    func canSee(_ tab: BrowserTab) -> Bool {
        guard isEnabled, tab.profile?.isEphemeral == false, !tab.showsLocalFile else { return false }
        return sharedItems.contains(tab.id) || tab.bookmarkID.map(sharedItems.contains) == true
    }

    func isShared(bookmark id: UUID) -> Bool { sharedItems.contains(id) }

    // MARK: - Changing

    /// Shares a tab with Claude or stops sharing it; a bookmark's tab goes with its bookmark.
    func setShared(_ shared: Bool, tab: BrowserTab) {
        guard tab.profile?.isEphemeral == false, !(shared && tab.showsLocalFile) else { return }
        if let bookmarkID = tab.bookmarkID {
            update(shared, bookmarkID)
            if !shared { update(false, tab.id) }
        } else {
            update(shared, tab.id)
        }
    }

    func setShared(_ shared: Bool, bookmark id: UUID) {
        update(shared, id)
    }

    /// A tab Claude's own action opened (its click opened a pop-up or a link in a new tab) is
    /// shared too. A tab the person opens, even from a shared tab (⌘T, their own click), isn't.
    func inherit(from origin: BrowserTab?, to tab: BrowserTab) {
        guard let origin, canSee(origin), AutomationState.shared.activity[origin.id] != nil else { return }
        setShared(true, tab: tab)
    }

    /// Forgets tabs and bookmarks that are gone.
    func forgetAllBut(_ live: Set<UUID>) {
        let kept = sharedItems.intersection(live)
        guard kept != sharedItems else { return }
        sharedItems = kept
        save()
    }

    func noteConnected() {
        guard !hasConnected else { return }
        hasConnected = true
        defaults.set(true, forKey: Keys.used)
    }

    private func update(_ shared: Bool, _ id: UUID) {
        // An action still winding down can't share a tab after Claude was turned off.
        if shared, !isEnabled { return }
        if shared { sharedItems.insert(id) } else { sharedItems.remove(id) }
        save()
    }

    private func save() {
        defaults.set(sharedItems.map(\.uuidString).sorted(), forKey: Keys.items)
    }
}
