import SwiftUI

// The pictures in Welcome: a small Yuri made of glass that shows each step's one thing. A scene
// plays once and then rests; with Reduce Motion it is a still.

// MARK: - Material

extension View {
    /// Liquid Glass, or a solid surface with Reduce Transparency.
    func welcomeGlass(in shape: some Shape, tint: Color? = nil) -> some View {
        modifier(WelcomeGlass(shape: AnyShape(shape), tint: tint))
    }
}

private struct WelcomeGlass: ViewModifier {
    let shape: AnyShape
    let tint: Color?
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    func body(content: Content) -> some View {
        if reduceTransparency {
            content
                .background(Color(nsColor: .windowBackgroundColor), in: shape)
                .overlay { shape.stroke(.primary.opacity(0.2), lineWidth: 1) }
        } else {
            content.glassEffect(.regular.tint(tint), in: shape)
        }
    }
}

/// Behind everything: the profile's color, with Claude's beside it in the steps about Claude,
/// run together like light through glass. The light moves a little with each step.
struct WelcomeBackdrop: View {
    let tint: Color
    let step: WelcomeView.Step
    /// While connecting, Claude's color comes in as it's turned on.
    let isClaudeOn: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        if reduceTransparency {
            base.overlay(tint.opacity(0.14))
        } else {
            let own = tone(tint, 0.10), soft = tone(tint, 0.42), faint = tone(tint, 0.78)
            let accent = step.isAboutClaude ? tone(.claude, 0.10) : own
            let shift = Float(step.rawValue) / Float(WelcomeView.Step.allCases.count - 1)
            MeshGradient(
                width: 3, height: 3,
                points: [
                    [0, 0], [0.30 + 0.4 * shift, 0], [1, 0],
                    [0, 0.50 - 0.15 * shift], [0.62 - 0.25 * shift, 0.34 + 0.08 * shift], [1, 0.36 + 0.15 * shift],
                    [0, 1], [0.5, 1], [1, 1],
                ],
                colors: [own, soft, accent, soft, step == .connect && !isClaudeOn ? soft : accent, soft, faint, faint, faint]
            )
        }
    }

    private var base: Color { colorScheme == .dark ? Color(white: 0.10) : Color(white: 0.98) }

    /// `calm` of the way to the plain background: vivid at the top, quiet behind the text.
    private func tone(_ color: Color, _ calm: Double) -> Color {
        let color = colorScheme == .dark ? color.mix(with: .black, by: 0.22) : color.mix(with: .white, by: 0.15)
        return color.mix(with: base, by: calm)
    }
}

// MARK: - Playing

/// Runs a scene through its phases once, a pause before each, then offers to play it again.
/// Leaving the step or closing the window ends it.
private struct Played<Content: View>: View {
    let pauses: [Double]
    /// The phase that says the most by itself (Reduce Motion).
    let still: Int
    /// What VoiceOver says for the picture.
    let label: String
    @ViewBuilder let content: (Int) -> Content

    @State private var phase = 0
    @State private var run = 0
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        content(reduceMotion ? still : phase)
            .allowsHitTesting(false)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(label)
            .accessibilityAddTraits(.isImage)
            .overlay(alignment: .bottomTrailing) {
                if !reduceMotion, phase == pauses.count {
                    Button("Play Again", systemImage: "arrow.counterclockwise") { run += 1 }
                        .labelStyle(.iconOnly)
                        .buttonStyle(.glass)
                        .buttonBorderShape(.circle)
                        .help("Play again")
                        .offset(x: 48)
                        .transition(.opacity)
                }
            }
            .task(id: run) {
                guard !reduceMotion else { return }
                phase = 0
                for (index, pause) in pauses.enumerated() {
                    try? await Task.sleep(for: .seconds(pause))
                    guard !Task.isCancelled else { return }
                    withAnimation(.spring(duration: 0.55, bounce: 0.22)) { phase = index + 1 }
                }
            }
    }
}

// MARK: - A small Yuri

private struct DemoTab: Identifiable {
    let id: Int
    let title: String
    let symbol: String
    let tint: ProfileTint

    static let trip = DemoTab(id: 0, title: "Weekend trip", symbol: "map.fill", tint: .green)
    static let recipes = DemoTab(id: 1, title: "Recipes", symbol: "fork.knife", tint: .orange)
    static let calendar = DemoTab(id: 2, title: "Calendar", symbol: "calendar", tint: .red)
    static let trains = DemoTab(id: 3, title: "Train times", symbol: "tram.fill", tint: .blue)
}

