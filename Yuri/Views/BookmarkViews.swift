import SwiftUI

// MARK: - Favorites

/// Arc-style Favorites: a three-column grid of icon tiles at the top of the sidebar.
struct FavoritesGrid: View {
    let profile: Profile
    @Environment(BrowserStore.self) private var store

    static let spacing: CGFloat = 6
    private let columns = Array(repeating: GridItem(.flexible(), spacing: FavoritesGrid.spacing), count: 3)

    var body: some View {
        if !profile.favorites.isEmpty {
            LazyVGrid(columns: columns, spacing: Self.spacing) {
                ForEach(profile.favorites) { bookmark in
                    FavoriteTile(bookmark: bookmark, profile: profile)
                }
            }
            .animation(.smooth(duration: 0.15), value: profile.favorites.map(\.id))
            // Between and after the tiles: add to the end.
            .dropDestination(for: SidebarDragItem.self) { items, _ in
                store.drop(items, on: .favorites(before: nil), in: profile)
            }
        }
    }
}

struct FavoriteTile: View {
    let bookmark: Bookmark
    let profile: Profile
    @Environment(BrowserStore.self) private var store
    @State private var isHovering = false
    @State private var isTargeted = false

    static let height: CGFloat = 40

    private var tab: BrowserTab? { profile.liveTab(for: bookmark.id) }
    private var isSelected: Bool { tab.map { $0.id == store.selectedTabID(in: profile) } ?? false }

    var body: some View {
        FaviconImage(url: bookmark.faviconURL ?? tab?.faviconURL, size: 18)
            .frame(width: 18, height: 18)
            .frame(maxWidth: .infinity)
            .frame(height: Self.height)
            .background {
                ConcentricRectangle.concentric(minimum: 10)
                    .fill(.primary.opacity(isSelected ? 0.14 : (isHovering ? 0.09 : 0.05)))
            }
            .claudeWorkingOutline(tab)
            .overlay(alignment: .topTrailing) {
                if ClaudeAccess.shared.hasConnected, ClaudeAccess.shared.isShared(bookmark: bookmark.id) {
                    Image(systemName: "sparkle")
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(Color.claude)
                        .padding(4)
                        .help("Shared with Claude")
                }
            }
            .overlay(alignment: .bottom) {
                // A loaded favorite that isn't the current tab: a small dot, like Arc.
                if tab != nil, !isSelected {
                    Circle()
                        .fill(.secondary)
                        .frame(width: 3, height: 3)
                        .padding(.bottom, 4)
                }
            }
            .contentShape(.rect)
            .onTapGesture { store.open(bookmark, in: profile) }
            .onHover { isHovering = $0 }
            .help(bookmark.title)
            .sidebarDraggable(.bookmark(bookmark.id)) {
                DragPreview(title: bookmark.title, iconURL: bookmark.faviconURL)
            }
            .dropDestination(for: SidebarDragItem.self) { items, _ in
                store.drop(items, on: .favorites(before: bookmark.id), in: profile)
            } isTargeted: { isTargeted = $0 }
            .insertionIndicator(isTargeted, edge: .leading, gap: FavoritesGrid.spacing)
            .contextMenu {
                if tab != nil {
                    Button("Close Tab") { store.closeTab(of: bookmark, in: profile) }
                    Divider()
                }
                CopyLinkButton(url: bookmark.url)
                ClaudeShareBookmarkButton(bookmarkID: bookmark.id, profile: profile)
                Button("Move to Bookmarks") { store.move(bookmark.id, to: .root, before: nil, in: profile) }
                Divider()
                Button("Remove from Favorites", role: .destructive) {
                    store.deleteBookmarkItem(bookmark.id, in: profile)
                }
            }
    }
}

// MARK: - Bookmark tree

/// The bookmark tree (Arc's pinned tabs): bookmarks and folders, two folder levels at most.
struct BookmarkTree: View {
    let profile: Profile

