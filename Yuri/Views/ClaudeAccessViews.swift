import SwiftUI
import AppKit

/// In the address bar (while Claude is turned on in Settings): Claude's ✦, orange when this tab is
/// shared with Claude, with sharing in its menu.
struct ClaudeAccessButton: View {
    let tab: BrowserTab
    @Environment(BrowserStore.self) private var store
    @State private var isHovering = false
    private let access = ClaudeAccess.shared

    var body: some View {
        let shared = access.canSee(tab)
        if tab.hasContent, access.isEnabled, !store.isPrivate {
            Menu {
                Toggle("Share This Tab with Claude", isOn: Binding(
                    get: { access.canSee(tab) },
                    set: { access.setShared($0, tab: tab) }
                ))
                Divider()
                Button("Claude Settings…") {
                    store.settings.pane = .claude
                    store.openSettings?()
                }
            } label: {
                Image(systemName: "sparkle")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(shared ? AnyShapeStyle(Color.claude) : AnyShapeStyle(.tertiary))
                    .symbolEffect(.pulse, isActive: AutomationState.shared.activity[tab.id] != nil)
                    .frame(width: 26, height: 26)
                    .background {
                        ConcentricRectangle.concentric(minimum: 6)
                            .fill(.primary.opacity(isHovering ? 0.08 : 0))
                    }
                    .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .onHover { isHovering = $0 }
            .help(shared ? "Shared with Claude" : "Not shared with Claude")
        }
    }
}

/// "Share with Claude" / "Stop Sharing with Claude", for a tab's right-click menus.
struct ClaudeShareTabButton: View {
    let tab: BrowserTab
    private let access = ClaudeAccess.shared

    var body: some View {
        if access.isEnabled, tab.profile?.isEphemeral != true {
            if access.canSee(tab) {
                Button("Stop Sharing with Claude") { access.setShared(false, tab: tab) }
            } else {
                Button("Share with Claude") { access.setShared(true, tab: tab) }
            }
        }
    }
}

/// The same for a bookmark or favorite (shared with its bookmark, so whenever it's opened).
struct ClaudeShareBookmarkButton: View {
    let bookmarkID: UUID
    let profile: Profile
    private let access = ClaudeAccess.shared

    var body: some View {
        if access.isEnabled, !profile.isEphemeral {
            if access.isShared(bookmark: bookmarkID) {
                Button("Stop Sharing with Claude") { access.setShared(false, bookmark: bookmarkID) }
            } else {
                Button("Share with Claude") { access.setShared(true, bookmark: bookmarkID) }
            }
        }
    }
}

/// Claude's ✦ by a tab in the sidebar, left of its close button. A tab shared with Claude
/// always shows it in Claude's orange (pulsing while Claude works there); others show a faint ✦
/// on hover to share them. For a bookmark or favorite, it shares the bookmark.
struct ClaudeShareButton: View {
    var tab: BrowserTab?
    var bookmarkID: UUID?
    let profile: Profile?
    let isHovering: Bool
    private let access = ClaudeAccess.shared

    private var isShared: Bool {
        if let tab { return access.canSee(tab) }
        return bookmarkID.map(access.isShared(bookmark:)) ?? false
    }

    var body: some View {
        let shared = isShared
        let working = tab.map { AutomationState.shared.activity[$0.id] != nil } ?? false
        if access.isEnabled, profile?.isEphemeral == false, shared || isHovering {
            Button {
                if let tab {
                    access.setShared(!shared, tab: tab)
                } else if let bookmarkID {
                    access.setShared(!shared, bookmark: bookmarkID)
                }
            } label: {
                Image(systemName: "sparkle")
                    .font(.system(size: 10, weight: .bold))
                    .foregroundStyle(shared ? AnyShapeStyle(Color.claude) : AnyShapeStyle(.tertiary))
                    .symbolEffect(.pulse, isActive: working)
                    .frame(width: 20, height: 20)
                    .background {
                        ConcentricRectangle.concentric(minimum: 5)
                            .fill(.primary.opacity(isHovering ? 0.08 : 0))
                    }
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help(shared ? "Shared with Claude — click to stop sharing" : "Share this tab with Claude")
        }
    }
}

/// The switch that lets Claude use Yuri (Settings and Welcome).
struct ClaudeSwitch: View {
    /// Said wherever the switch is.
    static let caution = "Programs running as you on this Mac can connect while this is on, so leave it off if you don't use it."

