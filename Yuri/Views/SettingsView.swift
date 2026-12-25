import SwiftUI

/// The Settings window (⌘,).
struct SettingsView: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        @Bindable var settings = store.settings
        TabView(selection: $settings.pane) {
            Tab("General", systemImage: "gearshape", value: SettingsPane.general) {
                GeneralSettings()
            }
            Tab("Languages", systemImage: "globe", value: SettingsPane.languages) {
                LanguageSettings()
            }
            Tab("Extensions", systemImage: "puzzlepiece.extension", value: SettingsPane.extensions) {
                ExtensionSettings()
            }
            Tab("Privacy", systemImage: "hand.raised", value: SettingsPane.privacy) {
                PrivacySettings()
            }
            Tab("Shortcuts", systemImage: "keyboard", value: SettingsPane.shortcuts) {
                ShortcutsSettings()
            }
            Tab("Claude", systemImage: "sparkle", value: SettingsPane.claude) {
                ClaudeSettings()
            }
        }
        .frame(width: 520)
    }
}

// MARK: - General

struct GeneralSettings: View {
    @Environment(BrowserStore.self) private var store

    var body: some View {
        @Bindable var settings = store.settings
        Form {
            Section {
                DefaultBrowserRow()
                Picker("Open links from other apps in", selection: $settings.externalLinks) {
                    ForEach(ExternalLinkTarget.allCases) { target in
                        Text(target.name).tag(target)
                    }
                }
            } footer: {
                Text("macOS asks you to confirm. A mini window is a small window for a quick look; ⌘O moves its page into Yuri.")
                    .settingsFootnote()
            }

            Section {
                Picker("Search engine", selection: $settings.searchEngine) {
                    ForEach(SearchEngine.allCases) { engine in
                        Text(engine.name).tag(engine)
                    }
                }
                Toggle("Show search suggestions", isOn: $settings.showsSearchSuggestions)
            } footer: {
                Text("Used when what you type in the address bar or ⌘T isn't a web address.")
                    .settingsFootnote()
            }

            Section {
                Picker("Page zoom", selection: $settings.pageZoom) {
                    ForEach(BrowserSettings.zoomLevels, id: \.self) { level in
                        Text("\(Int((level * 100).rounded()))%").tag(level)
                    }
                }
            } footer: {
                Text("Applies to every page, including ones already open.")
                    .settingsFootnote()
            }

            Section {
                Toggle("Keep calls and videos on screen when leaving their tab", isOn: $settings.automaticPictureInPicture)
            } footer: {
                Text("Leaving a tab in a call (Google Meet, Zoom…) moves the call into a small window that stays on top; leaving a playing video floats the video. Both go back when you return to the tab.")
                    .settingsFootnote()
            }

            Section {
                Toggle("Ask before quitting with ⌘Q", isOn: $settings.asksBeforeQuitting)
            } footer: {
                Text("Press ⌘Q twice to quit.")
                    .settingsFootnote()
            }

            Section {
                Toggle("Check for updates once a day", isOn: Bindable(Updater.shared).checksAutomatically)
                    .disabled(!Updater.shared.canUpdate)
            } footer: {
                Text(Updater.shared.canUpdate
                     ? "Asks GitHub for the latest version. Nothing is downloaded until you say so."
                     : "This copy was built from source, so it doesn't update itself.")
                    .settingsFootnote()
            }
        }
        .formStyle(.grouped)
        .frame(height: 460)
    }
}

/// Whether Yuri is the default browser, and the button to make it so (Settings and Welcome).
struct DefaultBrowserRow: View {
    @State private var isDefaultBrowser = DefaultBrowser.isDefault
    @State private var isAsking = false

    var body: some View {
        LabeledContent("Default web browser") {
            if isDefaultBrowser {
                Label("Yuri", systemImage: "checkmark.circle.fill")
                    .foregroundStyle(.secondary)
            } else {
                Button("Make Yuri the Default") {
                    isAsking = true
                    Task {
                        isDefaultBrowser = await DefaultBrowser.makeDefault()
                        isAsking = false
                    }
                }
                .disabled(isAsking)
            }
        }
        // The choice can also change in System Settings.
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            isDefaultBrowser = DefaultBrowser.isDefault
        }
    }
}

// MARK: - Languages

struct LanguageSettings: View {
    @Environment(BrowserStore.self) private var store
    @State private var profileID: UUID?
    @State private var isAdding = false

    private var profile: Profile? {
        store.profiles.first { $0.id == (profileID ?? store.activeProfileID) }
    }

