import SwiftUI
import Translation

/// The translate button in the address bar, on every web page: brighter when the page is in
/// another language, accent-colored while translated. Its popover translates or shows the original.
struct TranslateButton: View {
    let tab: BrowserTab
    @State private var isPresented = false
    @State private var isHovering = false

    var body: some View {
        let translator = tab.translator
        if tab.hasContent, ["http", "https"].contains(tab.url?.scheme ?? "") {
            Button {
                isPresented.toggle()
            } label: {
                Image(systemName: "translate")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(
                        translator.isActive ? AnyShapeStyle(Color.accentColor)
                            : translator.isForeign ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary)
                    )
                    .symbolEffect(.pulse, isActive: translator.state == .translating)
                    .frame(width: 26, height: 26)
                    .background {
                        ConcentricRectangle.concentric(minimum: 6)
                            .fill(.primary.opacity(isHovering ? 0.08 : 0))
                    }
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(translator.isActive ? "Translated — click to show the original" : "Translate Page")
            .onHover { isHovering = $0 }
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                TranslatePopover(translator: translator)
            }
            .onChange(of: translator.popoverRequest) { isPresented = true }
        }
    }
}

private struct TranslatePopover: View {
    let translator: PageTranslator
    @Environment(BrowserStore.self) private var store

    var body: some View {
        @Bindable var settings = store.settings
        VStack(alignment: .leading, spacing: 12) {
            Label(title, systemImage: "translate")
                .font(.system(size: 13, weight: .semibold))
            if case .translating = translator.state {
                ProgressView(value: Double(translator.done), total: Double(max(translator.total, 1)))
                    .progressViewStyle(.linear)
            }
            if let detail {
                Text(detail)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            TranslationTargetPicker(selection: $settings.translationTarget)
                .disabled(translator.isActive)
                .task(id: settings.translationTarget) { await translator.checkSupport() }
            HStack {
                Spacer()
                if translator.isActive {
                    Button("Show Original") { translator.showOriginal() }
                        .keyboardShortcut(.defaultAction)
                } else {
                    Button(isFailed ? "Try Again" : "Translate") { translator.translate() }
                        .keyboardShortcut(.defaultAction)
                        .disabled(translator.isSupported == false || !translator.isForeign)
                }
            }
        }
        .padding(14)
        .frame(width: 300)
    }

    private var isFailed: Bool {
        if case .failed = translator.state { true } else { false }
    }

    private var title: String {
        switch translator.state {
        case .idle, .failed: "Translate this page?"
        case .translating: "Translating…"
        case .translated: "Translated"
        }
    }

    private var detail: String? {
        let from = (translator.translatedFrom ?? translator.pageLanguage).map(Self.name)
        switch translator.state {
        case .idle:
            guard let from else { return "Couldn't tell which language this page is in." }
            if !translator.isForeign { return "This page is already in \(from). Choose another language to translate it into." }
            if translator.isSupported == false { return "Translating \(from) into this language isn't available on this Mac." }
            return "This page is in \(from). Translation happens on this Mac."
        case .translating, .translated:
            guard let from, let to = translator.translatedTo.map(Self.name) else { return nil }
            return "From \(from) to \(to). Pages you open next in \(from) are translated too. Show Original loads the page again."
        case .failed(let reason):
            return reason
        }
    }

    static func name(_ language: Locale.Language) -> String {
        Locale.current.localizedString(forIdentifier: language.maximalIdentifier)
            ?? language.languageCode.flatMap { Locale.current.localizedString(forLanguageCode: $0.identifier) }
            ?? language.minimalIdentifier
    }
}

/// The languages Apple's Translation can translate into.
struct TranslationTargetPicker: View {
    @Binding var selection: String
    @State private var languages: [Locale.Language] = []

    var body: some View {
        Picker("Translate into", selection: $selection) {
            ForEach(options, id: \.id) { option in
                Text(option.name).tag(option.id)
            }
        }
        .task {
            languages = await LanguageAvailability().supportedLanguages
        }
    }

    private var options: [(id: String, name: String)] {
        var seen = Set<String>()
        var list = languages.map { (id: $0.minimalIdentifier, name: TranslatePopover.name($0)) }
            .filter { seen.insert($0.id).inserted }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
        // The current choice is always listed, even before the list has loaded.
        if !list.contains(where: { $0.id == selection }) {
            list.insert((id: selection, name: TranslatePopover.name(Locale.Language(identifier: selection))), at: 0)
        }
        return list
    }
}

/// Hosts the translation session for the tab on show. Keyed by tab, so switching back to a
/// tab whose translation was interrupted picks it up again.
private struct TranslationHost: View {
    let translator: PageTranslator

    var body: some View {
        Color.clear
            .allowsHitTesting(false)
            .translationTask(translator.configuration) { session in
                await translator.drain(session)
            }
    }
}

extension View {
    func pageTranslation(for tab: BrowserTab?) -> some View {
        background {
            if let tab {
                TranslationHost(translator: tab.translator)
                    .id(tab.id)
            }
        }
    }
}