    var body: some View {
        VStack(spacing: 0) {
            ForEach(profile.bookmarks) { item in
                BookmarkItemView(item: item, profile: profile, container: .root, depth: 0)
            }
        }
    }
}

struct BookmarkItemView: View {
    let item: BookmarkItem
    let profile: Profile
    let container: BookmarkContainer
    let depth: Int

    var body: some View {
        switch item {
        case .bookmark(let bookmark):
            BookmarkRow(bookmark: bookmark, profile: profile, container: container, depth: depth)
        case .folder(let folder):
            FolderView(folder: folder, profile: profile, container: container, depth: depth)
        }
    }
}

struct FolderView: View {
    let folder: BookmarkFolder
    let profile: Profile
    let container: BookmarkContainer
    let depth: Int
    @Environment(BrowserStore.self) private var store

    var body: some View {
        VStack(spacing: 0) {
            FolderRow(folder: folder, profile: profile, container: container, depth: depth)
            if folder.isExpanded {
                ForEach(folder.items) { item in
                    BookmarkItemView(item: item, profile: profile, container: .folder(folder.id), depth: depth + 1)
                }
            } else {
                // A closed folder still shows the bookmark that is the current tab, like Arc.
                ForEach(selectedBookmarks) { bookmark in
                    BookmarkRow(
                        bookmark: bookmark, profile: profile,
                        container: profile.container(of: bookmark.id) ?? .folder(folder.id),
                        depth: depth + 1
                    )
                }
            }
        }
    }

    private var selectedBookmarks: [Bookmark] {
        guard let selected = store.selectedTab(in: profile)?.bookmarkID else { return [] }
        return BookmarkItem.folder(folder).bookmarks.filter { $0.id == selected }
    }
}

/// Indent per folder level.
private let indentStep: CGFloat = 14

struct FolderRow: View {
    let folder: BookmarkFolder
    let profile: Profile
    let container: BookmarkContainer
    let depth: Int
    @Environment(BrowserStore.self) private var store
    @State private var isHovering = false
    @State private var dropZone: FolderDropZone?

    private var isRenaming: Bool { store.renamingItemID == folder.id }

    var body: some View {
        row
            .padding(.leading, CGFloat(depth) * indentStep)
            .padding(.vertical, SidebarRowMetrics.gap / 2)
            // The top edge of the row places the item before the folder; the rest puts it inside.
            .onDrop(
                of: SidebarDragItem.acceptedTypes,
                delegate: FolderDropDelegate(folderID: folder.id, profile: profile, store: store, zone: $dropZone)
            )
            .insertionIndicator(dropZone == .before, edge: .top, gap: SidebarRowMetrics.gap, leading: CGFloat(depth) * indentStep)
            // A drag that is cancelled or ends elsewhere doesn't always report leaving the row;
            // once the mouse button is up, the drop highlight goes.
            .task(id: dropZone) { await clearDropZoneWhenReleased() }
            .contextMenu { menu }
    }

