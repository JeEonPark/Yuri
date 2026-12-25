import SwiftUI

/// Favorites and bookmarks, Arc style: a bookmark is a page that keeps a place in the sidebar.
/// Opening it gives it a live tab that stays with it; closing that tab only unloads it.
extension BrowserStore {
    // MARK: - Opening

    /// Takes in a tab made elsewhere (a mini window's page) as a tab of its profile.
    func adopt(_ tab: BrowserTab) {
        let profile = tab.profile ?? activeProfile
        guard !profile.tabs.contains(where: { $0 === tab }) else { return select(tab) }
        profile.tabs.append(tab)
        extensions.tabOpened(tab)
        select(tab)
    }

    func open(_ bookmark: Bookmark, in profile: Profile) {
        if let tab = profile.liveTab(for: bookmark.id) {
            return select(tab)
        }
        let tab = BrowserTab(
            store: self, profile: profile, url: bookmark.url,
            title: bookmark.title, faviconURL: bookmark.faviconURL
        )
        tab.bookmarkID = bookmark.id
        tab.isLoadingBookmarkPage = true
        profile.tabs.append(tab)
        extensions.tabOpened(tab)
        select(tab)
    }

    /// Unloads the bookmark's tab; the bookmark stays.
    func closeTab(of bookmark: Bookmark, in profile: Profile) {
        if let tab = profile.liveTab(for: bookmark.id) {
            close(tab)
        }
    }

    /// Takes the bookmark's tab back to the bookmarked page.
    func goToBookmarkedPage(_ bookmark: Bookmark, in profile: Profile) {
        guard let tab = profile.liveTab(for: bookmark.id) else { return open(bookmark, in: profile) }
        tab.bookmarkLandingURL = nil
        tab.isLoadingBookmarkPage = true
        tab.load(bookmark.url)
        select(tab)
    }

    /// Makes the page the bookmark's tab is on now the bookmarked page.
    func updateBookmarkToCurrentPage(_ bookmark: Bookmark, in profile: Profile) {
        guard let tab = profile.liveTab(for: bookmark.id), let url = tab.url else { return }
        bookmark.url = url
        bookmark.faviconURL = tab.faviconURL ?? bookmark.faviconURL
        tab.bookmarkLandingURL = url
        scheduleSave()
    }

    // MARK: - Pinning tabs

    /// Pins a tab: the tab itself moves into Favorites or the bookmark tree and keeps its page.
    func pin(_ tab: BrowserTab, to container: BookmarkContainer, before: UUID? = nil) {
        guard let profile = tab.profile, let url = tab.url else { return }
        if let bookmarkID = tab.bookmarkID {
            move(bookmarkID, to: container, before: before, in: profile)
            return
        }
        let bookmark = Bookmark(title: tab.displayTitle, url: url, faviconURL: tab.faviconURL)
        let item = BookmarkItem.bookmark(bookmark)
        guard profile.canPlace(item, in: container) else { return }
        profile.insert(item, into: container, before: before)
        expandFolder(of: container, in: profile)
        tab.bookmarkID = bookmark.id
        tab.bookmarkLandingURL = url
        scheduleSave()
    }

    /// ⌘D: bookmarks the current tab, or turns a bookmark's tab back into a plain tab.
    func toggleBookmarkForSelectedTab() {
        if let selectedTab { toggleBookmark(for: selectedTab) }
    }

    func toggleBookmark(for tab: BrowserTab) {
        guard tab.hasContent else { return }
        if let bookmarkID = tab.bookmarkID {
            unpin(bookmarkID, in: tab.profile ?? activeProfile)
        } else {
            pin(tab, to: .root)
        }
    }

    /// Removes a bookmark but keeps its page as a plain tab: its live tab moves to the
    /// tab list, or one is opened for it.
    func unpin(_ bookmarkID: UUID, in profile: Profile, before tabID: UUID? = nil) {
        guard profile.item(withID: bookmarkID)?.bookmark != nil,
              let bookmark = profile.detach(bookmarkID)?.bookmark else { return }
        let tab: BrowserTab
        if let live = profile.liveTab(for: bookmark.id) {
            tab = live
            tab.bookmarkID = nil
            tab.bookmarkLandingURL = nil
        } else {
            tab = BrowserTab(
                store: self, profile: profile, url: bookmark.url,
                title: bookmark.title, faviconURL: bookmark.faviconURL
            )
            profile.tabs.append(tab)
            extensions.tabOpened(tab)
        }
        moveTab(tab, before: tabID, in: profile)
        scheduleSave()
    }

    // MARK: - Organizing

    /// Moves a favorite, bookmark or folder. Returns false when the move isn't allowed
    /// (folders can't go into Favorites or deeper than two levels).
    @discardableResult
    func move(_ id: UUID, to container: BookmarkContainer, before: UUID?, in profile: Profile) -> Bool {
        guard id != before, let item = profile.item(withID: id), profile.canPlace(item, in: container) else { return false }
        profile.detach(id)
        profile.insert(item, into: container, before: before)
        expandFolder(of: container, in: profile)
        scheduleSave()
        return true
    }

