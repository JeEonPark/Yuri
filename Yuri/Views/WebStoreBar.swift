import SwiftUI

/// On an extension's page in the Chrome Web Store: a button that adds it to Yuri. The store
/// only offers its own to Chrome and says other browsers can't use its extensions.
/// Yuri's own, over the page: nothing in the page can press it.
struct WebStoreBar: View {
    let tab: BrowserTab
    @Environment(BrowserStore.self) private var store
    @State private var dismissed: String?
    /// The one being added, or that couldn't be.
    @State private var adding: String?
    @State private var failure: String?

    var body: some View {
        if !store.isPrivate, let id = CRXInstaller.webStoreID(for: tab.url), dismissed != id,
           let extensions = store.extensions.extensions(of: tab.profile ?? store.activeProfile) {
            let isInstalled = extensions.installed.contains { $0.id == id }
            HStack(spacing: 12) {
                Image(systemName: isInstalled ? "checkmark.circle.fill" : "puzzlepiece.extension.fill")
                    .font(.system(size: 18))
                    .foregroundStyle(isInstalled ? AnyShapeStyle(.green) : AnyShapeStyle(.secondary))
                VStack(alignment: .leading, spacing: 2) {
                    Text(isInstalled ? "It's in Yuri" : "Yuri can use this one too")
                        .font(.system(size: 13, weight: .semibold))
                    Text(failure ?? (isInstalled ? "Its button is in the address bar." : "Never mind “Switch to Chrome”. Most extensions work here."))
                        .font(.system(size: 11))
                        .foregroundStyle(failure == nil ? AnyShapeStyle(.secondary) : AnyShapeStyle(.red))
                        .lineLimit(2)
                }
                if !isInstalled {
                    Button { add(id, to: extensions) } label: {
                        if adding == id { ProgressView().controlSize(.small).frame(width: 74) } else { Text("Add to Yuri").frame(minWidth: 74) }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(extensions.isInstalling)
                    .padding(.leading, 8)
                }
                IconButton(systemName: "xmark", help: "Hide", emphasized: true) { dismissed = id }
            }
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .frame(height: 56)
            .background(Color(nsColor: .windowBackgroundColor), in: .capsule)
            .overlay { Capsule().stroke(.primary.opacity(0.2), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.25), radius: 14, y: 4)
            .padding(.bottom, 24)
            .onChange(of: id) { failure = nil }
        }
    }

    private func add(_ id: String, to extensions: ProfileExtensions) {
        adding = id
        failure = nil
        Task {
            await extensions.installFromWebStore(id)
            adding = nil
            failure = extensions.installed.contains { $0.id == id } ? nil : extensions.lastError
        }
    }
}