    /// The row itself: icon, name, chevron.
    private var row: some View {
        HStack(spacing: 8) {
            Image(systemName: folder.isExpanded ? "folder" : "folder.fill")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .frame(width: 16, height: 16)
            title
            Spacer(minLength: 0)
            Image(systemName: "chevron.right")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.tertiary)
                .rotationEffect(.degrees(folder.isExpanded ? 90 : 0))
                .opacity(isHovering || !folder.isExpanded ? 1 : 0)
        }
        .padding(.horizontal, 8)
        .frame(height: SidebarRowMetrics.height)
        .background {
            ConcentricRectangle.concentric(minimum: 8)
                .fill(.primary.opacity(isHovering ? 0.05 : 0))
        }
        // "Drop here to put it inside": an outline, so it never looks like a selected row.
        .overlay {
            if dropZone == .into {
                ConcentricRectangle.concentric(minimum: 8)
                    .stroke(Color.accentColor, lineWidth: 1.5)
            }
        }
        .contentShape(.rect)
        .onTapGesture { if !isRenaming { store.toggleFolder(folder) } }
        .onHover { isHovering = $0 }
        .sidebarDraggable(.folder(folder.id)) {
            DragPreview(title: folder.title, symbol: "folder.fill")
        }
    }

    @ViewBuilder
    private var title: some View {
        if isRenaming {
            RenameField(text: folder.title) { store.rename(folder.id, to: $0, in: profile) } onCancel: {
                store.renamingItemID = nil
            }
        } else {
            Text(folder.title)
                .font(.system(size: 13))
                .lineLimit(1)
                .foregroundStyle(.primary)
        }
    }

    @ViewBuilder
    private var menu: some View {
        Button("Rename…") { store.renamingItemID = folder.id }
        if store.canCreateFolder(in: .folder(folder.id), of: profile) {
            Button("New Folder Inside") { store.newFolder(in: .folder(folder.id), of: profile) }
        }
        MoveToMenu(item: .folder(folder), profile: profile)
        Divider()
        Button("Delete Folder", role: .destructive) { confirmDelete() }
    }

    private func clearDropZoneWhenReleased() async {
        guard dropZone != nil else { return }
        while !Task.isCancelled, NSEvent.pressedMouseButtons & 1 != 0 {
            try? await Task.sleep(for: .milliseconds(150))
        }
        if !Task.isCancelled { dropZone = nil }
    }

    private func confirmDelete() {
        let count = BookmarkItem.folder(folder).bookmarks.count
        guard count > 0 else { return store.deleteBookmarkItem(folder.id, in: profile) }
        let alert = NSAlert()
        alert.messageText = "Delete “\(folder.title)”?"
        alert.informativeText = count == 1
            ? "The bookmark in it will be deleted too."
            : "The \(count) bookmarks in it will be deleted too."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete")
        alert.addButton(withTitle: "Cancel")
        if alert.runModal() == .alertFirstButtonReturn {
            store.deleteBookmarkItem(folder.id, in: profile)
        }
    }
}

struct BookmarkRow: View {
    let bookmark: Bookmark
    let profile: Profile
    let container: BookmarkContainer
    let depth: Int
    @Environment(BrowserStore.self) private var store
    @State private var isHovering = false
    @State private var isTargeted = false

    private var tab: BrowserTab? { profile.liveTab(for: bookmark.id) }
    private var isSelected: Bool { tab.map { $0.id == store.selectedTabID(in: profile) } ?? false }
    private var hasLeftPage: Bool { tab?.hasLeft(bookmark) ?? false }
    private var isRenaming: Bool { store.renamingItemID == bookmark.id }

