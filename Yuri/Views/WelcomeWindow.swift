import SwiftUI

/// When the introduction opens by itself: once, the first time Yuri runs, and never for
/// someone who already used Yuri before it existed.
@MainActor
enum Welcome {
    static let windowID = "welcome"
    private static let shownKey = "WelcomeShown"
    private static var isFirstLaunch = false

    /// Called at launch, before anything is saved.
    static func noteLaunch(hasSession: Bool) {
        isFirstLaunch = !hasSession && !UserDefaults.standard.bool(forKey: shownKey)
    }

    /// True once: the introduction should open now.
    static func takeFirstLaunch() -> Bool {
        guard isFirstLaunch else { return false }
        isFirstLaunch = false
        UserDefaults.standard.set(true, forKey: shownKey)
        return true
    }
}

/// A short introduction: tabs, then Claude (what it does, turning it on, sharing tabs), then
/// links from other apps. Each step shows its one thing in a scene that plays once (see
/// WelcomeScenes). Every step can be skipped.
struct WelcomeView: View {
    enum Step: Int, CaseIterable {
        case tabs, claude, connect, share, links

        var title: String {
            switch self {
            case .tabs: "Your tabs are on the side"
            case .claude: "Claude can work in your tabs"
            case .connect: "Connect Claude Code"
            case .share: "Choose what Claude sees"
            case .links: "Links open in a mini window"
            }
        }

        var text: String {
            switch self {
            case .tabs: "Press ⌘T to search, open a site or find a tab."
            case .claude: "Ask in Claude Code. It reads, clicks and types in the page while you watch."
            case .connect: "Claude is off until you turn it on."
            case .share: "Click the ✦ next to a tab to share it. Press Stop at any time."
            case .links: "When Yuri is your default browser, links from other apps open in a small window. ⌘O moves the page into Yuri."
            }
        }

        /// Claude's color joins the profile's.
        var isAboutClaude: Bool { self == .claude || self == .connect || self == .share }

        var next: Step? { Step(rawValue: rawValue + 1) }
        var previous: Step? { Step(rawValue: rawValue - 1) }
        /// The Claude steps can be passed over together.
        var canSkipClaude: Bool { self == .claude || self == .connect }
    }

    @Environment(BrowserStore.self) private var store
    @Environment(\.dismissWindow) private var dismissWindow
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var step = Step.tabs
    @State private var hasCopied = false
    @AccessibilityFocusState private var isTitleFocused: Bool
    private let access = ClaudeAccess.shared