    var body: some View {
        Toggle("Let Claude use Yuri", isOn: Bindable(ClaudeAccess.shared).isEnabled)
    }
}

/// Whether Claude Code is connected (Settings and Welcome).
struct ClaudeStatusRow: View {
    private let access = ClaudeAccess.shared
    private let automation = AutomationState.shared

    var body: some View {
        LabeledContent("Status") {
            Text(!access.isEnabled ? "Off" : automation.connections > 0 ? "Connected" : access.hasConnected ? "Not connected right now" : "Not set up yet")
                .foregroundStyle(.secondary)
        }
    }
}

/// The command that adds Yuri to Claude Code, with a button to copy it (Settings and Welcome).
struct ClaudeSetupRows: View {
    var onCopy: () -> Void = {}
    @State private var copied = false

    private static let executable = Bundle.main.executablePath ?? "/Applications/Yuri.app/Contents/MacOS/Yuri"
    private static let command = "claude mcp add --scope user claude-in-yuri -- \(executable) --mcp"
    /// Opened from the disk image, or from Downloads (macOS runs it from a temporary place):
    /// the path in the command would soon be gone.
    private static let isTemporary = executable.hasPrefix("/Volumes/") || executable.contains("/AppTranslocation/")

    var body: some View {
        if Self.isTemporary {
            Text("To connect Claude Code, move Yuri to your Applications folder and open it from there.")
                .foregroundStyle(.secondary)
        } else {
            LabeledContent("Set up in Terminal") {
                Button(copied ? "Copied" : "Copy Command") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(Self.command, forType: .string)
                    copied = true
                    onCopy()
                }
            }
            Text(Self.command)
                .fixedSize(horizontal: false, vertical: true)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
        }
    }
}

/// Settings → Claude: connecting Claude Code, and how sharing works.
struct ClaudeSettings: View {
    var body: some View {
        Form {
            Section {
                ClaudeSwitch()
                ClaudeStatusRow()
                ClaudeSetupRows()
            } header: {
                Text("Claude Code")
            } footer: {
                Text("Claude works in your tabs while you watch: the tab it uses gets an orange outline and cursor. Press Stop on the page to stop it. \(ClaudeSwitch.caution)")
                    .font(.footnote).foregroundStyle(.secondary)
            }

            Section {
                Label {
                    Text("Claude sees the tabs you share, the tabs it opens, and your bookmarks. Tabs it opens use your sign-ins.")
                } icon: {
                    Image(systemName: "sparkle").foregroundStyle(Color.claude)
                }
                Label("To share a tab, click the ✦ next to it in the sidebar (or right-click the tab or its page). Shared tabs show an orange ✦.", systemImage: "hand.point.up.left")
                    .foregroundStyle(.secondary)
            } header: {
                Text("Sharing Tabs")
            } footer: {
                Text("Claude isn't told about other tabs, and can't read, screenshot or use them. Sharing a bookmark's or favorite's tab shares the bookmark, so it stays shared whenever it's opened. Tabs Claude's actions open are shared too; tabs you open yourself (⌘T, your own clicks) never are. Private windows and files from your Mac are never shared. Don't share a tab where you'll fill in a password. Turning Claude off unshares every tab.")
                    .font(.footnote).foregroundStyle(.secondary)
            }
        }
        .formStyle(.grouped)
        .frame(height: 570)
    }
}