    var body: some View {
        HStack(spacing: 8) {
            FaviconImage(url: bookmark.faviconURL ?? tab?.faviconURL, size: 16)
                .frame(width: 16, height: 16)
            if isRenaming {
                RenameField(text: bookmark.title) { store.rename(bookmark.id, to: $0, in: profile) } onCancel: {
                    store.renamingItemID = nil
                }
            } else {
                Text(bookmark.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .foregroundStyle(.primary)
            }
            Spacer(minLength: 0)
            if let tab { TabMediaIndicator(tab: tab) }
            if isHovering, !isRenaming, tab != nil {
                if hasLeftPage {
                    RowButton(systemName: "arrow.uturn.backward", help: "Back to Bookmarked Page") {
                        store.goToBookmarkedPage(bookmark, in: profile)
                    }
                }
            }
            if !isRenaming {
                ClaudeShareButton(tab: tab, bookmarkID: bookmark.id, profile: profile, isHovering: isHovering)
            }
            if isHovering, !isRenaming, tab != nil {
                // A minus, not ✕: only the open page goes, the bookmark stays (✕ read as deleting it).
                RowButton(systemName: "minus", help: "Close Tab (the bookmark stays)") {
                    store.closeTab(of: bookmark, in: profile)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: SidebarRowMetrics.height)
        .background {
            ConcentricRectangle.concentric(minimum: 8)
                .fill(.primary.opacity(isSelected ? 0.10 : (isHovering ? 0.05 : 0)))
        }
        .claudeWorkingOutline(tab)
        .contentShape(.rect)
        .onTapGesture { if !isRenaming { store.open(bookmark, in: profile) } }
        .onHover { isHovering = $0 }
        .help(bookmark.url.absoluteString)
        .sidebarDraggable(.bookmark(bookmark.id)) {
            DragPreview(title: bookmark.title, iconURL: bookmark.faviconURL)
        }
        .padding(.leading, CGFloat(depth) * indentStep)
        .padding(.vertical, SidebarRowMetrics.gap / 2)
        .dropDestination(for: SidebarDragItem.self) { items, _ in
            store.drop(items, on: .bookmarks(container, before: bookmark.id), in: profile)
        } isTargeted: { isTargeted = $0 }
        .insertionIndicator(isTargeted, edge: .top, gap: SidebarRowMetrics.gap, leading: CGFloat(depth) * indentStep)
        .contextMenu {
            if tab != nil {
                Button("Close Tab") { store.closeTab(of: bookmark, in: profile) }
                if hasLeftPage {
                    Button("Back to Bookmarked Page") { store.goToBookmarkedPage(bookmark, in: profile) }
                    Button("Bookmark Current Page Instead") { store.updateBookmarkToCurrentPage(bookmark, in: profile) }
                }
                Divider()
            }
            Button("Rename…") { store.renamingItemID = bookmark.id }
            CopyLinkButton(url: bookmark.url)
            ClaudeShareBookmarkButton(bookmarkID: bookmark.id, profile: profile)
            Divider()
            Button("Move to Favorites") { store.move(bookmark.id, to: .favorites, before: nil, in: profile) }
            MoveToMenu(item: .bookmark(bookmark), profile: profile)
            Button("Move to Tabs") { store.unpin(bookmark.id, in: profile) }
            Divider()
            Button("Delete Bookmark", role: .destructive) { store.deleteBookmarkItem(bookmark.id, in: profile) }
        }
    }
}

enum FolderDropZone {
    case before, into
}

/// Drops on a folder row. Unlike the other rows it needs the pointer position, to tell
/// "before this folder" (top edge) from "into this folder".
struct FolderDropDelegate: DropDelegate {
    let folderID: UUID
    let profile: Profile
    let store: BrowserStore
    @Binding var zone: FolderDropZone?

    /// Height of the top band that means "before".
    private static let beforeBand: CGFloat = 11

    func validateDrop(info: DropInfo) -> Bool {
        info.hasItemsConforming(to: SidebarDragItem.acceptedTypes)
    }

    func dropEntered(info: DropInfo) {
        zone = zone(at: info.location)
    }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        zone = zone(at: info.location)
        return DropProposal(operation: .move)
    }

    func dropExited(info: DropInfo) {
        zone = nil
    }

    func performDrop(info: DropInfo) -> Bool {
        let target: SidebarDropTarget = zone(at: info.location) == .before
            ? .bookmarks(profile.container(of: folderID) ?? .root, before: folderID)
            : .folder(folderID)
        zone = nil
        guard let provider = info.itemProviders(for: SidebarDragItem.acceptedTypes).first else { return false }
        let store = store, profile = profile
        _ = provider.loadTransferable(type: SidebarDragItem.self) { result in
            guard case .success(let item) = result else { return }
            DispatchQueue.main.async {
                MainActor.assumeIsolated { _ = store.drop([item], on: target, in: profile) }
            }
        }
        return true
    }

    private func zone(at location: CGPoint) -> FolderDropZone {
        location.y < Self.beforeBand ? .before : .into
    }
}

/// The line between bookmarks and tabs. Everything above it is bookmarks, everything
/// below is tabs: its drop zone ends exactly at the line, and dropping there adds to the
/// end of the bookmarks.
struct BookmarkSeparator: View {
    let profile: Profile
    @Environment(BrowserStore.self) private var store
    @State private var isTargeted = false

    var body: some View {
        if !profile.bookmarks.isEmpty {
            VStack(spacing: 0) {
                // Bookmarks' drop zone: the space down to the line.
                VStack(spacing: 0) {
                    Color.clear.frame(height: 10)
                    Rectangle()
                        .fill(.primary.opacity(0.14))
                        .frame(height: 1)
                        .padding(.horizontal, 8)
                }
                .insertionIndicator(isTargeted, edge: .top, gap: SidebarRowMetrics.gap)
                .dropDestination(for: SidebarDragItem.self) { items, _ in
                    store.drop(items, on: .bookmarks(.root, before: nil), in: profile)
                } isTargeted: { isTargeted = $0 }

                // Below the line belongs to the tab list.
                Color.clear.frame(height: 8)
            }
        }
    }
}

// MARK: - Menus

/// "Move to" submenu: the top level and every folder the item may go into.
struct MoveToMenu: View {
    let item: BookmarkItem
    let profile: Profile
    @Environment(BrowserStore.self) private var store

    var body: some View {
        let current = profile.container(of: item.id)
        let targets = FolderChoice.all(in: profile).filter { choice in
            choice.container != current && profile.canPlace(item, in: choice.container)
        }
        if !targets.isEmpty {
            Menu("Move to Folder") {
                ForEach(targets) { choice in
                    Button(choice.title) { store.move(item.id, to: choice.container, before: nil, in: profile) }
                }
            }
        }
    }
}

/// "Add to Folder" submenu for a tab.
struct AddToFolderMenu: View {
    let tab: BrowserTab
    let profile: Profile
    @Environment(BrowserStore.self) private var store

    var body: some View {
        let folders = FolderChoice.all(in: profile).filter { $0.container != .root }
        if !folders.isEmpty {
            Menu("Add to Folder") {
                ForEach(folders) { choice in
                    Button(choice.title) { store.pin(tab, to: choice.container) }
                }
            }
        }
    }
}

/// A place in the tree to offer in a menu, titled with its path ("Work › Docs").
struct FolderChoice: Identifiable {
    let container: BookmarkContainer
    let title: String
    var id: BookmarkContainer { container }

    @MainActor
    static func all(in profile: Profile) -> [FolderChoice] {
        var choices = [FolderChoice(container: .root, title: "Bookmarks")]
        for case .folder(let folder) in profile.bookmarks {
            choices.append(FolderChoice(container: .folder(folder.id), title: folder.title))
            for case .folder(let child) in folder.items {
                choices.append(FolderChoice(container: .folder(child.id), title: "\(folder.title) › \(child.title)"))
            }
        }
        return choices
    }
}

struct CopyLinkButton: View {
    let url: URL

    var body: some View {
        Button("Copy Link") {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(url.absoluteString, forType: .string)
        }
    }
}

// MARK: - Pieces

enum SidebarRowMetrics {
    static let height: CGFloat = 34
    /// Space between rows. It belongs to the rows (as padding) so drops never fall between them.
    static let gap: CGFloat = 2
}

/// Small hover button at the end of a row (close, back to bookmarked page).
/// Pointing at it lights a small rounded square behind the icon.
struct RowButton: View {
    let systemName: String
    let help: String
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(isHovering ? .primary : .secondary)
                .frame(width: 20, height: 20)
                .background {
                    ConcentricRectangle.concentric(minimum: 5)
                        .fill(.primary.opacity(isHovering ? 0.12 : 0))
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help(help)
        .onHover { isHovering = $0 }
        .animation(.easeOut(duration: 0.08), value: isHovering)
    }
}

/// Edits a name in place. Return, Tab and clicking anywhere else commit; Escape cancels.
struct RenameField: NSViewRepresentable {
    let text: String
    let onCommit: (String) -> Void
    let onCancel: () -> Void

    func makeNSView(context: Context) -> NameTextField {
        let field = NameTextField(string: text)
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "Name"
        field.setAccessibilityLabel("Name")
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = field
        field.onFinish = { name in
            if let name { onCommit(name) } else { onCancel() }
        }
        return field
    }

    func updateNSView(_ field: NameTextField, context: Context) {}
}

/// Most of the window (sidebar rows, empty space, toolbar) doesn't take keyboard focus, so
/// clicking there never takes it from the field: the field watches for those clicks itself.
/// It only watches: the click still does what it would have done.
final class NameTextField: NSTextField, NSTextFieldDelegate {
    /// Called once, with the name, or nil when cancelled.
    var onFinish: ((String?) -> Void)?
    private var clickMonitor: Any?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard let window, clickMonitor == nil, onFinish != nil else { return }
        clickMonitor = NSEvent.addLocalMonitorForEvents(
            matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        ) { [weak self] event in
            if let self, !self.isOwnClick(event) { self.finish() }
            return event
        }
        // Another window or app.
        NotificationCenter.default.addObserver(
            self, selector: #selector(windowDidResignKey), name: NSWindow.didResignKeyNotification, object: window
        )
        // Focus after the row has been laid out.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.onFinish != nil else { return }
            self.window?.makeFirstResponder(self)
        }
    }

