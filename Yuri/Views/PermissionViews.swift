import SwiftUI
import WebKit

// MARK: - Prompt over the page

/// Yes is only a click that was meant: not Return (a page can have the person press it, and an
/// unhandled Return reaches the window's default button), nor a click already on its way to the
/// page when the question came up over it.
private struct AllowButton: View {
    let title: String
    let action: () -> Void
    @State private var shown = ContinuousClock.now

    var body: some View {
        Button(title) { if ContinuousClock.now - shown > .milliseconds(600) { action() } }
            .buttonStyle(.borderedProminent)
            .onAppear { shown = .now }
    }
}

/// A site's request for the camera, microphone, location or screen, at the top left of
/// its page (under the address bar, like other browsers).
struct PermissionPrompt: View {
    let tab: BrowserTab
    let request: PermissionRequest

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                HStack(spacing: 4) {
                    ForEach(request.symbols, id: \.self) { symbol in
                        Image(systemName: symbol)
                    }
                }
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(minWidth: 18)
                Text(request.message)
                    .font(.system(size: 13))
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                if request.isRemembered {
                    // Two answers, both remembered for the site: "Allow This Time" next to
                    // "Allow" got picked by mistake, and the site asked again on every visit.
                    Button("Don't Allow") { tab.answer(request, with: .block) }
                    AllowButton(title: "Allow") { tab.answer(request, with: .allow) }
                } else {
                    Button("Don't Allow") { tab.answer(request, with: .dismiss) }
                    AllowButton(title: "Allow") { tab.answer(request, with: .allowOnce) }
                }
            }
            .controlSize(.regular)
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.primary.opacity(0.12), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
    }
}

/// "Open “Slack”?" when a page wants to open another app, with Chrome's "always allow"
/// box so the site doesn't ask again.
struct AppLinkPrompt: View {
    let tab: BrowserTab
    let request: AppLinkRequest
    @State private var always = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .top, spacing: 10) {
                Image(nsImage: request.appIcon)
                    .resizable()
                    .frame(width: 32, height: 32)
                VStack(alignment: .leading, spacing: 3) {
                    Text("Open “\(request.appName)”?")
                        .font(.system(size: 13, weight: .semibold))
                    Text("\(request.host) wants to open this app.")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            if request.canRemember {
                Toggle(isOn: $always) {
                    Text("Always allow \(request.host) to open links of this type in \(request.appName)")
                        .font(.system(size: 12))
                        .fixedSize(horizontal: false, vertical: true)
                }
                .toggleStyle(.checkbox)
            }
            HStack(spacing: 8) {
                Spacer(minLength: 0)
                Button("Cancel") { tab.answerAppLink(request, open: false, always: false) }
                    .keyboardShortcut(.cancelAction)
                AllowButton(title: "Open \(request.appName)") { tab.answerAppLink(request, open: true, always: always) }
            }
            .controlSize(.regular)
        }
        .padding(14)
        .frame(width: 360, alignment: .leading)
        .background(.regularMaterial, in: .rect(cornerRadius: 16, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous).stroke(.primary.opacity(0.12), lineWidth: 0.5)
        }
        .shadow(color: .black.opacity(0.16), radius: 12, y: 4)
    }
}

extension View {
    /// Shows the tab's first waiting permission request (or a request to open an app)
    /// over the page.
    func permissionPrompt(for tab: BrowserTab?) -> some View {
        overlay(alignment: .topLeading) {
            if let tab, let request = tab.permissionRequests.first {
                PermissionPrompt(tab: tab, request: request)
                    .padding(10)
                    .id(request.id)
                    .transition(.opacity.combined(with: .offset(y: -6)))
            } else if let tab, let request = tab.appLinkRequest {
                AppLinkPrompt(tab: tab, request: request)
                    .padding(10)
                    .id(request.id)
                    .transition(.opacity.combined(with: .offset(y: -6)))
            }
        }
        .animation(.easeOut(duration: 0.15), value: tab?.permissionRequests.first?.id)
        .animation(.easeOut(duration: 0.15), value: tab?.appLinkRequest?.id)
    }
}

// MARK: - Address bar: what the site is using