private enum Demo {
    static let size = CGSize(width: 600, height: 340)
    static let sidebar: CGFloat = 186
    static let gutter: CGFloat = 8
    static let rowsTop: CGFloat = 52
    static let rowHeight: CGFloat = 34
    /// The page card, in the window's coordinates.
    static let page = CGRect(x: 202, y: 44, width: 390, height: 288)

    static func rowCenter(_ index: Int) -> CGFloat { rowsTop + rowHeight * (CGFloat(index) + 0.5) }
}

/// Yuri's window: the sidebar, the address bar and the page card on glass.
private struct DemoBrowser<Page: View>: View {
    let tabs: [DemoTab]
    var selected: Int?
    var hovered: Int?
    var shared: Int?
    var isClaudeWorking = false
    let tint: ProfileTint
    @ViewBuilder let page: Page

    var body: some View {
        HStack(spacing: Demo.gutter) {
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 6) {
                    ForEach(0..<3, id: \.self) { _ in Circle().fill(.primary.opacity(0.35)).frame(width: 9, height: 9) }
                }
                .padding(.leading, 10)
                .frame(height: Demo.rowsTop - Demo.gutter)
                ForEach(tabs) { row($0).transition(.move(edge: .leading).combined(with: .opacity)) }
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 6)
            .frame(width: Demo.sidebar, alignment: .leading)
            .frame(maxHeight: .infinity)
            .background(GlassSurface(tint: tint.color, strength: 0.4))
            .clipShape(.windowConcentric)

            VStack(spacing: Demo.gutter) {
                HStack(spacing: 10) {
                    Image(systemName: "chevron.left")
                    Image(systemName: "chevron.right")
                    Image(systemName: "arrow.clockwise")
                    Capsule().fill(.primary.opacity(0.16)).frame(width: 110, height: 6)
                    Spacer()
                }
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(GlassSurface(tint: tint.color, strength: 0.4))

                page
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .background(Color(nsColor: .textBackgroundColor))
                    .overlay { if isClaudeWorking { ClaudeOutline(isWorking: true, glows: false).transition(.opacity) } }
                    .clipShape(.windowConcentric)
            }
        }
        .padding(Demo.gutter)
        .frame(width: Demo.size.width, height: Demo.size.height)
        .containerShape(.rect(cornerRadius: 24, style: .continuous))
        .welcomeGlass(in: .rect(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.22), radius: 28, y: 16)
    }

    private func row(_ tab: DemoTab) -> some View {
        let isShared = shared == tab.id
        return HStack(spacing: 8) {
            Image(systemName: tab.symbol)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(tab.tint.color)
                .frame(width: 16)
            Text(tab.title).font(.system(size: 13)).lineLimit(1)
            Spacer(minLength: 0)
            if isShared || hovered == tab.id {
                Image(systemName: "sparkle")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(isShared ? AnyShapeStyle(Color.claude) : AnyShapeStyle(.tertiary))
                    .scaleEffect(isShared ? 1.15 : 1)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 8)
        .frame(height: Demo.rowHeight - 2)
        .background {
            RoundedRectangle(cornerRadius: 9, style: .continuous)
                .fill(isShared && isClaudeWorking ? Color.claude.opacity(0.14)
                      : .primary.opacity(selected == tab.id ? 0.12 : hovered == tab.id ? 0.06 : 0))
        }
        .overlay {
            if isShared, isClaudeWorking {
                RoundedRectangle(cornerRadius: 9, style: .continuous).stroke(Color.claude, lineWidth: 1.5)
            }
        }
        .padding(.vertical, 1)
    }
}

/// A page's shape without a page's words.
private struct DemoArticle: View {
    var tint = ProfileTint.green

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(LinearGradient(colors: [tint.color.opacity(0.75), tint.color.opacity(0.35)], startPoint: .top, endPoint: .bottom))
                .frame(height: 104)
            line(200, 0.4, height: 12)
            line(320, 0.16)
            line(300, 0.16)
            line(240, 0.16)
            Spacer(minLength: 0)
        }
        .padding(22)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func line(_ width: CGFloat, _ opacity: Double, height: CGFloat = 8) -> some View {
        Capsule().fill(.primary.opacity(opacity)).frame(maxWidth: width).frame(height: height)
    }
}