    /// The row went away (sidebar hidden, folder closed): what was typed is kept.
    override func viewWillMove(toWindow newWindow: NSWindow?) {
        if newWindow == nil, let onFinish {
            // Not in the middle of the view update that removes it.
            self.onFinish = { name in DispatchQueue.main.async { onFinish(name) } }
            finish()
        }
        super.viewWillMove(toWindow: newWindow)
    }

    @objc private func windowDidResignKey() { finish() }

    func controlTextDidEndEditing(_ notification: Notification) {
        finish(editor: notification.userInfo?["NSFieldEditor"] as? NSTextView)
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
        switch selector {
        case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)),
             #selector(NSResponder.insertBacktab(_:)):
            finish()
        case #selector(NSResponder.cancelOperation(_:)):
            finish(cancelled: true)
        default:
            return false
        }
        return true
    }

    /// In the field, or just above or below it in its row.
    private func isOwnClick(_ event: NSEvent) -> Bool {
        event.window === window
            && bounds.insetBy(dx: 0, dy: -SidebarRowMetrics.height / 4).contains(convert(event.locationInWindow, from: nil))
    }

    private func finish(cancelled: Bool = false, editor ending: NSTextView? = nil) {
        guard let onFinish else { return }
        self.onFinish = nil
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
        NotificationCenter.default.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)

        let editor = ending ?? currentEditor() as? NSTextView
        // The editor's text includes a letter still being composed (Korean, Japanese…). It is
        // kept as it stands, and the input method drops its copy so it can't add it again.
        let name = editor?.string ?? stringValue
        if let editor, editor.hasMarkedText() {
            editor.unmarkText()
            editor.inputContext?.discardMarkedText()
        }
        // Not when the focus is already on its way elsewhere.
        if ending == nil, let editor, window?.firstResponder === editor { window?.makeFirstResponder(nil) }
        onFinish(cancelled ? nil : name)
    }
}

