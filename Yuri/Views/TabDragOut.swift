import AppKit

/// Dragging a tab out of Yuri (dropped anywhere outside its windows) moves it into a new
/// mini window there, as Arc does with its windows.
///
/// The sidebar's drag is SwiftUI's, which doesn't say where a drag ended. So a tab drag,
/// once it starts, watches the mouse button; when it's released outside every Yuri window
/// (no drop target of Yuri's can have taken it), the tab moves.
@MainActor
enum TabDragOut {
    private static var timer: Timer?
    private static var dragged: (tab: UUID, store: BrowserStore)?
    /// Tabs on their way into a mini window, by id.
    private static var handoff: [UUID: BrowserTab] = [:]

    /// A tab drag started (called when SwiftUI asks for the dragged item).
    static func began(tab id: UUID, in store: BrowserStore) {
        guard dragged?.tab != id else { return }
        dragged = (id, store)
        timer?.invalidate()
        timer = Timer.scheduledTimer(withTimeInterval: 0.05, repeats: true) { _ in
            MainActor.assumeIsolated { check() }
        }
    }

    private static func check() {
        guard NSEvent.pressedMouseButtons & 1 == 0 else { return }
        timer?.invalidate()
        timer = nil
        guard let (id, store) = dragged else { return }
        dragged = nil
        let point = NSEvent.mouseLocation
        // Released over one of Yuri's windows: the sidebar (or nothing) handled it.
        guard !NSApp.windows.contains(where: { $0.isVisible && $0.frame.contains(point) }) else { return }
        // A private window's tab stays in it (mini windows use the normal profiles).
        guard !store.isPrivate, let tab = store.profiles.flatMap(\.tabs).first(where: { $0.id == id }),
              tab.bookmarkID == nil, tab.hasContent else { return }
        store.detach(tab)
        WindowOpener.openMiniWindow(with: tab, at: point)
    }

    /// A tab drag is being watched.
    static var isWatching: Bool { dragged != nil }

    static func hold(_ tab: BrowserTab) {
        handoff[tab.id] = tab
    }

    /// The mini window takes the tab it was opened for.
    static func take(_ id: UUID) -> BrowserTab? {
        handoff.removeValue(forKey: id)
    }
}
