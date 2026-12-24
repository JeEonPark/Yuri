import Foundation
import Observation
import CoreTransferable
import UniformTypeIdentifiers

/// A saved page in the sidebar: a Favorites tile or a bookmark row.
/// Opening it gives it a live tab that stays with it (outside the tab list) until closed.
@MainActor
@Observable
final class Bookmark: Identifiable {
    let id: UUID
    var title: String
    var url: URL
    var faviconURL: URL?

    init(id: UUID = UUID(), title: String, url: URL, faviconURL: URL? = nil) {
        self.id = id
        self.title = title
        self.url = url
        self.faviconURL = faviconURL
    }
}

/// A folder of bookmarks. Folders nest one level deep: a top-level folder may hold
/// folders, but those hold only bookmarks.
@MainActor
@Observable
final class BookmarkFolder: Identifiable {
    /// Deepest folder level: 1 = top-level folder, 2 = folder inside a folder.
    static let maxLevel = 2

    let id: UUID
    var title: String
    var isExpanded: Bool
    var items: [BookmarkItem]

    init(id: UUID = UUID(), title: String, isExpanded: Bool = true, items: [BookmarkItem] = []) {
        self.id = id
        self.title = title
        self.isExpanded = isExpanded
        self.items = items
    }

    var hasSubfolders: Bool {
        items.contains { $0.folder != nil }
    }
}

@MainActor
enum BookmarkItem: Identifiable {
    case bookmark(Bookmark)
    case folder(BookmarkFolder)

    nonisolated var id: UUID {
        switch self {
        case .bookmark(let bookmark): bookmark.id
        case .folder(let folder): folder.id
        }
    }

    var bookmark: Bookmark? {
        if case .bookmark(let bookmark) = self { bookmark } else { nil }
    }

    var folder: BookmarkFolder? {
        if case .folder(let folder) = self { folder } else { nil }
    }

    /// The bookmarks in this item, depth-first.
    var bookmarks: [Bookmark] {
        switch self {
        case .bookmark(let bookmark): [bookmark]
        case .folder(let folder): folder.items.flatMap(\.bookmarks)
        }
    }

    /// This item's folders (itself included), depth-first.
    var folders: [BookmarkFolder] {
        guard case .folder(let folder) = self else { return [] }
        return [folder] + folder.items.flatMap(\.folders)
    }
}

/// Where a bookmark item lives.
enum BookmarkContainer: Hashable {
    /// The tile grid at the top of the sidebar (bookmarks only, no folders).
    case favorites
    /// The top level of the bookmark tree.
    case root
    case folder(UUID)
}

// MARK: - Profile's bookmarks

extension Profile {
    /// The tab a bookmark has open, if any.
    func liveTab(for bookmarkID: UUID) -> BrowserTab? {
        tabs.first { $0.bookmarkID == bookmarkID }
    }

    /// Tabs that belong to no bookmark: the ones listed under the bookmarks.
    var looseTabs: [BrowserTab] {
        tabs.filter { $0.bookmarkID == nil }
    }

    /// Every bookmark in sidebar order: Favorites, then the tree depth-first.
    var allBookmarks: [Bookmark] {
        favorites + bookmarks.flatMap(\.bookmarks)
    }

    var allFolders: [BookmarkFolder] {
        bookmarks.flatMap(\.folders)
    }

    /// Open tabs in the order the sidebar shows them; used by ⌘1–9, ⌃Tab and when closing a tab.
    /// Tabs hidden in a closed folder don't count (a closed folder only shows its current tab).
    /// `selected`: the window's current tab, shown under its folder even when the folder is closed.
    func tabsInSidebarOrder(selected: UUID?) -> [BrowserTab] {
        (favorites + bookmarks.flatMap { visibleBookmarks(in: $0, selected: selected) }).compactMap { liveTab(for: $0.id) } + looseTabs
    }

    /// The bookmarks of an item that the sidebar shows.
    private func visibleBookmarks(in item: BookmarkItem, selected: UUID?) -> [Bookmark] {
        switch item {
        case .bookmark(let bookmark):
            return [bookmark]
        case .folder(let folder) where folder.isExpanded:
            return folder.items.flatMap { visibleBookmarks(in: $0, selected: selected) }
        case .folder:
            return item.bookmarks.filter { liveTab(for: $0.id).map { $0.id == selected } ?? false }
        }
    }

    func bookmark(withID id: UUID) -> Bookmark? {
        allBookmarks.first { $0.id == id }
    }

    func folder(withID id: UUID) -> BookmarkFolder? {
        allFolders.first { $0.id == id }
    }

    func item(withID id: UUID) -> BookmarkItem? {
        if let favorite = favorites.first(where: { $0.id == id }) { return .bookmark(favorite) }
        if let folder = folder(withID: id) { return .folder(folder) }
        if let bookmark = bookmark(withID: id) { return .bookmark(bookmark) }
        return nil
    }

    /// The container that directly holds `id`.
    func container(of id: UUID) -> BookmarkContainer? {
        if favorites.contains(where: { $0.id == id }) { return .favorites }
        if bookmarks.contains(where: { $0.id == id }) { return .root }
        return allFolders.first { folder in folder.items.contains { $0.id == id } }.map { .folder($0.id) }
    }