/// What follows the pointer while dragging a sidebar item.
struct DragPreview: View {
    let title: String
    var iconURL: URL?
    var symbol: String?

    var body: some View {
        HStack(spacing: 6) {
            if let symbol {
                Image(systemName: symbol).font(.system(size: 12))
            } else {
                FaviconImage(url: iconURL, size: 14).frame(width: 14, height: 14)
            }
            Text(title).font(.system(size: 12)).lineLimit(1)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
        .frame(maxWidth: 200)
        .background(.regularMaterial, in: .capsule)
    }
}

/// A site icon, or a globe when there is none (yet).
struct FaviconImage: View {
    let url: URL?
    var size: CGFloat = 16
    var placeholder = "globe"
    /// The icon loaded for `url` (kept with its address, so a row that now shows another
    /// site never shows the previous site's icon).
    @State private var loaded: (url: URL, image: NSImage)?

    var body: some View {
        if let url {
            Group {
                if let image = image(for: url) {
                    Image(nsImage: image).resizable().interpolation(.high).scaledToFit()
                } else {
                    fallback
                }
            }
            .clipShape(.rect(cornerRadius: size * 0.2))
            .task(id: url) {
                guard FaviconLoader.shared.cached(url) == nil else { return }
                if let image = await FaviconLoader.shared.image(for: url) {
                    loaded = (url, image)
                }
            }
        } else {
            fallback
        }
    }

