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
    /// The site always comes first and as it is: a user name before it ("google.com%2F…@") is
    /// left out, and only what follows the site is decoded.
    static func display(_ url: URL) -> String {
        var text = url.absoluteString
        guard let scheme = ["https://", "http://"].first(where: { text.lowercased().hasPrefix($0) }) else {
            return decoded(text)
        }
        text.removeFirst(scheme.count)
        let end = text.firstIndex { "/?#".contains($0) } ?? text.endIndex
        var site = text[..<end]
        if let at = site.lastIndex(of: "@") { site = site[site.index(after: at)...] }
        return site + decoded(String(text[end...]))
    }

    /// Percent-decoded, unless that brings in characters that can't be seen or that reorder
    /// the text around them (right-to-left marks, line breaks).
    private static func decoded(_ text: String) -> String {
        guard let plain = text.removingPercentEncoding else { return text }
        let hidden: Set<Unicode.GeneralCategory> = [.control, .format, .lineSeparator, .paragraphSeparator]
        return plain.unicodeScalars.contains { hidden.contains($0.properties.generalCategory) } ? text : plain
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
                            store.newTab(url: url, after: tab, link: BrowserTab.linkRequest(url, from: tab.committedURL))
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
