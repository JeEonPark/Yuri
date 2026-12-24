import SwiftUI
import UniformTypeIdentifiers

/// The downloads button in the address bar: appears once something was downloaded this
/// session, shows progress while files come in, and opens the list.
struct DownloadsButton: View {
    @Environment(BrowserStore.self) private var store
    @State private var isPresented = false
    @State private var isHovering = false
    private var downloads: DownloadManager { .shared }

    var body: some View {
        HStack(spacing: 0) {
            // Always here, so ⌥⌘L can open the list before anything was downloaded.
            Color.clear.frame(width: 0, height: 0)
            if !downloads.items(in: store).isEmpty || isPresented {
                button
            }
        }
        .onChange(of: downloads.showRequest) {
            // Only the window in front answers ⌥⌘L.
            if store.window?.isKeyWindow ?? false { isPresented = true }
        }
        // A private window that closed leaves nothing behind in the list.
        .onAppear { downloads.pruneEndedPrivateDownloads() }
        .onDisappear {
            guard store.isPrivate else { return }
            // Its store goes away just after its window.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                DownloadManager.shared.pruneEndedPrivateDownloads()
            }
        }
    }

    private var button: some View {
            Button {
                isPresented.toggle()
            } label: {
                let activeCount = downloads.activeCount(in: store)
                let activeFraction = downloads.activeFraction(in: store)
                ZStack {
                    if activeCount > 0 {
                        Circle()
                            .stroke(.primary.opacity(0.15), lineWidth: 2)
                        Circle()
                            .trim(from: 0, to: activeFraction ?? 0.08)
                            .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 2, lineCap: .round))
                            .rotationEffect(.degrees(-90))
                            .animation(.easeOut(duration: 0.2), value: activeFraction)
                    }
                    Image(systemName: "arrow.down")
                        .font(.system(size: activeCount > 0 ? 8 : 11, weight: .bold))
                }
                .frame(width: 15, height: 15)
                .frame(width: 26, height: 26)
                .background {
                    ConcentricRectangle.concentric(minimum: 6)
                        .fill(.primary.opacity(isHovering ? 0.08 : 0))
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .help("Downloads (⌥⌘L)")
            .onHover { isHovering = $0 }
            .popover(isPresented: $isPresented, arrowEdge: .bottom) {
                DownloadsList(store: store)
            }
    }
}

struct DownloadsList: View {
    /// The window whose downloads are listed.
    let store: BrowserStore
    private var downloads: DownloadManager { .shared }

    var body: some View {
        let items = downloads.items(in: store)
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Downloads")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                if items.contains(where: { $0.state != .downloading }) {
                    Button("Clear") { downloads.clear(in: store) }
                        .buttonStyle(.plain)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.top, 12)
            .padding(.bottom, 6)

            if items.isEmpty {
                Text("No downloads")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 22)
            } else {
                ScrollView {
                    VStack(spacing: 2) {
                        ForEach(items) { item in
                            DownloadRow(item: item)
                        }
                    }
                    .padding(.horizontal, 6)
                }
                .frame(maxHeight: 360)
                .fixedSize(horizontal: false, vertical: true)
            }

            Divider().padding(.top, 6)
            Button {
                NSWorkspace.shared.open(DownloadManager.folder)
            } label: {
                Label("Show Downloads Folder", systemImage: "folder")
                    .font(.system(size: 12))
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .frame(width: 320)
    }
}

private struct DownloadRow: View {
    let item: DownloadItem
    @State private var isHovering = false
    private var downloads: DownloadManager { .shared }

    var body: some View {
        HStack(spacing: 10) {
            icon
                .frame(width: 28, height: 28)
            VStack(alignment: .leading, spacing: 3) {
                Text(item.filename)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(item.state == .finished && !item.fileExists ? .secondary : .primary)
                if item.state == .downloading {
                    ProgressView(value: item.fraction ?? 0)
                        .progressViewStyle(.linear)
                        .controlSize(.mini)
                }
                Text(status)
                    .font(.system(size: 11))
                    .foregroundStyle(isFailed ? AnyShapeStyle(.red) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            actions
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(.primary.opacity(isHovering ? 0.06 : 0))
        }
        .contentShape(.rect)
        .onHover { isHovering = $0 }
        .onTapGesture(count: 1) { downloads.open(item) }
        .onDrag {
            // Drag the finished file out to Finder, Mail, …
            guard item.state == .finished, let url = item.destination, item.fileExists else { return NSItemProvider() }
            return NSItemProvider(contentsOf: url) ?? NSItemProvider()
        }
        .contextMenu {
            if item.state == .finished, item.fileExists {
                Button("Open") { downloads.open(item) }
            }
            Button("Show in Finder") { downloads.reveal(item) }
            if let source = item.sourceURL, !["blob", "data"].contains(source.scheme ?? "") {
                Button("Copy Address") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(source.absoluteString, forType: .string)
                }
            }
            Divider()
            Button("Remove from List") { downloads.remove(item) }
        }
    }

    private var isFailed: Bool {
        if case .failed = item.state { true } else { false }
    }

    @ViewBuilder private var icon: some View {
        if let destination = item.destination, item.state == .finished, item.fileExists {
            Image(nsImage: NSWorkspace.shared.icon(forFile: destination.path))
                .resizable()
        } else {
            let type = UTType(filenameExtension: (item.filename as NSString).pathExtension) ?? .data
            Image(nsImage: NSWorkspace.shared.icon(for: type))
                .resizable()
                .opacity(0.6)
        }
    }

    @ViewBuilder private var actions: some View {
        switch item.state {
        case .downloading:
            RowButton(systemName: "xmark", help: "Cancel") { downloads.cancel(item) }
        case .finished:
            RowButton(systemName: "magnifyingglass", help: "Show in Finder") { downloads.reveal(item) }
        case .failed, .cancelled:
            if item.canRetry {
                RowButton(systemName: "arrow.clockwise", help: item.canResume ? "Resume" : "Retry") { downloads.retry(item) }
            }
        }
    }

    private var status: String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        switch item.state {
        case .downloading:
            let received = formatter.string(fromByteCount: item.receivedBytes)
            guard item.totalBytes > 0 else { return received }
            return "\(received) of \(formatter.string(fromByteCount: item.totalBytes))"
        case .finished:
            if !item.fileExists { return "Moved or deleted" }
            return formatter.string(fromByteCount: max(item.totalBytes, item.receivedBytes))
        case .failed(let reason):
            return "Failed — \(reason)"
        case .cancelled:
            return "Cancelled"
        }
    }
}