    private func image(for url: URL) -> NSImage? {
        if let loaded, loaded.url == url { return loaded.image }
        return FaviconLoader.shared.cached(url)
    }

    private var fallback: some View {
        Image(systemName: placeholder)
            .font(.system(size: size * 0.75))
            .foregroundStyle(.tertiary)
    }
}

/// Loads site icons once and keeps them in memory: rows that are redrawn or rebuilt (the
/// sidebar, the history list) don't fetch them again. Nothing goes to disk and no cookies
/// are sent or kept, so icons seen in private windows leave no trace.
@MainActor
final class FaviconLoader {
    static let shared = FaviconLoader()

    private let session: URLSession
    private let images = NSCache<NSURL, NSImage>()
    /// Addresses with no usable icon, not asked again this session.
    private let misses = NSCache<NSURL, NSNumber>()
    /// One request per address, however many rows wait for it.
    private var inFlight: [URL: Task<NSImage?, Never>] = [:]

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.timeoutIntervalForRequest = 15
        session = URLSession(configuration: configuration)
        images.countLimit = 600
        misses.countLimit = 2000
    }

    func cached(_ url: URL) -> NSImage? {
        images.object(forKey: url as NSURL)
    }

    func image(for url: URL) async -> NSImage? {
        if let image = cached(url) { return image }
        if misses.object(forKey: url as NSURL) != nil { return nil }
        if let task = inFlight[url] { return await task.value }
        let session = session
        let task = Task { () -> NSImage? in
            let data = await Task.detached { () -> Data? in
                guard let (data, response) = try? await session.data(from: url) else { return nil }
                if let http = response as? HTTPURLResponse, !(200..<300).contains(http.statusCode) { return nil }
                return data
            }.value
            guard let data, let image = NSImage(data: data), image.isValid,
                  image.size.width > 0, image.size.height > 0 else { return nil }
            return image
        }
        inFlight[url] = task
        let image = await task.value
        inFlight[url] = nil
        if let image {
            images.setObject(image, forKey: url as NSURL)
        } else {
            misses.setObject(true, forKey: url as NSURL)
        }
        return image
    }
}

// MARK: - Drag helpers

extension View {
    /// Makes a sidebar item draggable. Nothing in the sidebar changes shape while
    /// dragging, so the rows stay exactly where the pointer expects them.
    /// `item` is evaluated when a drag starts (not on every redraw), so it can also note
    /// the start of the drag (see TabDragOut).
    func sidebarDraggable<Preview: View>(_ item: @autoclosure @escaping () -> SidebarDragItem, @ViewBuilder preview: () -> Preview) -> some View {
        draggable(item(), preview: preview)
    }

    /// The line showing where a dragged item would land: above a row, or left of a tile.
    /// It sits in the middle of the gap before the item.
    func insertionIndicator(_ isActive: Bool, edge: Edge, gap: CGFloat, leading: CGFloat = 0) -> some View {
        overlay(alignment: edge == .leading ? .leading : .top) {
            if isActive {
                Capsule()
                    .fill(Color.accentColor)
                    .frame(width: edge == .leading ? 2 : nil, height: edge == .leading ? nil : 2)
                    .padding(edge == .leading ? .vertical : .horizontal, 4)
                    .padding(.leading, edge == .leading ? 0 : leading)
                    .offset(x: edge == .leading ? -gap / 2 - 1 : 0, y: edge == .leading ? 0 : -1)
                    .allowsHitTesting(false)
            }
        }
    }
}
