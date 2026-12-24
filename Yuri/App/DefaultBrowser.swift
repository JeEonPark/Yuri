import AppKit

/// Yuri as the Mac's web browser (System Settings → Desktop & Dock → Default web browser).
@MainActor
enum DefaultBrowser {
    /// Whether web links from other apps open in Yuri.
    static var isDefault: Bool {
        guard let probe = URL(string: "https://example.com"),
              let handler = NSWorkspace.shared.urlForApplication(toOpen: probe) else { return false }
        return Bundle(url: handler)?.bundleIdentifier == Bundle.main.bundleIdentifier
    }

    /// Asks macOS to make Yuri the default browser; macOS shows its own confirmation.
    /// Returns whether Yuri is the default afterwards.
    static func makeDefault() async -> Bool {
        let app = Bundle.main.bundleURL
        for scheme in ["http", "https"] {
            do {
                try await NSWorkspace.shared.setDefaultApplication(at: app, toOpenURLsWithScheme: scheme)
            } catch {
                NSLog("Yuri: could not become the default browser for \(scheme): \(error)")
                break
            }
        }
        return isDefault
    }
}

/// Where a link clicked in another app opens.
enum ExternalLinkTarget: String, CaseIterable, Identifiable {
    // Raw values are persisted.
    case miniWindow, newTab

    var id: String { rawValue }

    var name: String {
        switch self {
        case .miniWindow: "Mini Window"
        case .newTab: "New Tab"
        }
    }
}

/// Links from other apps (when Yuri is the default browser). They arrive as Apple Events,
/// possibly before any window exists, so they wait until one can be opened.
@MainActor
enum ExternalLinks {
    /// The main window's store: external links never go to a private window.
    static weak var mainStore: BrowserStore?
    private static var pending: [URL] = []

    static func open(_ url: URL) {
        guard url.isFileURL || ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return }
        guard let store = mainStore, WindowOpener.openWindow != nil else {
            pending.append(url)
            return
        }
        // An HTML document opened from Finder: a tab of its own, to keep.
        if url.isFileURL {
            store.newTab(url: url)
            return WindowOpener.showMainWindow(of: store)
        }
        switch store.settings.externalLinks {
        case .miniWindow:
            WindowOpener.openMiniWindow(url: url)
            NSApp.activate()
        case .newTab:
            store.newTab(url: url)
            WindowOpener.showMainWindow(of: store)
        }
    }

    /// Opens links that came in while Yuri was starting.
    static func flush() {
        let urls = pending
        pending = []
        for url in urls { open(url) }
    }
}
