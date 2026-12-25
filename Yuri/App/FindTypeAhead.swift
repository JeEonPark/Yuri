import AppKit
import Carbon.HIToolbox

/// Keeps what is typed right after ⌘F for the find field. ⌘F goes to the page first (it may
/// have its own find), and the find bar opens only after the page's answer: letters typed
/// meanwhile went into the page. They wait here until the find field has the keyboard, or
/// until the page says ⌘F was its own, and are then sent on as they were, in order.
@MainActor
enum FindTypeAhead {
    /// The ⌘F being waited for.
    private static var trigger: NSEvent?
    private static var held: [NSEvent] = []
    private static var giveUp: Task<Void, Never>?

    /// True when `event` waits (the caller drops it). Starts waiting at a ⌘F.
    static func holds(_ event: NSEvent, in window: NSWindow) -> Bool {
        if let trigger, trigger.window === window {
            // WebKit sends keys the page didn't use through the app again: ⌘F itself, and
            // ones typed before it.
            guard event !== trigger, event.timestamp >= trigger.timestamp else { return false }
            held.append(event)
            return true
        }
        let flags = event.modifierFlags.intersection([.command, .control, .option, .shift])
        guard flags == .command, ShortcutRouter.keyCode(of: event) == kVK_ANSI_F,
              // Held down, the page script doesn't report it again.
              !(event.isARepeat && ShortcutRouter.pageHasFocus(in: window)),
              (BrowserStore.store(for: window)?.selectedTab ?? MiniBrowser.browser(for: window)?.tab)?.hasContent == true
        else { return false }
        finish()
        trigger = event
        // Only for a page that doesn't answer (it hangs): the keyboard must not hang with it.
        giveUp = Task {
            try? await Task.sleep(for: .seconds(1))
            if !Task.isCancelled { finish() }
        }
        return false
    }

    static func release(in window: NSWindow) {
        if trigger?.window === window { finish() }
    }

    private static func finish() {
        giveUp?.cancel()
        giveUp = nil
        trigger = nil
        let events = held
        held = []
        // Through the key monitor again: a shortcut among them works, another ⌘F waits again.
        for event in events { NSApp.sendEvent(event) }
    }
}

extension NSWindow {
    /// The window itself, or the one a popover belongs to.
    var browserWindow: NSWindow {
        var window = self
        while let parent = window.parent { window = parent }
        return window
    }
}