    /// Folder level of a container: the tree's top level is 0, a top-level folder 1, its subfolders 2.
    func level(of container: BookmarkContainer) -> Int {
        switch container {
        case .favorites, .root: 0
        case .folder(let id): self.container(of: id) == .root ? 1 : 2
        }
    }

    func items(in container: BookmarkContainer) -> [BookmarkItem] {
        switch container {
        case .favorites: favorites.map { .bookmark($0) }
        case .root: bookmarks
        case .folder(let id): folder(withID: id)?.items ?? []
        }
    }

    private func setItems(_ items: [BookmarkItem], in container: BookmarkContainer) {
        switch container {
        case .favorites: favorites = items.compactMap(\.bookmark)
        case .root: bookmarks = items
        case .folder(let id): folder(withID: id)?.items = items
        }
    }

    /// Whether `item` may go into `container` without breaking the two-level folder limit.
    func canPlace(_ item: BookmarkItem, in container: BookmarkContainer) -> Bool {
        switch (item, container) {
        case (.bookmark, .favorites), (.bookmark, .root):
            return true
        case (.bookmark, .folder(let id)):
            return folder(withID: id) != nil
        case (.folder, .favorites):
            return false
        case (.folder(let moving), _):
            if case .folder(let id) = container {
                // Not into itself or anything inside it.
                guard folder(withID: id) != nil, !item.folders.contains(where: { $0.id == id }) else { return false }
            }
            let deepest = level(of: container) + 1 + (moving.hasSubfolders ? 1 : 0)
            return deepest <= BookmarkFolder.maxLevel
        }
    }

    /// Removes an item from wherever it is and returns it.
    @discardableResult
    func detach(_ id: UUID) -> BookmarkItem? {
        guard let container = container(of: id) else { return nil }
        var list = items(in: container)
        guard let index = list.firstIndex(where: { $0.id == id }) else { return nil }
        let item = list.remove(at: index)
        setItems(list, in: container)
        return item
    }

    /// Inserts before the item `before` (at the end when it is nil or not in the container).
    func insert(_ item: BookmarkItem, into container: BookmarkContainer, before: UUID?) {
        var list = items(in: container)
        let index = before.flatMap { id in list.firstIndex { $0.id == id } } ?? list.count
        list.insert(item, at: index)
        setItems(list, in: container)
    }
}

// MARK: - Persistence

extension BookmarkItem {
    var saved: SavedBookmarkNode {
        switch self {
        case .bookmark(let bookmark):
            SavedBookmarkNode(id: bookmark.id, title: bookmark.title, url: bookmark.url, faviconURL: bookmark.faviconURL)
        case .folder(let folder):
            SavedBookmarkNode(id: folder.id, title: folder.title, items: folder.items.map(\.saved), isExpanded: folder.isExpanded)
        }
    }

    /// Rebuilds saved items at a folder level (0 = top level). Folders that would sit
    /// deeper than allowed are dissolved into their parent, so nothing is lost.
    static func restore(_ nodes: [SavedBookmarkNode], level: Int = 0) -> [BookmarkItem] {
        nodes.flatMap { node -> [BookmarkItem] in
            if let children = node.items {
                let items = restore(children, level: level + 1)
                guard level < BookmarkFolder.maxLevel else { return items }
                return [.folder(BookmarkFolder(id: node.id, title: node.title, isExpanded: node.isExpanded ?? true, items: items))]
            }
            guard let url = node.url else { return [] }
            return [.bookmark(Bookmark(id: node.id, title: node.title, url: url, faviconURL: node.faviconURL))]
        }
    }
}

// MARK: - Drag and drop

extension UTType {
    /// A tab, bookmark or folder dragged within the sidebar.
    static let yuriSidebarItem = UTType(exportedAs: "app.yuri.sidebar-item")
}

/// What can be dragged around the sidebar, or dropped onto it from elsewhere.
enum SidebarDragItem: Codable, Transferable {
    case tab(UUID)
    /// A Favorites tile or a bookmark row.
    case bookmark(UUID)
    case folder(UUID)
    /// A link from outside the sidebar (e.g. dragged out of a page).
    case link(URL)

    /// Types a sidebar drop accepts: Yuri's own items and links.
    static let acceptedTypes: [UTType] = [.yuriSidebarItem, .url]

    static var transferRepresentation: some TransferRepresentation {
        CodableRepresentation(contentType: .yuriSidebarItem)
        ProxyRepresentation(importing: { (url: URL) in SidebarDragItem.link(url) })
    }
}

/// Where a drag was dropped in the sidebar.
enum SidebarDropTarget {
    /// Into the Favorites grid, before a tile (or at the end).
    case favorites(before: UUID?)
    /// Into the bookmark tree, before an item (or at the end of the container).
    case bookmarks(BookmarkContainer, before: UUID?)
    /// Onto a folder row: into the folder, or next to it when it can't take the item.
    case folder(UUID)
    /// Into the tab list, before a tab (or at the end).
    case tabs(before: UUID?)
}
