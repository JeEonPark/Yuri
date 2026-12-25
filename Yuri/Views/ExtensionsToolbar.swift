import SwiftUI
import WebKit

/// Right end of the address bar: one button per enabled extension, plus the manager.
struct ExtensionsToolbar: View {
    @Environment(BrowserStore.self) private var store
    @State private var isManaging = false

    var body: some View {
        HStack(spacing: 0) {
            // The active profile's extensions.
            if let manager = store.extensions.extensions(of: store.activeProfile) {
                ForEach(manager.installed.filter(\.isEnabled)) { entry in
                    ExtensionActionButton(entry: entry, manager: manager)
                }
            }
            IconButton(systemName: "puzzlepiece.extension", help: "Extensions") {
                isManaging = true
            }
            .popover(isPresented: $isManaging, arrowEdge: .bottom) {
                ExtensionManagerView(manager: store.extensions.extensions(of: store.activeProfile))
                    .frame(width: 330)
                    .environment(store)
            }
        }
    }
}

struct ExtensionActionButton: View {
    let entry: InstalledExtension
    let manager: ProfileExtensions
    @Environment(BrowserStore.self) private var store
    @State private var isHovering = false

    var body: some View {
        // Read so the button refreshes when the extension updates its icon or badge.
        let _ = manager.actionRevision
        let _ = store.selectedTabID
        // This window's tab (another window on the profile may show another one).
        let tab = store.selectedTab
        let action = manager.action(for: entry, tab: tab)

        Button {
            Task {
                await SignInGuard.shared.extensionWillAct(in: store.selectedTab)
                manager.performAction(for: entry, tab: store.selectedTab)
            }
        } label: {
            ZStack(alignment: .bottomTrailing) {
                icon(action)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 16, height: 16)
                if let badge = action?.badgeText, !badge.isEmpty {
                    Text(badge)
                        .font(.system(size: 8, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 3)
                        .background(Capsule().fill(Color.red))
                        .offset(x: 6, y: 4)
                }
            }
            .frame(width: 26, height: 26)
            .background {
                ConcentricRectangle.concentric(minimum: 6)
                    .fill(.primary.opacity(isHovering ? 0.08 : 0))
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .opacity(action?.isEnabled == false ? 0.4 : 1)
        .help(action?.label ?? entry.name)
        .onHover { isHovering = $0 }
        // Extension popups open from this button.
        .background(PopupAnchor(id: entry.id, manager: manager))
    }

    private func icon(_ action: WKWebExtension.Action?) -> Image {
        if let image = action?.icon(for: CGSize(width: 16, height: 16)) ?? entry.icon {
            return Image(nsImage: image)
        }
        return Image(systemName: "puzzlepiece")
    }
}

/// Registers the button's AppKit view so the extension's popup can point at it.
private struct PopupAnchor: NSViewRepresentable {
    let id: String
    let manager: ProfileExtensions

    func makeNSView(context: Context) -> NSView {
        let view = NSView()
        manager.registerPopupAnchor(view, for: id)
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {
        manager.registerPopupAnchor(view, for: id)
    }
}

// MARK: - Manager

struct ExtensionManagerView: View {
    let manager: ProfileExtensions?
    @Environment(BrowserStore.self) private var store
    @State private var input = ""

    var body: some View {
        if let manager {
            content(manager)
        } else {
            Text("Extensions don't run in private windows.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .padding(16)
        }
    }

    @ViewBuilder private func content(_ manager: ProfileExtensions) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("Extensions")
                    .font(.system(size: 13, weight: .semibold))
                Text("For the “\(manager.profileName)” profile")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            // On a Chrome Web Store detail page: one-click install.
            if let webStoreID = CRXInstaller.webStoreID(for: store.selectedTab?.url),
               !manager.installed.contains(where: { $0.id == webStoreID }) {
                Button {
                    Task { await manager.installFromWebStore(webStoreID) }
                } label: {
                    Label("Add This Extension to Yuri", systemImage: "plus.circle.fill")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .disabled(manager.isInstalling)
            }

            if manager.installed.isEmpty {
                Text("No extensions yet. Open one on the Chrome Web Store, or paste its link below.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                VStack(spacing: 6) {
                    ForEach(manager.installed) { entry in
                        ExtensionRow(entry: entry, manager: manager)
                    }
                }
            }

            Divider()

            HStack(spacing: 6) {
                TextField("Web Store link or extension ID", text: $input)
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(install)
                Button("Install", action: install)
                    .disabled(input.trimmingCharacters(in: .whitespaces).isEmpty || manager.isInstalling)
            }

            HStack {
                Button("Load Unpacked…", action: loadUnpacked)
                    .disabled(manager.isInstalling)
                Spacer()
                if manager.isInstalling {
                    ProgressView().controlSize(.small)
                    Text("Installing…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if let error = manager.lastError {
                Text(error)
                    .font(.system(size: 11))
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(16)
    }

    private func install() {
        guard let manager else { return }
        let text = input
        Task {
            await manager.installFromWebStore(text)
            if manager.lastError == nil { input = "" }
        }
    }

    private func loadUnpacked() {
        if let manager { Self.loadUnpacked(into: manager) }
    }

    /// Asks for an unpacked extension folder and installs it.
    static func loadUnpacked(into manager: ProfileExtensions) {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.message = "Choose an unpacked extension folder (with manifest.json)"
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task { await manager.installFromFolder(folder) }
    }
}

struct ExtensionRow: View {
    let entry: InstalledExtension
    let manager: ProfileExtensions

    var body: some View {
        HStack(spacing: 10) {
            Group {
                if let icon = entry.icon {
                    Image(nsImage: icon).resizable().interpolation(.high)
                } else {
                    Image(systemName: "puzzlepiece.extension").foregroundStyle(.secondary)
                }
            }
            .frame(width: 20, height: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(entry.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                if !entry.version.isEmpty {
                    Text(entry.version)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 6)

            if entry.isEnabled, entry.context.optionsPageURL != nil {
                Button {
                    if let url = entry.context.optionsPageURL {
                        _ = manager.openTab(url)
                    }
                } label: {
                    Image(systemName: "gearshape")
                }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("Options")
            }

            Toggle("", isOn: Binding(
                get: { entry.isEnabled },
                set: { enabled in Task { await manager.setEnabled(enabled, id: entry.id) } }
            ))
            .toggleStyle(.switch)
            .controlSize(.mini)
            .labelsHidden()

            Button {
                try? manager.remove(id: entry.id)
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Remove")
        }
    }
}