    var body: some View {
        @Bindable var settings = store.settings
        Form {
            Section {
                Picker("Profile", selection: Binding(
                    get: { profileID ?? store.activeProfileID },
                    set: { profileID = $0 }
                )) {
                    ForEach(store.profiles) { profile in
                        Label(profile.name, systemImage: profile.symbol).tag(profile.id)
                    }
                }
            }

            if let profile {
                Section {
                    if profile.languages.isEmpty {
                        // WebKit uses the first profile's list for the whole app (see
                        // WebsiteLanguages.applyToWebKit): a profile without its own gets that.
                        if !WebsiteLanguages.webKitLanguages.isEmpty, let first = store.profiles.first, first.id != profile.id {
                            LabeledContent("Same as \(first.name)") {
                                Text(WebsiteLanguages.webKitLanguages.map { WebsiteLanguage(code: $0).englishName }.joined(separator: ", "))
                            }
                            .foregroundStyle(.secondary)
                        } else {
                            LabeledContent("Same as macOS") {
                                Text(store.settings.systemLanguage?.englishName ?? "System")
                            }
                            .foregroundStyle(.secondary)
                        }
                    } else {
                        ForEach(Array(profile.languages.enumerated()), id: \.element) { index, code in
                            LanguageRow(language: WebsiteLanguage(code: code), index: index, profile: profile)
                        }
                    }
                    HStack {
                        Spacer()
                        Button("Add Languages…") { isAdding = true }
                    }
                } header: {
                    Text("Preferred Languages")
                } footer: {
                    Text(languagesFootnote(for: profile))
                        .settingsFootnote()
                }
                .sheet(isPresented: $isAdding) {
                    AddLanguagesSheet(excluded: Set(profile.languages)) { codes in
                        profile.languages += codes
                        store.scheduleSave()
                    }
                }
            }

            Section {
                TranslationTargetPicker(selection: $settings.translationTarget)
            } header: {
                Text("Translation")
            } footer: {
                Text("Pages in other languages show a translate button in the address bar. Translation happens on this Mac (Apple Translation); languages are downloaded the first time they are used.")
                    .settingsFootnote()
            }
        }
        .formStyle(.grouped)
        .frame(height: 500)
    }

    /// The first profile's list is also what WebKit uses for dates and numbers in every page,
    /// and for what pages load where no profile's rule changes it (see LanguageRule); it is read
    /// when Yuri starts.
    private func languagesFootnote(for profile: Profile) -> String {
        let base = "Websites show their pages in the first language on this list that they support."
        if profile.id == store.profiles.first?.id {
            return profile.languages == WebsiteLanguages.webKitLanguages
                ? base + " This first profile's list is also used for what pages load (data, images) and for dates and numbers in pages."
                : LanguageRule.isAvailable
                ? base + " Applies to pages loaded from now on. Restart Yuri to use the new order for dates and numbers in pages too."
                : base + " Restart Yuri to use the new order everywhere in pages (what they load, dates and numbers); until then it applies to pages opened from now on."
        }
        if LanguageRule.isAvailable {
            return base + " Applies to pages loaded from now on. Dates and numbers in pages follow the first profile's languages."
        }
        return base + " Applies to pages loaded from now on. What pages load in the background (data, images), and dates and numbers, follow the first profile's languages."
    }
}

/// One language in a profile's list, with Chrome's "⋯" menu to reorder or remove it.
struct LanguageRow: View {
    let language: WebsiteLanguage
    let index: Int
    let profile: Profile
    @Environment(BrowserStore.self) private var store

