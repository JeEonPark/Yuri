import SwiftUI

struct AddressField<Leading: View>: View {
    /// Controls shown inside the capsule before the field (navigation buttons).
    @ViewBuilder var leading: Leading
    @Environment(BrowserStore.self) private var store
    @State private var model = OmniboxModel()
    @State private var isFocused = false
    @State private var text = ""
    @State private var isHoveringDropdown = false
    /// Focus left the field while the pointer was over the dropdown (a click is in progress).
    @State private var pendingBlur = false

    private var currentURL: URL? { store.selectedTab?.url }

    /// Shown while not editing: the whole address, as in Chrome (example.com/admin).
    private var displayText: String {
        currentURL.map(Self.displayAddress) ?? ""
    }

    /// The address without "https://" and "www.", decoded so non-Latin addresses read well;
    /// a bare "/" after the site is left off (example.com, example.com/admin?tab=1).
    static func displayAddress(_ url: URL) -> String {
        guard url.host() != nil, ["http", "https"].contains(url.scheme?.lowercased() ?? "") else { return url.absoluteString }
        var text = LinkStatusBubble.display(url)
        if text.lowercased().hasPrefix("www.") { text.removeFirst(4) }
        if text.hasSuffix("/"), !text.dropLast().contains("/") { text.removeLast() }
        return text
    }

    var body: some View {
        HStack(spacing: 7) {
            leading
            Divider()
                .frame(height: 16)
                .padding(.horizontal, 3)
                .allowsHitTesting(false)
            Image(systemName: leadingSymbol)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 14)
                .allowsHitTesting(false)
            AddressTextField(
                text: $text,
                placeholder: "Search or enter address",
                focusRequest: store.addressFocusRequest,
                onType: { typed, allowInline in
                    model.update(typed: typed, allowInline: allowInline, engine: store.omniboxEngine())
                },
                onMove: { model.move(by: $0) },
                onFocusChange: handleFocusChange,
                onCommit: commit
            )
            if let tab = store.selectedTab {
                PopupBlockedButton(tab: tab)
                TranslateButton(tab: tab)
                    .id(tab.id)
                SitePermissionsButton(tab: tab)
                ClaudeAccessButton(tab: tab)
            }
            DownloadsButton()
            // Extensions don't run in private windows.
            if !store.isPrivate {
                ExtensionsToolbar()
            }
        }
        .padding(.leading, 4)
        .padding(.trailing, 4)
        .frame(height: 34)
        .background {
            // Page loading shows as light filling the glass, not a separate bar.
            LoadingGlow(
                progress: store.selectedTab?.estimatedProgress ?? 0,
                isLoading: store.selectedTab?.isLoading ?? false,
                tint: store.activeProfile.tint.color
            )
            .clipShape(.windowConcentric)
        }
        // Same glass surface as the sidebar pane; its buttons are concentric with it.
        .containerShape(WindowMetrics.paneContainer)
        .background {
            // Only the buttons and the address field take clicks; the rest of the capsule
            // moves the window like a title bar (double-click zooms).
            ZStack {
                GlassSurface(tint: store.activeProfile.tint.color, strength: store.activeProfile.colorStrength)
                WindowDragArea()
            }
        }
        .overlay(alignment: .topLeading) {
            if isFocused && !model.suggestions.isEmpty {
                OmniboxDropdown(model: model, onSelect: open)
                    .offset(y: 40)
                    .onHover { hovering in
                        isHoveringDropdown = hovering
                        if !hovering && pendingBlur { endEditing() }
                    }
                    .transition(.opacity)
            }
        }
        .onAppear { text = displayText }
        .onChange(of: currentURL) {
            if !isFocused { text = displayText }
        }
        .onChange(of: store.selectedTabID) {
            if !isFocused { text = displayText }
        }
    }

    private var leadingSymbol: String {
        if isFocused || currentURL == nil { return "magnifyingglass" }
        // A certificate the person chose to trust anyway, or an error page.
        // (Exceptions are kept as "host:port#certificate".)
        if let tab = store.selectedTab, let host = currentURL?.host()?.lowercased(),
           tab.profile?.certificateExceptions.contains(where: { $0.hasPrefix(host + ":") }) == true || tab.errorPage != nil {
            return "exclamationmark.triangle.fill"
        }
        return currentURL?.scheme == "https" ? "lock.fill" : "globe"
    }

    // MARK: - Editing

    private func handleFocusChange(_ focused: Bool) {
        if focused {
            pendingBlur = false
            isFocused = true
            model.reset()
            text = currentURL?.absoluteString ?? ""
        } else if isHoveringDropdown {
            pendingBlur = true
        } else {
            endEditing()
        }
    }

    private func endEditing() {
        pendingBlur = false
        isHoveringDropdown = false
        isFocused = false
        model.reset()
        text = displayText
    }

    private func commit() {
        if let suggestion = model.selected {
            open(suggestion)
        } else {
            store.submitAddress(text)
            finish()
        }
    }

    private func open(_ suggestion: OmniboxSuggestion) {
        store.open(suggestion, input: model.input)
        finish()
    }

    /// Leave the field and hand the keyboard to the page.
    private func finish() {
        endEditing()
        DispatchQueue.main.async {
            NSApp.keyWindow?.makeFirstResponder(store.selectedTab?.loadedWebView)
        }
    }
}