/// The person's own pointer.
private struct DemoPointer: View {
    let point: CGPoint

    var body: some View {
        let cursor = NSCursor.arrow
        Image(nsImage: cursor.image)
            .offset(x: cursor.image.size.width / 2 - cursor.hotSpot.x, y: cursor.image.size.height / 2 - cursor.hotSpot.y)
            .position(point)
    }
}

private struct DemoKeys: View {
    let keys: [String]
    let isPressed: Bool

    var body: some View {
        HStack(spacing: 8) {
            ForEach(keys, id: \.self) { key in
                Text(key)
                    .font(.system(size: 26, weight: .semibold, design: .rounded))
                    .frame(width: 58, height: 58)
                    .welcomeGlass(in: .rect(cornerRadius: 16, style: .continuous))
            }
        }
        .shadow(color: .black.opacity(0.2), radius: isPressed ? 4 : 14, y: isPressed ? 2 : 9)
        .scaleEffect(isPressed ? 0.92 : 1)
    }
}

// MARK: - Scenes

/// Tabs come into the sidebar; ⌘T opens the search, and what it finds becomes a tab.
struct TabsScene: View {
    let tint: ProfileTint
    private static let query = "train times"

    var body: some View {
        // 1–3 tabs, 4 keys, 5 pressed: the search opens, 6 typed, 7 the new tab.
        Played(
            pauses: [0.35, 0.14, 0.14, 0.6, 0.45, 0.35, 1.4], still: 6,
            label: "Tabs in Yuri's sidebar, and the search that ⌘T opens over the page"
        ) { phase in
            let isSearching = phase == 5 || phase == 6
            DemoBrowser(
                tabs: Array([DemoTab.trip, .recipes, .calendar].prefix(phase)) + (phase >= 7 ? [.trains] : []),
                selected: phase >= 7 ? DemoTab.trains.id : DemoTab.trip.id, tint: tint
            ) {
                ZStack {
                    if phase >= 7 {
                        DemoArticle(tint: .blue).transition(.opacity)
                    } else if phase >= 1 {
                        DemoArticle(tint: .green).transition(.opacity)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if isSearching {
                    HStack(spacing: 12) {
                        Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                        Text(phase >= 6 ? Self.query : "Search or enter address")
                            .foregroundStyle(phase >= 6 ? .primary : .secondary)
                            .contentTransition(.opacity)
                        Spacer(minLength: 0)
                    }
                    .font(.system(size: 18))
                    .padding(.horizontal, 18)
                    .frame(width: 340, height: 54)
                    .background(.thickMaterial, in: .rect(cornerRadius: 18, style: .continuous))
                    .shadow(color: .black.opacity(0.28), radius: 24, y: 12)
                    .position(x: Demo.page.midX, y: Demo.page.minY + 76)
                    .transition(.scale(scale: 0.9, anchor: .top).combined(with: .opacity))
                }
            }
            .overlay(alignment: .bottomTrailing) {
                if (4...6).contains(phase) {
                    DemoKeys(keys: ["⌘", "T"], isPressed: phase == 5)
                        .offset(x: 24, y: 18)
                        .transition(.scale(scale: 0.8).combined(with: .opacity))
                }
            }
        }
    }
}

/// Asked in Claude Code, Claude fills in a form on the page.
struct ClaudeScene: View {
    let tint: ProfileTint
    private static let fields = [("Name", "Alex Kim"), ("Arriving", "Friday, 6 pm"), ("Guests", "2")]

    var body: some View {
        // 1 asked, 2 Claude comes, then a click and typing in each field.
        Played(
            pauses: [0.5, 0.9, 0.7, 0.35, 0.6, 0.35, 0.6, 0.35], still: 8,
            label: "Asked in Claude Code to fill in a form, Claude does it on the page with its orange cursor"
        ) { phase in
            // Fields clicked and filled so far.
            let clicked = max(0, (phase - 1) / 2)
            let filled = max(0, (phase - 2) / 2)
            let field = max(0, min(clicked, 3) - 1)
            DemoBrowser(
                tabs: [.trip, .recipes, .calendar], selected: DemoTab.trip.id,
                shared: DemoTab.trip.id, isClaudeWorking: phase >= 2, tint: tint
            ) {
                VStack(alignment: .leading, spacing: 14) {
                    ForEach(Array(Self.fields.enumerated()), id: \.offset) { index, entry in
                        VStack(alignment: .leading, spacing: 5) {
                            Text(entry.0).font(.system(size: 11, weight: .medium)).foregroundStyle(.secondary)
                            ZStack(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 8, style: .continuous).fill(.primary.opacity(0.06))
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .stroke(phase >= 3 && field == index ? Color.claude : .primary.opacity(0.14), lineWidth: phase >= 3 && field == index ? 2 : 1)
                                if index < filled {
                                    Text(entry.1).font(.system(size: 14)).padding(.leading, 11).transition(.opacity)
                                }
                            }
                            .frame(height: 34)
                        }
                    }
                }
                .padding(.horizontal, 34)
            }
            .overlay(alignment: .topLeading) {
                if phase >= 2 {
                    ClaudeCursor(clicks: clicked)
                        .position(
                            x: phase < 3 ? Demo.page.maxX - 60 : Demo.page.minX + 200,
                            y: phase < 3 ? Demo.page.maxY - 30 : Demo.page.minY + 77 + CGFloat(field) * 69
                        )
                        .transition(.opacity)
                }
            }
            .overlay(alignment: .bottomLeading) {
                if phase >= 1 {
                    HStack(spacing: 10) {
                        Image(systemName: "terminal.fill").foregroundStyle(Color.claude)
                        Text("Fill in this form for my trip")
                    }
                    .font(.system(size: 14, weight: .medium))
                    .padding(.horizontal, 18)
                    .frame(height: 46)
                    .welcomeGlass(in: .capsule)
                    .shadow(color: .black.opacity(0.2), radius: 14, y: 8)
                    .offset(x: -26, y: 14)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
        }
    }
}

/// Claude Code and Yuri, and whether they're joined. Follows the real switch and connection.
struct ConnectScene: View {
    let hasCopied: Bool
    private let access = ClaudeAccess.shared
    private let automation = AutomationState.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let isOn = access.isEnabled
        let isConnected = isOn && automation.connections > 0
        HStack(spacing: 0) {
            Image(systemName: "terminal.fill")
                .font(.system(size: 42, weight: .medium))
                .foregroundStyle(isOn ? AnyShapeStyle(Color.claude) : AnyShapeStyle(.secondary))
                .frame(width: 104, height: 104)
                .welcomeGlass(in: .rect(cornerRadius: 28, style: .continuous))
                .overlay(alignment: .topTrailing) {
                    if isOn, hasCopied {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 26))
                            .symbolRenderingMode(.palette)
                            .foregroundStyle(.white, Color.claude)
                            .offset(x: 8, y: -8)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            // Whole once Claude Code has connected; until then on its way.
            ZStack {
                Line().stroke(.primary.opacity(0.3), style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: [1, 11]))
                Line().trim(from: 0, to: isOn ? 1 : 0)
                    .stroke(Color.claude, style: StrokeStyle(lineWidth: 4, lineCap: .round, dash: isConnected ? [] : [1, 11]))
            }
            .frame(width: 130, height: 4)
            .padding(.horizontal, 14)
            Image(nsImage: GlassIcon.icon)
                .resizable()
                .frame(width: 128, height: 128)
                .scaleEffect(isOn ? 1 : 0.92)
        }
        .shadow(color: .black.opacity(0.18), radius: 18, y: 10)
        .animation(reduceMotion ? .easeInOut(duration: 0.2) : .spring(duration: 0.7, bounce: 0.3), value: isOn)
        .animation(reduceMotion ? nil : .smooth, value: isConnected)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(isConnected ? "Claude Code is connected to Yuri" : isOn ? "Yuri is ready for Claude Code" : "Claude Code isn't connected to Yuri")
        .accessibilityAddTraits(.isImage)
    }

    private struct Line: Shape {
        func path(in rect: CGRect) -> Path {
            Path { $0.move(to: CGPoint(x: rect.minX, y: rect.midY)); $0.addLine(to: CGPoint(x: rect.maxX, y: rect.midY)) }
        }
    }
}

/// The person shares a tab with its ✦, Claude works there, and Stop is in reach.
struct ShareScene: View {
    let tint: ProfileTint
    var body: some View {
        // 1 pointing at a tab, 2 shared, 3 Claude at work, 4 its click, 5 the pointer goes to Stop.
        Played(
            pauses: [0.7, 0.8, 0.9, 0.7, 0.9], still: 5,
            label: "A tab shared with its ✦ turns orange. The page Claude works in gets an orange outline and a Stop button."
        ) { phase in
            let row = DemoTab.recipes.id
            DemoBrowser(
                tabs: [.trip, .recipes, .calendar], selected: phase >= 3 ? row : DemoTab.trip.id,
                hovered: phase == 1 || phase == 2 ? row : nil, shared: phase >= 2 ? row : nil,
                isClaudeWorking: phase >= 3, tint: tint
            ) {
                ZStack {
                    if phase >= 3 {
                        DemoArticle(tint: .orange).transition(.opacity)
                    } else {
                        DemoArticle(tint: .green).transition(.opacity)
                    }
                }
                .overlay(alignment: .top) {
                    if phase >= 3 {
                        ClaudeStatusPill(activity: nil) {}
                            .padding(.top, 14)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                ZStack {
                    if phase >= 3 {
                        ClaudeCursor(clicks: phase >= 4 ? 1 : 0)
                            .position(x: Demo.page.minX + (phase >= 4 ? 130 : 280), y: Demo.page.minY + (phase >= 4 ? 176 : 240))
                            .transition(.opacity)
                    }
                    DemoPointer(point: pointer(phase))
                }
            }
        }
    }

    private func pointer(_ phase: Int) -> CGPoint {
        switch phase {
        case 0: CGPoint(x: 330, y: 260)
        case 1...4: CGPoint(x: Demo.sidebar - 14, y: Demo.rowCenter(1) + 2)
        default: CGPoint(x: Demo.page.midX + 118, y: Demo.page.minY + 34)
        }
    }
}

/// A link clicked in another app opens in a mini window.
struct LinksScene: View {
    let tint: ProfileTint
    var body: some View {
        // 1 pointing at the link, 2 the mini window.
        Played(
            pauses: [0.7, 0.75], still: 2,
            label: "A link clicked in another app opens in a mini window beside it"
        ) { phase in
            ZStack(alignment: .topLeading) {
                message
                    .position(x: 160, y: 150)
                if phase >= 2 {
                    miniWindow
                        .transition(.offset(x: -70, y: 16).combined(with: .opacity))
                        .position(x: 440, y: 160)
                }
                DemoPointer(point: phase == 0 ? CGPoint(x: 260, y: 290) : CGPoint(x: 170, y: 184))
            }
            .frame(width: Demo.size.width, height: 320)
        }
    }

    private var message: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: "bubble.left.fill").foregroundStyle(ProfileTint.green.color)
                Text("Another app").fontWeight(.semibold)
            }
            .font(.system(size: 13))
            Text("Shall we stay here?").font(.system(size: 15))
            Text("example.com/cabin").font(.system(size: 15)).underline().foregroundStyle(Color(nsColor: .linkColor))
        }
        .padding(20)
        .frame(width: 270, alignment: .leading)
        .background(Color(nsColor: .textBackgroundColor), in: .rect(cornerRadius: 22, style: .continuous))
        .shadow(color: .black.opacity(0.18), radius: 20, y: 10)
    }

    private var miniWindow: some View {
        VStack(spacing: Demo.gutter) {
            HStack(spacing: 6) {
                ForEach(0..<3, id: \.self) { _ in Circle().fill(.primary.opacity(0.35)).frame(width: 9, height: 9) }
                Spacer()
                Label("Open in Yuri", systemImage: "arrow.up.forward")
                    .font(.system(size: 11, weight: .medium))
            }
            .padding(.horizontal, 10)
            .frame(height: 30)
            .background(GlassSurface(tint: tint.color, strength: 0.4))
            DemoArticle(tint: .teal)
                .frame(maxHeight: .infinity)
                .background(Color(nsColor: .textBackgroundColor))
                .clipShape(.windowConcentric)
        }
        .padding(Demo.gutter)
        .frame(width: 270, height: 310)
        .containerShape(.rect(cornerRadius: 24, style: .continuous))
        .welcomeGlass(in: .rect(cornerRadius: 24, style: .continuous))
        .shadow(color: .black.opacity(0.25), radius: 26, y: 14)
    }
}