    var body: some View {
        let count = profile.languages.count
        HStack {
            VStack(alignment: .leading, spacing: 1) {
                Text(language.englishName)
                if language.nativeName != language.englishName {
                    Text(language.nativeName)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
            Menu {
                Button("Move to the Top") { move(to: 0) }
                    .disabled(index == 0)
                Button("Move Up") { move(to: index - 1) }
                    .disabled(index == 0)
                Button("Move Down") { move(to: index + 1) }
                    .disabled(index == count - 1)
                Divider()
                Button("Remove", role: .destructive) {
                    profile.languages.remove(at: index)
                    store.scheduleSave()
                }
            } label: {
                Image(systemName: "ellipsis")
            }
            .menuStyle(.button)
            .buttonStyle(.borderless)
            .menuIndicator(.hidden)
            .fixedSize()
        }
    }

    private func move(to destination: Int) {
        var list = profile.languages
        let code = list.remove(at: index)
        list.insert(code, at: max(0, min(destination, list.count)))
        profile.languages = list
        store.scheduleSave()
    }
}

/// Chrome's "Add languages" dialog: search, tick several, add them to the end of the list.
struct AddLanguagesSheet: View {
    let excluded: Set<String>
    let onAdd: ([String]) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""
    /// In the order they were ticked.
    @State private var picked: [String] = []

    private var results: [WebsiteLanguage] {
        let text = query.trimmingCharacters(in: .whitespaces)
        return WebsiteLanguages.catalog.filter { language in
            !excluded.contains(language.code) && (text.isEmpty
                || language.englishName.localizedCaseInsensitiveContains(text)
                || language.nativeName.localizedCaseInsensitiveContains(text)
                || language.code.localizedCaseInsensitiveContains(text))
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Languages")
                .font(.headline)
            TextField("Search languages", text: $query)
                .textFieldStyle(.roundedBorder)
            List(results) { language in
                Toggle(isOn: Binding(
                    get: { picked.contains(language.code) },
                    set: { on in
                        if on { picked.append(language.code) } else { picked.removeAll { $0 == language.code } }
                    }
                )) {
                    HStack {
                        Text(language.englishName)
                        if language.nativeName != language.englishName {
                            Text(language.nativeName).foregroundStyle(.secondary)
                        }
                    }
                }
                .toggleStyle(.checkbox)
            }
            .listStyle(.bordered)
            .frame(height: 300)
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(picked.count > 1 ? "Add \(picked.count) Languages" : "Add") {
                    onAdd(picked)
                    dismiss()
                }
                .keyboardShortcut(.defaultAction)
                .disabled(picked.isEmpty)
            }
        }
        .padding(16)
        .frame(width: 400)
    }
}

// MARK: - Extensions

struct ExtensionSettings: View {
    @Environment(BrowserStore.self) private var store
    @State private var profileID: UUID?
    @State private var input = ""

    private var profile: Profile? {
        store.profiles.first { $0.id == (profileID ?? store.activeProfileID) }
    }

    private var manager: ProfileExtensions? {
        profile.flatMap { store.extensions.extensions(of: $0) }
    }

    var body: some View {
        Form {
            Section {
                Picker("Profile", selection: Binding(
                    get: { profileID ?? store.activeProfileID },
                    set: { profileID = $0; input = "" }
                )) {
                    ForEach(store.profiles) { profile in
                        Label(profile.name, systemImage: profile.symbol).tag(profile.id)
                    }
                }
            } footer: {
                Text("Each profile has its own extensions, with their own settings and data.")
                    .settingsFootnote()
            }

            if let manager {
                Section("Installed") {
                    if manager.installed.isEmpty {
                        Text("No extensions yet.")
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(manager.installed) { entry in
                            ExtensionRow(entry: entry, manager: manager)
                        }
                    }
                }

                Section {
                    HStack(spacing: 8) {
                        TextField("Link", text: $input, prompt: Text("Chrome Web Store link or extension ID"))
                            .labelsHidden()
                            .onSubmit { install(into: manager) }
                        Button("Install") { install(into: manager) }
                            .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || manager.isInstalling)
                    }
                    HStack {
                        Button("Load Unpacked…") { ExtensionManagerView.loadUnpacked(into: manager) }
                            .disabled(manager.isInstalling)
                        Spacer()
                        if manager.isInstalling {
                            ProgressView().controlSize(.small)
                            Text("Installing…").foregroundStyle(.secondary)
                        }
                    }
                } header: {
                    Text("Add Extension")
                } footer: {
                    VStack(alignment: .leading, spacing: 4) {
                        if let error = manager.lastError {
                            Text(error).font(.footnote).foregroundStyle(.red)
                        }
                        Text("You can also open an extension on the Chrome Web Store and use the puzzle button in the address bar.")
                            .settingsFootnote()
                    }
                }
            }
        }
        .formStyle(.grouped)
        .frame(height: 440)
    }

    private func install(into manager: ProfileExtensions) {
        let text = input
        Task {
            await manager.installFromWebStore(text)
            if manager.lastError == nil { input = "" }
        }
    }
}

// MARK: - Privacy

struct PrivacySettings: View {
    enum Range: String, CaseIterable, Identifiable {
        case hour = "Last hour", day = "Last 24 hours", week = "Last 7 days", all = "All time"
        var id: String { rawValue }

        var since: Date {
            switch self {
            case .hour: .now.addingTimeInterval(-3600)
            case .day: .now.addingTimeInterval(-86_400)
            case .week: .now.addingTimeInterval(-7 * 86_400)
            case .all: .distantPast
            }
        }
    }

    @Environment(BrowserStore.self) private var store
    @State private var profileID: UUID?
    @State private var range = Range.all
    @State private var history = true
    @State private var siteData = false
    @State private var cache = true
    @State private var isConfirming = false
    @State private var isClearing = false
    @State private var didClear = false