// MARK: - Dropdown

/// The rows of omnibox results, shared by the address bar dropdown and the ⌘T palette.
struct OmniboxList: View {
    let model: OmniboxModel
    let onSelect: (OmniboxSuggestion) -> Void

    var body: some View {
        VStack(spacing: 1) {
            ForEach(Array(model.suggestions.enumerated()), id: \.element.id) { index, suggestion in
                OmniboxRow(suggestion: suggestion, isSelected: index == model.selectedIndex)
                    .contentShape(.rect)
                    .onHover { if $0 { model.selectedIndex = index } }
                    .onTapGesture { onSelect(suggestion) }
            }
        }
    }
}

struct OmniboxDropdown: View {
    let model: OmniboxModel
    let onSelect: (OmniboxSuggestion) -> Void

    var body: some View {
        OmniboxList(model: model, onSelect: onSelect)
        .padding(5)
        // Floats over the page, so it needs a solid-enough material to stay readable; no rim.
        .containerShape(.rect(cornerRadius: 14, style: .continuous))
        .background(.thickMaterial, in: .rect(cornerRadius: 14, style: .continuous))
        .shadow(color: .black.opacity(0.22), radius: 18, y: 8)
    }
}

struct OmniboxRow: View {
    let suggestion: OmniboxSuggestion
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: symbol)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(isSelected ? .primary : .secondary)
                .frame(width: 18)
            HStack(spacing: 6) {
                Text(suggestion.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                    .layoutPriority(1)
                if let detail = suggestion.detail, detail != suggestion.title {
                    Text("— \(detail)")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
            Spacer(minLength: 8)
            if let hint, isSelected || isTabSwitch {
                Text(hint)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }
            if isSelected {
                Image(systemName: "return")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 32)
        .background {
            ConcentricRectangle.concentric(minimum: 6)
                .fill(isSelected ? Color.accentColor.opacity(0.22) : .clear)
        }
    }

    private var isTabSwitch: Bool {
        if case .switchTab = suggestion.kind { true } else { false }
    }

    private var symbol: String {
        switch suggestion.kind {
        case .navigate: "arrow.up.right"
        case .history: "clock.arrow.circlepath"
        case .switchTab: "square.on.square"
        case .search: "magnifyingglass"
        }
    }

    private var hint: String? {
        switch suggestion.kind {
        case .navigate, .history: "Open"
        case .switchTab: "Switch to Tab"
        case .search: "Search"
        }
    }
}

/// Loading progress drawn inside the address capsule: a soft wash of the profile color
/// with a brighter leading edge, fading out when the page finishes.
struct LoadingGlow: View {
    let progress: Double
    let isLoading: Bool
    let tint: Color

    var body: some View {
        GeometryReader { proxy in
            LinearGradient(
                colors: [tint.opacity(0.02), tint.opacity(0.22)],
                startPoint: .leading,
                endPoint: .trailing
            )
            .frame(width: max(0, proxy.size.width * (isLoading ? max(progress, 0.08) : 1)))
            .overlay(alignment: .trailing) {
                Rectangle()
                    .fill(tint.opacity(0.65))
                    .frame(width: 2)
                    .blur(radius: 2)
            }
        }
        .opacity(isLoading ? 1 : 0)
        .animation(.smooth(duration: 0.35), value: progress)
        .animation(.easeOut(duration: 0.45), value: isLoading)
        .allowsHitTesting(false)
    }
}
