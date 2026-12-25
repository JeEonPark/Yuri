import SwiftUI

extension FocusedValues {
    /// The store of the focused browser window, for the menus.
    @Entry var browserStore: BrowserStore?
}

struct BrowserWindow: View {
    /// The last session's other windows are reopened once per launch.
    @MainActor private static var didReopenWindows = false
    @Environment(BrowserStore.self) private var store
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    @State private var isPeeking = false
    @State private var window: NSWindow?
    @State private var trafficLights: TrafficLightPositioner?
    @State private var windowCornerRadius = WindowMetrics.fallbackCornerRadius

    static let sidebarWidth: CGFloat = 248
    static let gutter: CGFloat = 8

    var body: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 0) {
                if store.isSidebarVisible {
                    // A glass pane inset like the page card, concentric with the window
                    // corner; same surface as the address bar.
                    Sidebar()
                        .frame(width: Self.sidebarWidth - Self.gutter)
                        // Rows and buttons inside are concentric with the pane.
                        .containerShape(WindowMetrics.paneContainer)
                        .background(GlassSurface(tint: store.activeProfile.tint.color, strength: store.activeProfile.colorStrength))
                        // Empty space inside the pane does nothing (only its top row drags).
                        .background(WindowDragBlocker())
                        .padding(.vertical, Self.gutter)
                        .padding(.leading, Self.gutter)
                        .transition(.move(edge: .leading).combined(with: .opacity))
                }
                VStack(spacing: Self.gutter) {
                    TopBar()
                        .zIndex(1) // keeps the suggestion row above the page
                    ContentCard()
                        .background(WindowDragBlocker())
                }
                // The top bar and page card are concentric with the window corner.
                .padding(.top, Self.gutter)
                .padding(.bottom, Self.gutter)
                .padding(.trailing, Self.gutter)
                .padding(.leading, Self.gutter)
                // The gutters around the top bar and the page move the window.
                .background(WindowDragArea())
            }

            if !store.isSidebarVisible {
                peekLayer
            }

            if store.webAuthn.session != nil {
                WebAuthnSheet(leadingInset: store.isSidebarVisible ? Self.sidebarWidth + Self.gutter : 0)
                    .transition(.opacity)
                    .zIndex(3)
            }

            if store.isHistoryPresented {
                HistoryPanel(leadingInset: store.isSidebarVisible ? Self.sidebarWidth + Self.gutter : 0)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                    .zIndex(2)
            }

            if store.isCommandBarPresented {
                CommandBar(leadingInset: store.isSidebarVisible ? Self.sidebarWidth + Self.gutter : 0)
                    .transition(.opacity.combined(with: .scale(scale: 0.98, anchor: .top)))
                    .zIndex(2)
            }
        }
        .background {
            ZStack {
                GlassWindowBackground(
                    tint: store.activeProfile.tint.color, glass: store.activeProfile.glass,
                    colorStrength: store.activeProfile.colorStrength, blur: store.activeProfile.blur
                )
                    .animation(.smooth(duration: 0.18), value: store.activeProfileID)
                // Every gutter around the panes moves the window, up to the very edge.
                WindowDragArea()
            }
        }
        // The outermost container: the window's real corner. Everything inside resolves
        // its concentric corners against this.
        .containerShape(.rect(cornerRadius: windowCornerRadius, style: .continuous))
        .background(WindowAccessor { window = $0 })
        .ignoresSafeArea()
        .onChange(of: store.isSidebarVisible, initial: true) { updateWindowButtons() }
        .onChange(of: isPeeking) { updateWindowButtons() }
        // Another tab or profile chosen (in the sidebar) while ⌘T is open: the palette goes.
        .onChange(of: store.selectedTabID) { store.dismissCommandBar() }
        .onChange(of: store.activeProfileID) { store.dismissCommandBar() }
        // Shown for good: the peek is over (it would come back the next time it hides).
        .onChange(of: store.isSidebarVisible) { if store.isSidebarVisible { isPeeking = false } }
        .focusedSceneValue(\.browserStore, store)
        .onAppear {
            store.openSettings = { openSettings() }
            WindowOpener.openWindow = openWindow
            // Links from other apps that arrived while Yuri was starting.
            ExternalLinks.flush()
            // The other windows that were open when Yuri quit come back with the main one.
            if store.primary == nil, !store.isPrivate, !Self.didReopenWindows {
                Self.didReopenWindows = true
                for id in store.windowsToReopen { WindowOpener.openNewWindow(id: id) }
                if Welcome.takeFirstLaunch() { openWindow(id: Welcome.windowID) }
            }
        }
        .onDisappear {
            // The main window closed while ⌘N windows stay: its pages may show in them now.
            guard store.primary == nil, !store.isPrivate, store.window?.isMiniaturized != true else { return }
            store.handOffPictureInPicture(from: store.selectedTab, to: nil)
            for tab in store.profiles.flatMap(\.tabs) where tab.displayWindowID == store.windowID {
                tab.displayWindowID = nil
            }
        }
        // If the app framework delivers a link to this scene instead of the Apple Event handler.
        .onOpenURL { url in
            if !store.isPrivate { ExternalLinks.open(url) }
        }
        .onChange(of: window) {
            if let window {
                store.window = window
                trafficLights = TrafficLightPositioner(window: window)
                windowCornerRadius = WindowMetrics.cornerRadius(of: window)
                WindowMetrics.current = windowCornerRadius
            }
            updateWindowButtons()
            // AppKit focuses the first text field on launch; start with the page instead,
            // so typing right after launch does not land in the address bar.
            DispatchQueue.main.async {
                window?.makeFirstResponder(store.selectedTab?.loadedWebView)
            }
        }
    }

    /// When the sidebar is hidden, hovering the left edge floats it over the page.
    @ViewBuilder
    private var peekLayer: some View {
        Color.clear
            .frame(width: 8)
            .frame(maxHeight: .infinity)
            .contentShape(.rect)
            .onHover { hovering in
                if hovering {
                    withAnimation(.smooth(duration: 0.2)) { isPeeking = true }
                }
            }

        if isPeeking {
            Sidebar()
                .frame(width: Self.sidebarWidth)
                .background(.thickMaterial, in: .windowConcentric)
                .shadow(color: .black.opacity(0.25), radius: 20, y: 6)
                .padding(Self.gutter)
                .onHover { hovering in
                    if !hovering {
                        withAnimation(.smooth(duration: 0.2)) { isPeeking = false }
                    }
                }
                .transition(.move(edge: .leading).combined(with: .opacity))
        }
    }

    /// The traffic lights belong to the sidebar: they slide and fade with it.
    private func updateWindowButtons() {
        trafficLights?.setVisible(store.isSidebarVisible || isPeeking, animated: window != nil)
    }
}

