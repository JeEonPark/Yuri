import SwiftUI

/// ⌘Y: the active profile's history, newest first, grouped by day, with search.
/// Return opens the selected page, ↑/↓ move, Esc (or ⌘Y, ⌘W, a click outside) closes.
struct HistoryPanel: View {
    var leadingInset: CGFloat = 0
    @Environment(BrowserStore.self) private var store
    @State private var query = ""
    @State private var entries: [HistoryEntry] = []
    @State private var selection: URL?
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        ZStack(alignment: .top) {
            Color.black.opacity(0.25)
                .ignoresSafeArea()
                .contentShape(.rect)
                .onTapGesture { store.dismissHistory() }

            panel
                .frame(maxWidth: 680)
                .padding(.horizontal, 40)
                .padding(.vertical, 70)
                .frame(maxWidth: .infinity)
                .padding(.leading, leadingInset)
        }
        .onAppear(perform: reload)
        .onChange(of: store.activeProfileID) { reload() }
        // A new search starts from its first match, not a row it may have hidden.
        .onChange(of: query) { selection = nil }
    }

    private var panel: some View {
        VStack(spacing: 0) {
            HStack(spacing: 10) {
                Image(systemName: "clock.arrow.circlepath")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                TextField("Search History", text: $query)
                    .textFieldStyle(.plain)
                    .font(.system(size: 16))
                    .focused($isSearchFocused)
                    .onKeyPress(.downArrow) { move(by: 1); return .handled }
                    .onKeyPress(.upArrow) { move(by: -1); return .handled }
                    .onKeyPress(.return) { openSelection(); return .handled }
                    .onExitCommand { store.dismissHistory() }
                Text(store.activeProfile.name)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 50)

            Divider().opacity(0.5)

            if filtered.isEmpty {
                Text(query.isEmpty ? "No history yet" : "No pages match “\(query)”")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 40)
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1, pinnedViews: [.sectionHeaders]) {
                            ForEach(sections, id: \.title) { section in
                                Section {
                                    ForEach(section.entries, id: \.url) { entry in
                                        HistoryRow(entry: entry, isSelected: entry.url == selection) {
                                            store.openFromHistory(entry.url)
                                        } onDelete: {
                                            store.activeProfile.history.remove(entry.url)
                                            reload()
                                        }
                                        .id(entry.url)
                                        .onHover { if $0 { selection = entry.url } }
                                    }
                                } header: {
                                    Text(section.title)
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(.secondary)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .padding(.horizontal, 10)
                                        .padding(.top, 10)
                                        .padding(.bottom, 4)
                                        .background(.thickMaterial)
                                }
                            }
                        }
                        .padding(6)
                    }
                    .onChange(of: selection) {
                        if let selection { proxy.scrollTo(selection) }
                    }
                }
            }

            Divider().opacity(0.5)
            HStack {
                Text("\(filtered.count) page\(filtered.count == 1 ? "" : "s")")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                Spacer()
                Button("Clear History…") {
                    store.dismissHistory()
                    store.openPrivacySettings()
                }
                .buttonStyle(.plain)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 36)
        }
        .frame(maxHeight: 640)
        .containerShape(.rect(cornerRadius: 20, style: .continuous))
        .background(.thickMaterial, in: .rect(cornerRadius: 20, style: .continuous))
        .shadow(color: .black.opacity(0.28), radius: 30, y: 14)
        .onAppear { isSearchFocused = true }
    }

    // MARK: - Data

    private func reload() {
        entries = store.activeProfile.history.recent
    }

    private var filtered: [HistoryEntry] {
        let terms = query.lowercased().split(separator: " ").map(String.init)
        guard !terms.isEmpty else { return entries }
        return entries.filter { entry in
            let text = (entry.title + " " + entry.url.absoluteString).lowercased()
            return terms.allSatisfy(text.contains)
        }
    }

    private struct DaySection {
        let title: String
        let entries: [HistoryEntry]
    }

    private var sections: [DaySection] {
        let calendar = Calendar.current
        var result: [DaySection] = []
        var current: (day: Date, entries: [HistoryEntry])?
        for entry in filtered {
            let day = calendar.startOfDay(for: entry.lastVisited)
            if current?.day == day {
                current?.entries.append(entry)
            } else {
                if let current { result.append(DaySection(title: Self.title(for: current.day), entries: current.entries)) }
                current = (day, [entry])
            }
        }
        if let current { result.append(DaySection(title: Self.title(for: current.day), entries: current.entries)) }
        return result
    }

    private static func title(for day: Date) -> String {
        let calendar = Calendar.current
        if calendar.isDateInToday(day) { return "Today" }
        if calendar.isDateInYesterday(day) { return "Yesterday" }
        return day.formatted(.dateTime.weekday(.wide).month(.wide).day().year())
    }

    private func move(by offset: Int) {
        let list = filtered
        guard !list.isEmpty else { return }
        let index = selection.flatMap { url in list.firstIndex { $0.url == url } } ?? (offset > 0 ? -1 : list.count)
        selection = list[min(max(index + offset, 0), list.count - 1)].url
    }

    private func openSelection() {
        let list = filtered
        // The selected row, if the search still shows it; else the first match.
        let url = selection.flatMap { url in list.contains { $0.url == url } ? url : nil } ?? list.first?.url
        if let url { store.openFromHistory(url) }
    }
}

private struct HistoryRow: View {
    let entry: HistoryEntry
    let isSelected: Bool
    let onOpen: () -> Void
    let onDelete: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(spacing: 10) {
            FaviconImage(url: faviconURL, size: 16)
                .frame(width: 16, height: 16)
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.title.isEmpty ? (entry.url.host() ?? entry.url.absoluteString) : entry.title)
                    .font(.system(size: 13))
                    .lineLimit(1)
                Text(LinkStatusBubble.display(entry.url))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            if isHovering {
                RowButton(systemName: "xmark", help: "Remove from History", action: onDelete)
            } else {
                Text(entry.lastVisited.formatted(date: .omitted, time: .shortened))
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isSelected ? Color.accentColor.opacity(0.2) : .clear)
        }
        .contentShape(.rect)
        .onTapGesture(perform: onOpen)
        .onHover { isHovering = $0 }
        .contextMenu {
            Button("Open") { onOpen() }
            Button("Copy Link") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(entry.url.absoluteString, forType: .string)
            }
            Divider()
            Button("Remove from History", action: onDelete)
        }
    }

    private var faviconURL: URL? {
        guard let scheme = entry.url.scheme, let host = entry.url.host() else { return nil }
        return URL(string: "\(scheme)://\(host)/favicon.ico")
    }
}