    private var profile: Profile? {
        store.profiles.first { $0.id == (profileID ?? store.activeProfileID) }
    }

    var body: some View {
        Form {
            Section {
                Picker("Profile", selection: Binding(
                    get: { profileID ?? store.activeProfileID },
                    set: { profileID = $0; didClear = false }
                )) {
                    ForEach(store.profiles) { profile in
                        Label(profile.name, systemImage: profile.symbol).tag(profile.id)
                    }
                }
                Picker("Time range", selection: $range) {
                    ForEach(Range.allCases) { Text($0.rawValue).tag($0) }
                }
                Toggle("Browsing history", isOn: $history)
                Toggle(isOn: $siteData) {
                    Text("Cookies and site data")
                    Text("Signs you out of most sites.")
                }
                Toggle("Cached images and files", isOn: $cache)
            } header: {
                Text("Clear Browsing Data")
            } footer: {
                HStack {
                    if didClear {
                        Label("Cleared", systemImage: "checkmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if isClearing { ProgressView().controlSize(.small) }
                    Button("Clear Data…") { isConfirming = true }
                        .disabled(!(history || siteData || cache) || isClearing || profile == nil)
                }
            }

            if let profile {
                SitePermissionsSection(profile: profile)
            }
        }
        .formStyle(.grouped)
        .frame(height: 520)
        .onChange(of: [history, siteData, cache]) { didClear = false }
        .onChange(of: range) { didClear = false }
        // ⌘⇧⌫ from a window: start on that window's profile.
        .onChange(of: store.settings.privacyProfileRequest, initial: true) {
            guard let requested = store.settings.privacyProfileRequest else { return }
            profileID = requested
            didClear = false
            store.settings.privacyProfileRequest = nil
        }
        .confirmationDialog(
            "Clear browsing data for “\(profile?.name ?? "")”?",
            isPresented: $isConfirming
        ) {
            Button("Clear", role: .destructive, action: clear)
        } message: {
            Text("\(range.rawValue). This can't be undone.")
        }
    }

    private func clear() {
        guard let profile else { return }
        isClearing = true
        Task {
            await store.clearBrowsingData(
                in: profile, since: range.since, history: history, siteData: siteData, cache: cache
            )
            isClearing = false
            didClear = true
        }
    }
}

/// The camera / microphone / location answers a profile remembers, per site.
struct SitePermissionsSection: View {
    let profile: Profile
    @Environment(BrowserStore.self) private var store

    var body: some View {
        Section {
            if origins.isEmpty {
                Text("No sites yet")
                    .foregroundStyle(.secondary)
            } else {
                ForEach(origins, id: \.self) { origin in
                    LabeledContent {
                        HStack(spacing: 10) {
                            ForEach(SitePermission.allCases) { permission in
                                if let decision = profile.decision(for: permission, origin: origin) {
                                    Image(systemName: decision == .allow ? permission.symbol : slashed(permission))
                                        .foregroundStyle(decision == .allow ? Color.green : Color.red)
                                        .help("\(permission.name): \(decision == .allow ? "Allowed" : "Blocked")")
                                }
                            }
                            ForEach((profile.allowedAppLinks[origin] ?? []).sorted(), id: \.self) { scheme in
                                Image(systemName: "arrow.up.forward.app.fill")
                                    .foregroundStyle(Color.green)
                                    .help("Opens \(scheme): links in their app without asking")
                            }
                            Button("Remove") {
                                for permission in SitePermission.allCases {
                                    profile.setDecision(nil, for: permission, origin: origin)
                                }
                                profile.allowedAppLinks[origin] = nil
                                store.scheduleSave()
                            }
                            .controlSize(.small)
                        }
                    } label: {
                        Text(URL(string: origin)?.host() ?? origin)
                    }
                }
            }
        } header: {
            Text("Site Permissions")
        } footer: {
            Text("Sites ask before using your camera, microphone or location, or opening another app. Pop-ups nobody clicked for are blocked unless allowed. To change a site's answers, click the icon in the address bar while on that site.")
                .settingsFootnote()
        }
    }

    private var origins: [String] {
        Set(profile.sitePermissions.keys).union(profile.allowedAppLinks.keys).sorted()
    }

    private func slashed(_ permission: SitePermission) -> String {
        switch permission {
        case .camera: "video.slash.fill"
        case .microphone: "mic.slash.fill"
        case .location: "location.slash.fill"
        case .popups: "nosign"
        }
    }
}

extension Text {
    func settingsFootnote() -> some View {
        font(.footnote).foregroundStyle(.secondary)
    }
}
