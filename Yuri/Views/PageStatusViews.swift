import SwiftUI
import WebKit

// MARK: - Link preview

/// The address of the link under the pointer, at the bottom left of the page (like Safari's
/// status bar and Chrome's status bubble).
struct LinkStatusBubble: View {
    let tab: BrowserTab?

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            if let url = tab?.hoveredLink {
                Text(Self.display(url))
                    .font(.system(size: 11))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    // A plain fill: a blurred material over the page would be redrawn with
                    // every frame the page scrolls.
                    .background(Color(nsColor: .windowBackgroundColor).opacity(0.94), in: .capsule)
                    .overlay { Capsule().stroke(.primary.opacity(0.15), lineWidth: 0.5) }
                    .padding(8)
            }
        }
        .frame(maxWidth: 520, alignment: .leading)
        .allowsHitTesting(false)
    }

    /// The whole address, without "https://", decoded so non-Latin addresses read well.
    static func display(_ url: URL) -> String {
        var text = url.absoluteString.removingPercentEncoding ?? url.absoluteString
        for prefix in ["https://", "http://"] where text.hasPrefix(prefix) {
            text.removeFirst(prefix.count)
        }
        return text
    }
}

// MARK: - Blocked pop-ups

/// Shown in the address bar when the page tried to open pop-ups without a click.
struct PopupBlockedButton: View {
    let tab: BrowserTab
    @Environment(BrowserStore.self) private var store

    var body: some View {
        if !tab.blockedPopups.isEmpty {
            Menu {
                Text("Pop-ups blocked on this page")
                ForEach(Array(tab.blockedPopups.enumerated()), id: \.offset) { _, url in
                    if ["http", "https"].contains(url.scheme ?? "") {
                        Button(LinkStatusBubble.display(url)) {
                            store.newTab(url: url, after: tab)
                        }
                    }
                }
                Divider()
                if let origin = tab.originKey, let host = tab.url?.host(), let profile = tab.profile {
                    Button("Always Allow Pop-ups from \(host)") {
                        profile.setDecision(.allow, for: .popups, origin: origin)
                        store.scheduleSave()
                        tab.blockedPopups = []
                    }
                }
                Button("Dismiss") { tab.blockedPopups = [] }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "macwindow.on.rectangle")
                    Image(systemName: "xmark")
                        .font(.system(size: 7, weight: .heavy))
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 6)
                .frame(height: 26)
                .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("\(tab.blockedPopups.count) pop-up\(tab.blockedPopups.count == 1 ? "" : "s") blocked")
        }
    }
}

// MARK: - Back / forward with history

/// The back or forward button: a click goes one page; holding it or right-clicking lists
/// the pages that way, like Safari.
struct HistoryNavigationButton: View {
    enum Direction { case back, forward }

    let direction: Direction
    let tab: BrowserTab?
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Image(systemName: direction == .back ? "chevron.left" : "chevron.right")
            .font(.system(size: 12, weight: .medium))
            .frame(width: 26, height: 26)
            .background {
                ConcentricRectangle.concentric(minimum: 6)
                    .fill(.primary.opacity(isHovering && isEnabled ? 0.08 : 0))
            }
            .contentShape(.rect)
            .foregroundStyle(isEnabled ? .secondary : .quaternary)
            .help(direction == .back ? "Back (⌘[) — hold for history" : "Forward (⌘]) — hold for history")
            .onHover { isHovering = $0 }
            .onTapGesture { go() }
            .onLongPressGesture(minimumDuration: 0.35) { showList() }
            .contextMenu { listItems }
    }

    private var items: [WKBackForwardListItem] {
        guard let list = tab?.loadedWebView?.backForwardList else { return [] }
        // Nearest page first.
        return Array((direction == .back ? list.backList.reversed() : list.forwardList).prefix(20))
    }

    private func go() {
        switch direction {
        case .back: tab?.goBack()
        case .forward: tab?.goForward()
        }
    }

    private func title(_ item: WKBackForwardListItem) -> String {
        if let title = item.title, !title.isEmpty { return title }
        return LinkStatusBubble.display(item.url)
    }

    @ViewBuilder private var listItems: some View {
        ForEach(items, id: \.self) { item in
            Button(title(item)) { tab?.loadedWebView?.go(to: item) }
        }
    }

    /// Holding the button: the same list as a pop-up menu under the pointer.
    private func showList() {
        let menu = NSMenu()
        for item in items {
            menu.addItem(ClosureMenuItem(title: title(item)) { [weak tab] in tab?.loadedWebView?.go(to: item) })
        }
        guard !menu.items.isEmpty else { return }
        menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
    }
}
