import SwiftUI

/// ⌘T palette: search or type an address; a tab is created only when a result is chosen.
struct CommandBar: View {
    /// Width covered by the sidebar; the panel centers in the browser area to its right.
    var leadingInset: CGFloat = 0
    @Environment(BrowserStore.self) private var store
    @State private var model = OmniboxModel()
    @State private var text = ""
    /// Bumped to pull focus back into the field.
    @State private var focusToken = 0

    var body: some View {
        ZStack(alignment: .top) {
            // Soft backdrop; clicking it dismisses without creating anything.
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .contentShape(.rect)
                .onTapGesture { store.dismissCommandBar() }

            panel
                .frame(maxWidth: 640)
                .padding(.horizontal, 40)
                .padding(.top, 120)
                .frame(maxWidth: .infinity)
                .padding(.leading, leadingInset)
        }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "magnifyingglass")
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.secondary)
                AddressTextField(
                    text: $text,
                    placeholder: "Search or enter address",
                    focusRequest: focusToken,
                    fontSize: 18,
                    focusOnAppear: true,
                    onType: { typed, allowInline in
                        model.update(typed: typed, allowInline: allowInline, engine: store.omniboxEngine())
                    },
                    onMove: { model.move(by: $0) },
                    onFocusChange: handleFocusChange,
                    onCommit: commit,
                    onCancel: { store.dismissCommandBar() }
                )
            }
            .padding(.horizontal, 18)
            .frame(height: 56)

            if !model.suggestions.isEmpty {
                Divider().opacity(0.5)
                OmniboxList(model: model, onSelect: open)
                    .padding(6)
            }
        }
        // Readable over any page; no glass rim or edge highlight.
        .containerShape(.rect(cornerRadius: 20, style: .continuous))
        .background(.thickMaterial, in: .rect(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 30, y: 14)
    }

    /// A page grabbing focus while the palette is open gets it taken back; a click somewhere
    /// else (the address bar, the sidebar) closes the palette, as in Arc.
    private func handleFocusChange(_ focused: Bool) {
        guard !focused else { return }
        let byClick = [.leftMouseDown, .rightMouseDown, .otherMouseDown].contains(NSApp.currentEvent?.type)
        DispatchQueue.main.async {
            guard store.isCommandBarPresented else { return }
            // Clicked into another field (the address bar…): the palette closes. Anything else
            // (a page grabbing focus, a click on the palette itself) brings the focus back.
            if byClick, store.window?.firstResponder is NSText {
                store.dismissCommandBar()
            } else {
                focusToken += 1
            }
        }
    }

    private func commit() {
        if let suggestion = model.selected {
            open(suggestion)
        } else if !text.trimmingCharacters(in: .whitespaces).isEmpty {
            store.submitAddress(text, inNewTab: true)
            store.dismissCommandBar()
        }
    }

    private func open(_ suggestion: OmniboxSuggestion) {
        store.open(suggestion, input: model.input, inNewTab: true)
        store.dismissCommandBar()
    }
}
