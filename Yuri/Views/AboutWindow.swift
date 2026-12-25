import SwiftUI

/// About Yuri: what it is, who made it, which version, and whether there's a newer one.
/// Yuri (유리) is Korean for glass; the icon here behaves like a piece of it.
struct AboutView: View {
    static let windowID = "about"

    /// Opens a page in Yuri itself.
    let open: (URL) -> Void
    @State private var line = 0

    private static let lines = [
        "A see-through little browser for the Mac.",
        "Handle with care.",
        "Wipe with a soft cloth.",
        "No Chromium was shattered.",
        "Tabs may be closer than they appear.",
    ]

    var body: some View {
        VStack(spacing: 0) {
            GlassIcon { withAnimation(.snappy(duration: 0.2)) { line = (line + 1) % Self.lines.count } }
                .padding(.bottom, 14)

            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("Yuri").font(.system(size: 30, weight: .bold))
                Text("유리").font(.system(size: 15, weight: .medium)).foregroundStyle(.secondary)
            }
            Text("noun, Korean: glass")
                .font(.system(size: 11)).italic()
                .foregroundStyle(.tertiary)

            Text("Built on WebKit, Safari's engine")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
                .padding(.top, 12)

            Text(Self.lines[line])
                .font(.system(size: 13))
                .id(line)
                .transition(.opacity)
                .padding(.top, 6)

            UpdateStatus(open: open)
                .padding(.top, 18)

            Divider().padding(.vertical, 18).padding(.horizontal, 24)

            HStack(spacing: 4) {
                Text("Made in Tokyo by")
                Button(AppInfo.maker) { open(AppInfo.makerSite) }.fontWeight(.semibold)
                Text("·")
                Button("Source") { open(AppInfo.source) }
            }
            .buttonStyle(AboutLinkStyle())
            .font(.system(size: 12))
            .foregroundStyle(.secondary)
        }
        .padding(.top, 40)
        .padding(.bottom, 24)
        .frame(width: 320)
        .background(GlassWindowBackground().ignoresSafeArea())
        .onDisappear { Updater.shared.dismissAnswer() }
    }
}

private struct AboutLinkStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .opacity(configuration.isPressed ? 0.5 : 1)
            .contentShape(.rect)
            .pointerStyle(.link)
    }
}

/// The app icon as a piece of glass: it leans toward the pointer and catches the light there.
private struct GlassIcon: View {
    let onTap: () -> Void
    @State private var pointer: CGPoint?
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let size: CGFloat = 116

    /// Drawn large once, from the app itself: NSApp's icon and SwiftUI both settle for a small version.
    private static let icon: NSImage = {
        let pixels = 512
        guard let bitmap = NSBitmapImageRep(
            bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
            hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
        ) else { return NSApp.applicationIconImage }
        let app = NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
        app.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
        NSGraphicsContext.restoreGraphicsState()
        let icon = NSImage(size: NSSize(width: 256, height: 256))
        icon.addRepresentation(bitmap)
        return icon
    }()

    /// −1…1 from the middle.
    private var lean: CGPoint {
        guard let pointer, !reduceMotion else { return .zero }
        return CGPoint(x: pointer.x / size * 2 - 1, y: pointer.y / size * 2 - 1)
    }

    var body: some View {
        Image(nsImage: Self.icon)
            .resizable()
            .frame(width: size, height: size)
            .overlay {
                RadialGradient(
                    colors: [.white.opacity(0.55), .clear],
                    center: UnitPoint(x: (lean.x + 1) / 2, y: (lean.y + 1) / 2), startRadius: 0, endRadius: size * 0.5
                )
                .blendMode(.softLight)
                .opacity(pointer == nil ? 0 : 1)
                .mask { Image(nsImage: Self.icon).resizable() }
            }
            .rotation3DEffect(.degrees(lean.x * 14), axis: (0, 1, 0), perspective: 0.6)
            .rotation3DEffect(.degrees(-lean.y * 14), axis: (1, 0, 0), perspective: 0.6)
            .contentShape(.rect)
            .onContinuousHover { phase in
                withAnimation(.smooth(duration: 0.18)) {
                    if case .active(let point) = phase { pointer = point } else { pointer = nil }
                }
            }
            .onTapGesture(perform: onTap)
            .accessibilityLabel("Yuri")
    }
}

/// The version, and the one thing to do about it.
private struct UpdateStatus: View {
    let open: (URL) -> Void
    private let updater = Updater.shared

    var body: some View {
        VStack(spacing: 8) {
            Text("Version \(AppInfo.version)")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .textSelection(.enabled)
            Group {
                switch updater.state {
                case .idle:
                    Button("Check for Updates") { Task { await updater.check() } }
                case .checking:
                    ProgressView().controlSize(.small)
                case .upToDate:
                    note("Crystal clear. This is the latest.")
                case .available(let release):
                    HStack(spacing: 8) {
                        Button("Update to \(release.version)") { updater.downloadUpdate() }
                            .buttonStyle(.borderedProminent)
                        Button("What's New") { open(release.page) }
                    }
                case .downloading(_, let progress):
                    HStack(spacing: 8) {
                        ProgressView(value: progress).frame(width: 140)
                        Button("Cancel") { updater.cancelDownload() }
                    }
                case .ready(let release):
                    Button("Restart to Get \(release.version)") { updater.restart() }
                        .buttonStyle(.borderedProminent)
                case .failed(let message), .downloadFailed(_, let message):
                    note(message)
                    Button("Open Downloads Page") { open(AppInfo.releases) }
                }
            }
            .controlSize(.small)
        }
        .frame(minHeight: 48, alignment: .top)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 24)
    }
}

/// In the sidebar while there's an update: get it, watch it, restart.
struct UpdateRow: View {
    private let updater = Updater.shared
    @Environment(\.openWindow) private var openWindow
    @State private var isHovering = false

    var body: some View {
        if updater.hasNews {
            Button(action: act) {
                HStack(spacing: 8) {
                    icon.frame(width: 16)
                    Text(title).font(.system(size: 13)).lineLimit(1)
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, 8)
                .frame(height: 32)
                .background {
                    ConcentricRectangle.concentric(minimum: 8)
                        .fill(Color.accentColor.opacity(isHovering ? 0.26 : 0.18))
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .onHover { isHovering = $0 }
            .help(help)
        }
    }

    private func act() {
        switch updater.state {
        case .available: updater.downloadUpdate()
        case .ready: updater.restart()
        // The whole reason, and where to get it by hand. Closing it offers the update again.
        case .downloadFailed: openWindow(id: AboutView.windowID)
        default: break
        }
    }

    @ViewBuilder private var icon: some View {
        if case .downloading(_, let progress) = updater.state {
            ProgressView(value: progress).progressViewStyle(.circular).controlSize(.mini)
        } else {
            Image(systemName: symbol).font(.system(size: 12, weight: .semibold))
        }
    }

    private var symbol: String {
        switch updater.state {
        case .ready: "arrow.clockwise"
        case .downloadFailed: "exclamationmark.triangle"
        default: "arrow.down"
        }
    }

    private var title: String {
        switch updater.state {
        case .available(let release): "Yuri \(release.version) is here"
        case .downloading: "Getting the update…"
        case .ready: "Restart to update"
        case .downloadFailed: "The update didn't work"
        default: ""
        }
    }

    private var help: String {
        switch updater.state {
        case .available(let release): "Download Yuri \(release.version)"
        case .ready: "Quits and opens again with your tabs"
        case .downloadFailed(_, let message): message
        default: ""
        }
    }
}
