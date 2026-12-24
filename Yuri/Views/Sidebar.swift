import SwiftUI

struct Sidebar: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            SidebarHeader()
                .padding(.horizontal, 6)

            // Each profile's tabs on its own page; swipe sideways to switch.
            ProfilePager()

            VStack(spacing: 4) {
                UpdateRow()
                NewTabButton()
                if store.isPrivate {
                    PrivateBadge()
                } else {
                    ProfileSwitcher()
                }
            }
            .padding(.horizontal, 6)
        }
        .padding(.top, 6)
        .padding(.bottom, 8)
        // Empty sidebar space does not move the window (it got in the way); only the top
        // row with the traffic lights does, like a title bar.
    }
}

/// Top row of the sidebar, aligned with the traffic lights.
struct SidebarHeader: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        HStack(spacing: 2) {
            Spacer(minLength: 72)
            IconButton(systemName: "sidebar.left", help: "Toggle Sidebar (⌃⌘S)") {
                store.toggleSidebar()
            }
        }
        .frame(height: 32)
        // The title-bar row: drags the window, double-click zooms it.
        .background(WindowDragArea().padding(.horizontal, -6).padding(.top, -6))
    }
}

/// Bar above the page: one glass capsule, exactly as wide as the page card,
/// holding the navigation buttons and the address field.
struct TopBar: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        AddressField {
            NavigationButtons()
        }
    }
}

struct NavigationButtons: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        let tab = store.selectedTab
        HStack(spacing: 0) {
            if !store.isSidebarVisible {
                IconButton(systemName: "sidebar.left", help: "Toggle Sidebar (⌃⌘S)") {
                    store.toggleSidebar()
                }
            }
            HistoryNavigationButton(direction: .back, tab: tab)
                .disabled(!(tab?.canGoBack ?? false))
            HistoryNavigationButton(direction: .forward, tab: tab)
                .disabled(!(tab?.canGoForward ?? false))
            IconButton(systemName: tab?.isLoading == true ? "xmark" : "arrow.clockwise", help: "Reload (⌘R)") {
                tab?.reload()
            }
            .disabled(tab?.hasContent != true)
        }
    }
}

struct IconButton: View {
    let systemName: String
    let help: String
    /// Full-strength symbol (for bars over the page, where the faint one is hard to see).
    var emphasized = false
    let action: () -> Void
    @State private var isHovering = false
    @Environment(\.isEnabled) private var isEnabled

    var body: some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 26)
                .background {
                    ConcentricRectangle.concentric(minimum: 6)
                        .fill(.primary.opacity(isHovering && isEnabled ? 0.08 : 0))
                }
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .foregroundStyle(isEnabled ? (emphasized ? .primary : .secondary) : .quaternary)
        .help(help)
        .onHover { isHovering = $0 }
    }
}

struct NewTabButton: View {
    @Environment(BrowserStore.self) private var store
    @State private var isHovering = false

    var body: some View {
        Button {
            store.presentCommandBar()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "plus")
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 16)
                Text("New Tab")
                    .font(.system(size: 13))
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 8)
            .frame(height: 32)
            .foregroundStyle(.primary)
            .background {
                ConcentricRectangle.concentric(minimum: 8)
                    .fill(.primary.opacity(isHovering ? 0.06 : 0))
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .help("New Tab (⌘T)")
        .onHover { isHovering = $0 }
    }
}
