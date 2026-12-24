import SwiftUI

struct TabRow: View {
    let tab: BrowserTab
    @Environment(BrowserStore.self) private var store
    @State private var isHovering = false
    @State private var isTargeted = false

    private var isSelected: Bool { tab.profile.map { store.selectedTabID(in: $0) == tab.id } ?? false }

    var body: some View {
        HStack(spacing: 8) {
            Favicon(tab: tab)
                .frame(width: 16, height: 16)
            Text(tab.displayTitle)
                .font(.system(size: 13))
                .lineLimit(1)
                // Every row's name reads clearly; the selected one stands out by its fill.
                .foregroundStyle(.primary)
            Spacer(minLength: 0)
            TabMediaIndicator(tab: tab)
            ClaudeShareButton(tab: tab, profile: tab.profile, isHovering: isHovering)
            if isHovering {
                RowButton(systemName: "xmark", help: "Close Tab (⌘W)") {
                    store.close(tab)
                }
            }
        }
        .padding(.horizontal, 8)
        .frame(height: SidebarRowMetrics.height)
        // Selection is a soft translucent fill, no border.
        .background {
            ConcentricRectangle.concentric(minimum: 8)
                .fill(.primary.opacity(isSelected ? 0.10 : (isHovering ? 0.05 : 0)))
        }
        .claudeWorkingOutline(tab)
        .contentShape(.rect)
        .onTapGesture { store.select(tab) }
        .onHover { isHovering = $0 }
        .sidebarDraggable({ TabDragOut.began(tab: tab.id, in: store); return SidebarDragItem.tab(tab.id) }()) {
            DragPreview(title: tab.displayTitle, iconURL: tab.faviconURL)
        }
        .padding(.vertical, SidebarRowMetrics.gap / 2)
        .dropDestination(for: SidebarDragItem.self) { items, _ in
            guard let profile = tab.profile else { return false }
            return store.drop(items, on: .tabs(before: tab.id), in: profile)
        } isTargeted: { isTargeted = $0 }
        .insertionIndicator(isTargeted, edge: .top, gap: SidebarRowMetrics.gap)
        .contextMenu {
            if tab.hasContent, let profile = tab.profile {
                Button("Add to Favorites") { store.pin(tab, to: .favorites) }
                Button("Add to Bookmarks") { store.pin(tab, to: .root) }
                AddToFolderMenu(tab: tab, profile: profile)
                Divider()
            }
            Button("Duplicate Tab") { store.duplicate(tab) }
            if tab.isPlayingAudio || tab.isMuted {
                Button(tab.isMuted ? "Unmute Tab" : "Mute Tab") { tab.toggleMute() }
            }
            if tab.canTogglePictureInPicture {
                Button("Picture in Picture") { tab.togglePictureInPicture() }
            }
            if let url = tab.url {
                CopyLinkButton(url: url)
            }
            ClaudeShareTabButton(tab: tab)
            Divider()
            Button("Close Tab") { store.close(tab) }
        }
    }
}

struct Favicon: View {
    let tab: BrowserTab

    var body: some View {
        FaviconImage(url: tab.faviconURL, size: 16, placeholder: tab.hasContent ? "globe" : "sparkle")
    }
}
