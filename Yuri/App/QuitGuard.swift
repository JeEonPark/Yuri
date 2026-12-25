import AppKit
import SwiftUI
import Carbon.HIToolbox

/// ⌘Q asks for a second ⌘Q, so one pressed by accident doesn't close everything. Only the
/// key: Quit in the menu or the Dock, an update's restart and logging out don't come here.
///
/// The key is taken before the page sees it, so a page can neither block it nor answer it.
@MainActor
enum QuitGuard {
    /// How long the message stays, and a second ⌘Q counts.
    private static let wait: Duration = .seconds(2)
    private static let message = "Press ⌘Q again to quit"

    private static var panel: NSPanel?
    private static var timeout: Task<Void, Never>?
    private static var closeObserver: NSObjectProtocol?

    /// True when `event` was a ⌘Q dealt with here (the caller drops it).
    static func handles(_ event: NSEvent) -> Bool {
        guard event.modifierFlags.intersection([.command, .control, .option, .shift]) == .command,
              ShortcutRouter.keyCode(of: event) == kVK_ANSI_Q,
              BrowserSettings.currentAsksBeforeQuitting else { return false }
        // Held down, it's still the first press.
        if event.isARepeat { return true }
        // An alert is up (the question about downloads), or there is nothing to lose.
        guard NSApp.modalWindow == nil, hasOpenWindow else { return false }
        if panel != nil {
            dismiss()
            NSApp.terminate(nil)
        } else {
            ask(over: (event.window ?? NSApp.keyWindow ?? NSApp.mainWindow)?.browserWindow)
        }
        return true
    }

    /// Minimized ones count; the invisible window Claude works in (AutomationStage) has no title bar.
    private static var hasOpenWindow: Bool {
        NSApp.windows.contains { ($0.isVisible || $0.isMiniaturized) && $0.styleMask.contains(.titled) }
    }

    private static func ask(over window: NSWindow?) {
        let panel = makePanel()
        self.panel = panel
        // With every window minimized: on the screen itself.
        let window = window?.isVisible == true ? window : nil
        if let area = window?.frame ?? NSScreen.main?.visibleFrame {
            let size = panel.frame.size
            panel.setFrameOrigin(CGPoint(x: (area.midX - size.width / 2).rounded(), y: (area.midY - size.height / 2).rounded()))
        }
        if let window {
            window.addChildWindow(panel, ordered: .above)
            closeObserver = NotificationCenter.default.addObserver(
                forName: NSWindow.willCloseNotification, object: window, queue: .main
            ) { _ in
                MainActor.assumeIsolated { dismiss() }
            }
        } else {
            panel.orderFront(nil)
        }
        fade(panel, to: 1)
        NSAccessibility.post(element: window ?? NSApp as Any, notification: .announcementRequested, userInfo: [
            .announcement: message, .priority: NSAccessibilityPriorityLevel.high.rawValue,
        ])
        timeout = Task {
            try? await Task.sleep(for: wait)
            if !Task.isCancelled { dismiss() }
        }
    }

    private static func dismiss() {
        timeout?.cancel()
        timeout = nil
        if let closeObserver { NotificationCenter.default.removeObserver(closeObserver) }
        closeObserver = nil
        guard let panel else { return }
        self.panel = nil
        fade(panel, to: 0) {
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    private static func fade(_ panel: NSPanel, to alpha: CGFloat, then done: @escaping @MainActor () -> Void = {}) {
        guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else {
            panel.alphaValue = alpha
            return done()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            panel.animator().alphaValue = alpha
        } completionHandler: {
            MainActor.assumeIsolated { done() }
        }
    }

    /// A window of its own, so it shows over any of Yuri's windows; it never takes the keyboard
    /// or the mouse.
    private static func makePanel() -> NSPanel {
        let content = NSHostingView(rootView: QuitMessage(text: message))
        let panel = NSPanel(
            contentRect: CGRect(origin: .zero, size: content.fittingSize),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false
        )
        panel.contentView = content
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.ignoresMouseEvents = true
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.fullScreenAuxiliary, .ignoresCycle]
        panel.alphaValue = 0
        return panel
    }
}

/// Looks like ToastView, larger and less see-through: it has to be noticed on any page.
private struct QuitMessage: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 15, weight: .medium))
            .padding(.horizontal, 22)
            .frame(height: 46)
            .background(.ultraThickMaterial, in: .capsule)
            .overlay { Capsule().stroke(.primary.opacity(0.12), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.18), radius: 10, y: 3)
            // Room for the shadow.
            .padding(20)
            .fixedSize()
    }
}
