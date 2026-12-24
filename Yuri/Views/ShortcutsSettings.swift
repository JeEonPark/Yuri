import SwiftUI

/// Settings → Shortcuts (also Help → Keyboard Shortcuts, ⌘/): every key Yuri knows, so
/// they can be found without hunting through menus.
struct ShortcutsSettings: View {
    private struct Shortcut: Identifiable {
        let name: String
        let keys: String
        var id: String { name }
    }

    private struct Group: Identifiable {
        let title: String
        let shortcuts: [Shortcut]
        var id: String { title }
    }

    private static let groups: [Group] = [
        Group(title: "Tabs and Windows", shortcuts: [
            Shortcut(name: "New Tab", keys: "⌘T"),
            Shortcut(name: "Close Tab", keys: "⌘W"),
            Shortcut(name: "Reopen Closed Tab", keys: "⇧⌘T"),
            Shortcut(name: "Undo the Newest Change (typing, or closing a tab)", keys: "⌘Z"),
            Shortcut(name: "Redo", keys: "⇧⌘Z"),
            Shortcut(name: "Next / Previous Tab", keys: "⌥⌘→ / ⌥⌘←"),
            Shortcut(name: "Go to Tab 1–8", keys: "⌘1 … ⌘8"),
            Shortcut(name: "Go to the Last Tab", keys: "⌘9"),
            Shortcut(name: "New Window", keys: "⌘N"),
            Shortcut(name: "New Private Window", keys: "⇧⌘N"),
            Shortcut(name: "New Mini Window", keys: "⌥⌘N"),
            Shortcut(name: "Show or Hide Sidebar", keys: "⌃⌘S"),
        ]),
        Group(title: "Profiles", shortcuts: [
            Shortcut(name: "Switch to Profile 1–8", keys: "⌃1 … ⌃8"),
            Shortcut(name: "Switch to the Last Profile", keys: "⌃9"),
            Shortcut(name: "Next / Previous Profile", keys: "⌃⌘→ / ⌃⌘←"),
        ]),
        Group(title: "Page", shortcuts: [
            Shortcut(name: "Search or Enter Address", keys: "⌘L"),
            Shortcut(name: "Back / Forward", keys: "⌘[ / ⌘]"),
            Shortcut(name: "Reload", keys: "⌘R"),
            Shortcut(name: "Reload Ignoring Cache", keys: "⇧⌘R"),
            Shortcut(name: "Stop Loading", keys: "⌘."),
            Shortcut(name: "Find in Page", keys: "⌘F"),
            Shortcut(name: "Find Next / Previous", keys: "⌘G / ⇧⌘G"),
            Shortcut(name: "Zoom In / Out / Actual Size", keys: "⌘+ / ⌘− / ⌘0"),
            Shortcut(name: "Copy Page Link", keys: "⇧⌘C"),
            Shortcut(name: "Bookmark This Tab", keys: "⌘D"),
            Shortcut(name: "Save Page", keys: "⌘S"),
            Shortcut(name: "Print", keys: "⌘P"),
            Shortcut(name: "Picture in Picture", keys: "⌥⌘P"),
        ]),
        Group(title: "Mini Windows", shortcuts: [
            Shortcut(name: "Open the Page in the Main Window", keys: "⌘O"),
            Shortcut(name: "Move the Page to Profile 1–9", keys: "⌃1 … ⌃9"),
        ]),
        Group(title: "Yuri", shortcuts: [
            Shortcut(name: "History", keys: "⌘Y"),
            Shortcut(name: "Downloads", keys: "⌥⌘L"),
            Shortcut(name: "Open File", keys: "⌘O"),
            Shortcut(name: "Clear Browsing Data", keys: "⇧⌘⌫"),
            Shortcut(name: "Settings", keys: "⌘,"),
            Shortcut(name: "Keyboard Shortcuts", keys: "⌘/"),
        ]),
        Group(title: "Developer", shortcuts: [
            Shortcut(name: "Web Inspector", keys: "⌥⌘I"),
            Shortcut(name: "JavaScript Console", keys: "⌥⌘J"),
            Shortcut(name: "Inspect Element", keys: "⌥⌘C"),
        ]),
        Group(title: "Mouse", shortcuts: [
            Shortcut(name: "Open Link in a Tab Behind", keys: "⌘-click or wheel click"),
            Shortcut(name: "Open Link in a Tab in Front", keys: "⇧⌘-click"),
            Shortcut(name: "Back / Forward", keys: "Side buttons"),
        ]),
    ]

    var body: some View {
        Form {
            ForEach(Self.groups) { group in
                Section(group.title) {
                    ForEach(group.shortcuts) { shortcut in
                        LabeledContent(shortcut.name) {
                            Text(shortcut.keys)
                                .font(.system(size: 12, weight: .medium, design: .rounded))
                                .monospacedDigit()
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }
            Section {
            } footer: {
                Text("A page can use some of these keys itself first (⌘F in Google Docs, for example); Yuri acts on them when the page doesn't.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 500)
    }
}