    /// Reorders a tab in the tab list (before `target`, or to the end).
    func moveTab(_ tab: BrowserTab, before target: UUID?, in profile: Profile) {
        guard tab.id != target, let index = profile.tabs.firstIndex(where: { $0 === tab }) else { return }
        profile.tabs.remove(at: index)
        let destination = target.flatMap { id in profile.tabs.firstIndex { $0.id == id } } ?? profile.tabs.count
        profile.tabs.insert(tab, at: destination)
        scheduleSave()
    }

    func canCreateFolder(in container: BookmarkContainer, of profile: Profile) -> Bool {
        container != .favorites && profile.level(of: container) < BookmarkFolder.maxLevel
    }

    /// Adds an empty folder and starts editing its name.
    func newFolder(in container: BookmarkContainer = .root, of profile: Profile) {
        guard canCreateFolder(in: container, of: profile) else { return }
        let folder = BookmarkFolder(title: "New Folder")
        profile.insert(.folder(folder), into: container, before: nil)
        expandFolder(of: container, in: profile)
        renamingItemID = folder.id
        scheduleSave()
    }

    func rename(_ id: UUID, to title: String, in profile: Profile) {
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        // Another rename may have started since.
        defer { if renamingItemID == id { renamingItemID = nil } }
        guard !title.isEmpty else { return }
        switch profile.item(withID: id) {
        case .bookmark(let bookmark)?: bookmark.title = title
        case .folder(let folder)?: folder.title = title
        case nil: return
        }
        scheduleSave()
    }

    /// Deletes a favorite, bookmark or folder (with everything in it) and closes their tabs.
    func deleteBookmarkItem(_ id: UUID, in profile: Profile) {
        guard let item = profile.detach(id) else { return }
        for bookmark in item.bookmarks {
            // Forced: the bookmark is already gone, so a tab kept by "Stay" would have no
            // row to show it.
            if let tab = profile.liveTab(for: bookmark.id) { close(tab, force: true) }
        }
        if renamingItemID == id { renamingItemID = nil }
        scheduleSave()
    }

    func toggleFolder(_ folder: BookmarkFolder) {
        withAnimation(.smooth(duration: 0.18)) { folder.isExpanded.toggle() }
        scheduleSave()
    }

    private func expandFolder(of container: BookmarkContainer, in profile: Profile) {
        guard case .folder(let id) = container, let folder = profile.folder(withID: id), !folder.isExpanded else { return }
        withAnimation(.smooth(duration: 0.18)) { folder.isExpanded = true }
    }

    // MARK: - Drag and drop

    /// Handles a drop anywhere in the sidebar. Returns whether it was accepted.
    @discardableResult
    func drop(_ items: [SidebarDragItem], on target: SidebarDropTarget, in profile: Profile) -> Bool {
        guard let item = items.first else { return false }

        switch item {
        case .tab(let id):
            guard let tab = profile.tabs.first(where: { $0.id == id }) else { return false }
            switch target {
            case .tabs(let before):
                if let bookmarkID = tab.bookmarkID {
                    unpin(bookmarkID, in: profile, before: before)
                } else {
                    moveTab(tab, before: before, in: profile)
                }
            case .favorites(let before):
                pin(tab, to: .favorites, before: before)
            case .bookmarks(let container, let before):
                pin(tab, to: container, before: before)
            case .folder(let folderID):
                // A bookmark fits in any folder.
                pin(tab, to: .folder(folderID))
            }
            return true

        case .bookmark(let id), .folder(let id):
            guard let moving = profile.item(withID: id) else { return false }
            switch target {
            case .tabs(let before):
                guard moving.bookmark != nil else { return false }
                unpin(id, in: profile, before: before)
                return true
            case .favorites(let before):
                return move(id, to: .favorites, before: before, in: profile)
            case .bookmarks(let container, let before):
                return move(id, to: container, before: before, in: profile)
            case .folder(let folderID):
                guard folderID != id else { return false }
                let (container, before) = placement(onFolder: folderID, for: moving, in: profile)
                return move(id, to: container, before: before, in: profile)
            }

        case .link(let url):
            guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else { return false }
            switch target {
            case .tabs(let before):
                let tab = newTab(url: url, select: true)
                moveTab(tab, before: before, in: profile)
            case .favorites(let before):
                insertNewBookmark(for: url, into: .favorites, before: before, in: profile)
            case .bookmarks(let container, let before):
                insertNewBookmark(for: url, into: container, before: before, in: profile)
            case .folder(let folderID):
                insertNewBookmark(for: url, into: .folder(folderID), before: nil, in: profile)
            }
            return true
        }
    }

    /// Dropping onto a folder row puts the item inside it; if the folder can't take it
    /// (the two-level limit), it goes right before the folder instead.
    private func placement(onFolder folderID: UUID, for item: BookmarkItem, in profile: Profile) -> (BookmarkContainer, UUID?) {
        if profile.canPlace(item, in: .folder(folderID)) {
            return (.folder(folderID), nil)
        }
        return (profile.container(of: folderID) ?? .root, folderID)
    }

    private func insertNewBookmark(for url: URL, into container: BookmarkContainer, before: UUID?, in profile: Profile) {
        let bookmark = Bookmark(title: url.host() ?? url.absoluteString, url: url)
        guard profile.canPlace(.bookmark(bookmark), in: container) else { return }
        profile.insert(.bookmark(bookmark), into: container, before: before)
        expandFolder(of: container, in: profile)
        scheduleSave()
    }
}
