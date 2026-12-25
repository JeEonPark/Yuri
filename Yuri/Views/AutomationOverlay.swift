import SwiftUI

/// Claude's color (the orange of its logo).
extension Color {
    static let claude = Color(red: 0.85, green: 0.47, blue: 0.34)
}

/// Over a page Claude is working in: an orange outline, Claude's cursor where it acts (with a
/// ripple on each click), and a pill saying what it's doing with a Stop button.
struct AutomationOverlay: View {
    let tab: BrowserTab
    private let state = AutomationState.shared

    var body: some View {
        if SignInGuard.shared.told.contains(tab.id), let reason = SignInGuard.shared.paused[tab.id] {
            SignInPill(reason: reason) { SignInGuard.shared.resumeByUser(tab) }
                .padding(.top, 12)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                .transition(.opacity.animation(.smooth(duration: 0.18)))
        } else if state.isActive(tab) {
            ZStack(alignment: .topLeading) {
                ClaudeOutline(isWorking: state.activity[tab.id] != nil)
                if let point = state.cursor[tab.id] {
                    ClaudeCursor(clicks: state.clicks[tab.id] ?? 0)
                        .position(point)
                        .animation(.smooth(duration: 0.14), value: point)
                        .transition(.opacity)
                }
            }
            .allowsHitTesting(false)
            .overlay(alignment: .top) {
                ClaudeStatusPill(activity: state.activity[tab.id]) { state.stop() }
                    .padding(.top, 12)
            }
            .transition(.opacity.animation(.smooth(duration: 0.18)))
        }
    }
}

struct ClaudeOutline: View {
    let isWorking: Bool
    /// Breathes for as long as it shows.
    var glows = true
    @State private var glow = false

    var body: some View {
        // The page card clips the outer half of the line: 4 points show inside its edge, with a
        // glow inward.
        ZStack {
            ConcentricRectangle.concentric(minimum: 8)
                .stroke(Color.claude.opacity(glow ? 0.45 : 0.2), lineWidth: 26)
                .blur(radius: 10)
            ConcentricRectangle.concentric(minimum: 8)
                .stroke(Color.claude.opacity(isWorking ? 1 : 0.85), lineWidth: 8)
        }
            .onAppear {
                guard glows else { return }
                withAnimation(.easeInOut(duration: 1.1).repeatForever(autoreverses: true)) { glow = true }
            }
    }
}

/// The classic arrow pointer, tip at the top left.
private struct Pointer: Shape {
    func path(in rect: CGRect) -> Path {
        let w = rect.width, h = rect.height
        var path = Path()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: h * 0.78))
        path.addLine(to: CGPoint(x: w * 0.28, y: h * 0.58))
        path.addLine(to: CGPoint(x: w * 0.46, y: h))
        path.addLine(to: CGPoint(x: w * 0.62, y: h * 0.93))
        path.addLine(to: CGPoint(x: w * 0.45, y: h * 0.54))
        path.addLine(to: CGPoint(x: w, y: h * 0.54))
        path.closeSubpath()
        return path.offsetBy(dx: rect.minX, dy: rect.minY)
    }
}

/// An arrow pointer in Claude's color; each click sends out a ring.
struct ClaudeCursor: View {
    let clicks: Int
    @State private var ripple = false

    var body: some View {
        ZStack(alignment: .topLeading) {
            Circle()
                .stroke(Color.claude, lineWidth: 2)
                .frame(width: 34, height: 34)
                .scaleEffect(ripple ? 1.2 : 0.3)
                .opacity(ripple ? 0 : 0.9)
                .offset(x: -17, y: -17)
            // The arrow's tip sits on the point.
            Pointer()
                .fill(Color.claude)
                .overlay { Pointer().stroke(.white, style: StrokeStyle(lineWidth: 1.5, lineJoin: .round)) }
                .frame(width: 16, height: 22)
                .shadow(color: .black.opacity(0.35), radius: 2, y: 1)
        }
        .frame(width: 0, height: 0, alignment: .topLeading)
        .onChange(of: clicks) {
            ripple = false
            withAnimation(.easeOut(duration: 0.32)) { ripple = true }
        }
    }
}

struct ClaudeStatusPill: View {
    let activity: String?
    let stop: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "sparkle")
                .font(.system(size: 13, weight: .bold))
                .symbolEffect(.pulse, isActive: activity != nil)
            Text(activity.map { "Claude is \($0.lowercased())…" } ?? "Claude is working in this tab")
                .font(.system(size: 13, weight: .semibold))
                .contentTransition(.opacity)
            Button(action: stop) {
                Text("Stop")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color.claude)
                    .padding(.horizontal, 12)
                    .frame(height: 24)
                    .background(.white, in: .capsule)
            }
            .buttonStyle(.plain)
            .help("Stop Claude")
        }
        .foregroundStyle(.white)
        .padding(.leading, 14)
        .padding(.trailing, 5)
        .frame(height: 34)
        .background(Color.claude, in: .capsule)
        .shadow(color: .claude.opacity(0.45), radius: 10, y: 3)
        .animation(.smooth(duration: 0.15), value: activity)
    }
}

/// In place of the pill above while the user signs in (see SignInGuard). It's Yuri's own view over
/// the page: pages, extensions and Claude's clicks, which go to the page itself, can't press it.
private struct SignInPill: View {
    let reason: SignInGuard.Reason
    let resume: () -> Void

    private var text: String {
        switch reason {
        case .signIn: "Signing in. Claude is paused"
        case .code: "Private details. Claude is paused"
        case .refreshed: "Page refreshed for a private sign-in. Claude is paused"
        }
    }

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "lock.fill")
                .font(.system(size: 12, weight: .bold))
            Text(text)
                .font(.system(size: 13, weight: .semibold))
            Button(action: resume) {
                Text("Resume")
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(Color(white: 0.2))
                    .padding(.horizontal, 12)
                    .frame(height: 24)
                    .background(.white, in: .capsule)
            }
            .buttonStyle(.plain)
            .focusable(false)
            .help("Let Claude go on in this tab now. It can read what's filled in.")
        }
        .foregroundStyle(.white)
        .padding(.leading, 14)
        .padding(.trailing, 5)
        .frame(height: 34)
        .background(Color(white: 0.2), in: .capsule)
        .shadow(color: .black.opacity(0.25), radius: 8, y: 2)
        .fixedSize()
    }
}

/// In the sidebar: an orange outline around the row of a tab Claude is working in.
private struct ClaudeWorkingOutline: ViewModifier {
    let tab: BrowserTab?

    func body(content: Content) -> some View {
        let active = tab.map(AutomationState.shared.isActive) ?? false
        content.overlay {
            if active {
                // Inside the row's edge: the sidebar's list clips anything past its sides.
                ConcentricRectangle.concentric(minimum: 8)
                    .stroke(Color.claude, lineWidth: 1.5)
                    .padding(0.75)
                    .background {
                        ConcentricRectangle.concentric(minimum: 8).fill(Color.claude.opacity(0.10))
                    }
                    .allowsHitTesting(false)
                    .transition(.opacity)
            }
        }
        .animation(.smooth(duration: 0.15), value: active)
    }
}

extension View {
    func claudeWorkingOutline(_ tab: BrowserTab?) -> some View {
        modifier(ClaudeWorkingOutline(tab: tab))
    }
}