/// The page area: a rounded sheet that sits on the glass.
struct ContentCard: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        ZStack(alignment: .top) {
            // A page can be in one window at a time (Arc does the same).
            if let tab = store.selectedTab, tab.hasContent, let other = store.windowShowing(tab) {
                OpenElsewhere(tab: tab, window: other)
            } else {
                // The start page too: every change of page is made in one place, the same way.
                WebContainer(tab: store.selectedTab.flatMap { $0.hasContent ? $0 : nil }, store: store)
            }

            if let toast = store.toast {
                ToastView(text: toast)
                    .padding(.top, 12)
                    .transition(.opacity)
            }
        }
        .overlay(alignment: .topTrailing) {
            if store.find.isVisible, store.selectedTab?.hasContent == true {
                FindBar(find: store.find)
                    .padding(10)
            }
        }
        .overlay {
            // Claude working in this tab: outline, cursor and Stop (see AutomationOverlay).
            if let tab = store.selectedTab, tab.hasContent, store.windowShowing(tab) == nil {
                AutomationOverlay(tab: tab)
            }
        }
        .overlay(alignment: .bottom) {
            if let tab = store.selectedTab, tab.hasContent { WebStoreBar(tab: tab) }
        }
        .permissionPrompt(for: store.selectedTab?.hasContent == true ? store.selectedTab : nil)
        .overlay(alignment: .bottomLeading) { LinkStatusBubble(tab: store.selectedTab) }
        .pageTranslation(for: store.selectedTab)
        .onChange(of: store.selectedTabID) { store.find.tabDidChange() }
        // The page shows here unless another window has it on screen.
        .onAppear(perform: claimPage)
        .onChange(of: store.selectedTabID) { claimPage() }
        .onChange(of: store.selectedTab.map { store.windowShowing($0) == nil }) { claimPage() }
        .background(Color(nsColor: .windowBackgroundColor))
        .clipShape(.windowConcentric)
        // No shadow: a shadow on window-sized, changing content forced SwiftUI to allocate
        // a large new render surface whenever the page changed (measured as the hitch on
        // the first profile switch).
    }
}

extension ContentCard {
    private func claimPage() {
        if let tab = store.selectedTab, tab.hasContent { store.claimDisplay(of: tab) }
    }
}

/// In place of a page that another window shows right now.
struct OpenElsewhere: View {
    let tab: BrowserTab
    let window: BrowserStore
    @Environment(BrowserStore.self) private var store

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "macwindow.on.rectangle")
                .font(.system(size: 30, weight: .light))
                .foregroundStyle(.tertiary)
            Text("This tab is open in another window")
                .font(.system(size: 15, weight: .medium))
            Text(tab.displayTitle)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(maxWidth: 360)
            HStack(spacing: 10) {
                Button("Go to That Window") {
                    window.window?.makeKeyAndOrderFront(nil)
                }
                Button("Show Here") { store.showHere(tab) }
                    .keyboardShortcut(.defaultAction)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

struct StartPage: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        VStack(spacing: 10) {
            Text("Yuri")
                .font(.system(size: 44, weight: .light, design: .rounded))
                .foregroundStyle(.tertiary)
            Button {
                store.presentCommandBar()
            } label: {
                Text("⌘T  Search or enter address")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