/// Shown in the address bar while the page uses the camera or microphone, or when the site
/// has remembered permissions. Its menu changes them.
struct SitePermissionsButton: View {
    let tab: BrowserTab
    @Environment(BrowserStore.self) private var store

    private var origin: String? { tab.originKey }

    private var remembered: [SitePermission] {
        guard let origin, let profile = tab.profile else { return [] }
        return SitePermission.allCases.filter { profile.decision(for: $0, origin: origin) != nil }
    }

    private var isCapturing: Bool { tab.cameraState != .none || tab.microphoneState != .none }

    /// Kinds of app links the site opens without asking.
    private var appLinks: [String] {
        guard let origin, let profile = tab.profile else { return [] }
        return (profile.allowedAppLinks[origin] ?? []).sorted()
    }

    var body: some View {
        if isCapturing || !remembered.isEmpty || !appLinks.isEmpty {
            Menu {
                menu
            } label: {
                HStack(spacing: 3) {
                    if tab.cameraState != .none {
                        Image(systemName: tab.cameraState == .muted ? "video.slash.fill" : "video.fill")
                            .foregroundStyle(tab.cameraState == .active ? .red : .secondary)
                    }
                    if tab.microphoneState != .none {
                        Image(systemName: tab.microphoneState == .muted ? "mic.slash.fill" : "mic.fill")
                            .foregroundStyle(tab.microphoneState == .active ? .red : .secondary)
                    }
                    if !isCapturing {
                        Image(systemName: "slider.horizontal.3")
                            .foregroundStyle(.secondary)
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 6)
                .frame(height: 26)
                .contentShape(.rect)
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
            .help("Site Permissions")
        }
    }

    @ViewBuilder private var menu: some View {
        if let host = tab.url?.host() {
            Text(host)
        }
        if tab.cameraState != .none {
            Button(tab.cameraState == .muted ? "Turn Camera Back On" : "Pause Camera") { tab.toggleCameraPause() }
            Button("Stop Camera") { tab.stopCamera() }
        }
        if tab.microphoneState != .none {
            Button(tab.microphoneState == .muted ? "Unmute Microphone" : "Mute Microphone") { tab.toggleMicrophoneMute() }
        }
        if isCapturing { Divider() }
        if let origin, let profile = tab.profile {
            ForEach(SitePermission.allCases) { permission in
                Picker(permission.name, selection: Binding(
                    get: { profile.decision(for: permission, origin: origin) },
                    set: { decision in
                        profile.setDecision(decision, for: permission, origin: origin)
                        store.scheduleSave()
                    }
                )) {
                    Text("Ask").tag(SitePermissionDecision?.none)
                    Text("Allow").tag(SitePermissionDecision?.some(.allow))
                    Text("Block").tag(SitePermissionDecision?.some(.block))
                }
            }
            if !appLinks.isEmpty {
                Divider()
                ForEach(appLinks, id: \.self) { scheme in
                    Button("Ask Before Opening \(scheme): Links") {
                        profile.setAllowsAppLinks(false, scheme: scheme, from: origin)
                        store.scheduleSave()
                    }
                }
            }
            Divider()
            Button("Reset Permissions for This Site") {
                for permission in SitePermission.allCases {
                    profile.setDecision(nil, for: permission, origin: origin)
                }
                profile.allowedAppLinks[origin] = nil
                store.scheduleSave()
            }
        }
    }
}

// MARK: - Sidebar rows: sound, camera, microphone

/// Small icons on a tab's row: the speaker (click to mute) and a red camera or microphone
/// while the page uses them.
struct TabMediaIndicator: View {
    let tab: BrowserTab

    var body: some View {
        HStack(spacing: 2) {
            if tab.cameraState == .active {
                Image(systemName: "video.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.red)
                    .frame(width: 16, height: 20)
                    .help("Using your camera")
            }
            if tab.microphoneState == .active {
                Image(systemName: "mic.fill")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.red)
                    .frame(width: 14, height: 20)
                    .help("Using your microphone")
            }
            if tab.isPlayingAudio || tab.isMuted {
                RowButton(
                    systemName: tab.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
                    help: tab.isMuted ? "Unmute Tab" : "Mute Tab"
                ) {
                    tab.toggleMute()
                }
            }
        }
    }
}