    var body: some View {
        VStack(spacing: 0) {
            ZStack { scene.id(step).transition(change) }
                .frame(maxWidth: .infinity, maxHeight: .infinity)

            VStack(spacing: 8) {
                Text(step.title)
                    .font(.system(size: 36, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                    .accessibilityFocused($isTitleFocused)
                Text(text)
                    .font(.system(size: 15))
                    .foregroundStyle(.primary.opacity(0.8))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 540)
                    .accessibilityLabel(text.replacing("✦", with: "sparkle button"))
                details.padding(.top, 10)
            }
            .id(step)
            .transition(change)

            buttons.padding(.top, 24)
        }
        .padding(.top, 8)
        .padding(.horizontal, 28)
        .padding(.bottom, 24)
        .frame(width: 780, height: 652)
        .background {
            WelcomeBackdrop(tint: store.activeProfile.tint.color, step: step, isClaudeOn: access.isEnabled)
                .animation(reduceMotion ? nil : .smooth(duration: 0.8), value: access.isEnabled)
                .ignoresSafeArea()
        }
        // Opened again later, it starts over.
        .onDisappear {
            step = .tabs
            hasCopied = false
        }
    }

    private var text: String {
        step == .connect && access.isEnabled ? "Claude is on. Run the command below in Terminal to connect." : step.text
    }

    private var change: AnyTransition { reduceMotion ? .opacity : AnyTransition(.blurReplace) }

    @ViewBuilder private var scene: some View {
        switch step {
        case .tabs: TabsScene(tint: store.activeProfile.tint)
        case .claude: ClaudeScene(tint: store.activeProfile.tint)
        case .connect: ConnectScene(hasCopied: hasCopied)
        case .share: ShareScene(tint: store.activeProfile.tint)
        case .links: LinksScene(tint: store.activeProfile.tint)
        }
    }

    // MARK: - Under the text

    @ViewBuilder private var details: some View {
        switch step {
        case .tabs:
            VStack(spacing: 10) {
                Text("Pick a color for \(store.activeProfile.name)")
                    .font(.system(size: 13, weight: .semibold))
                ProfileTintPicker(tint: tint, columns: ProfileTint.pickerOrder.count, spacing: 0)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
                    .fixedSize()
                    .welcomeGlass(in: .capsule)
            }
        case .claude:
            HStack(spacing: 5) {
                Text("You need Claude Code for this.").foregroundStyle(.primary.opacity(0.8))
                Button { store.openInMainWindow(AppInfo.claudeCode) } label: {
                    Text("Get Claude Code").underline()
                }
                .buttonStyle(.plain)
                .fontWeight(.semibold)
                .pointerStyle(.link)
            }
            .font(.system(size: 13))
        case .connect:
            card {
                LabeledContent("Let Claude use Yuri") {
                    ClaudeSwitch().labelsHidden().toggleStyle(.switch).tint(.claude)
                }
                .font(.system(size: 15, weight: .semibold))
                note(ClaudeSwitch.caution)
                if access.isEnabled {
                    VStack(alignment: .leading, spacing: 10) {
                        Divider()
                        ClaudeSetupRows { withAnimation(.spring(duration: 0.45, bounce: 0.35)) { hasCopied = true } }
                        note("Run it once, then start a new Claude Code session.")
                        ClaudeStatusRow()
                    }
                    .transition(change)
                }
            }
            .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.5, bounce: 0.15), value: access.isEnabled)
        case .share:
            note((access.isEnabled ? "" : "The ✦ appears when Claude is turned on. ")
                 + "Claude also sees your bookmarks. Private windows are never shared. Don't share a tab where you'll fill in a password.")
                .multilineTextAlignment(.center)
                .frame(maxWidth: 540)
        case .links:
            card {
                DefaultBrowserRow()
                note("Optional. macOS asks you to confirm. To see this again, choose Help → Welcome to Yuri.")
            }
        }
    }

    /// The profile's own color: the window behind changes with it.
    private var tint: Binding<ProfileTint> {
        Binding {
            store.activeProfile.tint
        } set: { new in
            withAnimation(reduceMotion ? nil : .smooth(duration: 0.45)) { store.activeProfile.tint = new }
            store.scheduleSave()
        }
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(.primary.opacity(0.75))
            .fixedSize(horizontal: false, vertical: true)
    }

    private func card(@ViewBuilder _ content: () -> some View) -> some View {
        VStack(alignment: .leading, spacing: 10, content: content)
            .labeledContentStyle(SpreadLabeledContentStyle())
            .font(.system(size: 13))
            .padding(16)
            .frame(width: 540)
            .welcomeGlass(in: .rect(cornerRadius: 20, style: .continuous))
    }

    // MARK: - Moving through

    private var buttons: some View {
        ZStack {
            HStack(spacing: 6) {
                ForEach(Step.allCases, id: \.self) { dot in
                    Capsule()
                        .fill(.primary.opacity(dot == step ? 0.85 : 0.25))
                        .frame(width: dot == step ? 22 : 7, height: 7)
                }
                Text("\(step.rawValue + 1) of \(Step.allCases.count)")
                    .font(.system(size: 12, weight: .medium).monospacedDigit())
                    .foregroundStyle(.primary.opacity(0.75))
                    .padding(.leading, 6)
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Step \(step.rawValue + 1) of \(Step.allCases.count)")
            .accessibilityAddTraits(.isStaticText)

            HStack(spacing: 8) {
                if step.next != nil {
                    Button("Skip") { close() }
                        .keyboardShortcut(.cancelAction)
                        .help("Close this introduction")
                }
                if step.canSkipClaude {
                    Button("Skip Claude") { go(to: .links) }
                }
                Spacer()
                // The step is read when pressed: Return kept running the first step's action.
                if step.previous != nil {
                    Button("Back") { step.previous.map(go(to:)) }
                }
                if step.next != nil {
                    Button("Continue") { step.next.map(go(to:)) }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.glassProminent)
                } else {
                    Button("Done") { close() }
                        .keyboardShortcut(.defaultAction)
                        .buttonStyle(.glassProminent)
                }
            }
            .buttonStyle(.glass)
            .controlSize(.large)
        }
    }

    private func go(to step: Step) {
        withAnimation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.6, bounce: 0.18)) { self.step = step }
        // VoiceOver starts reading the new step from its title.
        isTitleFocused = true
    }

    private func close() { dismissWindow(id: Welcome.windowID) }
}

/// A row as in a settings form, outside of one.
private struct SpreadLabeledContentStyle: LabeledContentStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack {
            configuration.label
            Spacer(minLength: 12)
            configuration.content
        }
    }
}
