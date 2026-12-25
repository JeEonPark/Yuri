import AppKit
import WebKit

/// Mouse and keyboard events handed straight to one web view, the way AppKit would deliver
/// the user's own: the page sees trusted events. Nothing goes through the window server, so
/// the real pointer, the keyboard focus and other apps are untouched, and it works while Yuri
/// is in the background. Points are in the web view's coordinates (top left origin).
@MainActor
enum NativeInput {
    enum Button { case left, right }

    /// Claude's own key is on its way to the page (YuriWebView tells the person's by it).
    private(set) static var isPressing = false

    /// Claude's key presses, while WebKit still has them.
    private static let pressed = NSHashTable<NSEvent>(options: [.weakMemory, .objectPointerPersonality])

    /// WebKit sends a key the page didn't use through the app, the very same event. Claude's went
    /// straight to the page, so that is the first the app sees of it (see
    /// ShortcutRouter.isPageShortcutEcho, for the person's).
    static func isEcho(_ event: NSEvent) -> Bool { pressed.contains(event) }

    static func click(_ webView: WKWebView, at point: CGPoint, button: Button = .left, count: Int = 1,
                      modifiers: NSEvent.ModifierFlags = []) async {
        move(webView, to: point, modifiers: modifiers)
        if button == .right { suppressContextMenu(of: webView) }
        for clickCount in 1...max(1, count) {
            let (down, up): (NSEvent.EventType, NSEvent.EventType) = button == .left
                ? (.leftMouseDown, .leftMouseUp) : (.rightMouseDown, .rightMouseUp)
            guard let press = mouseEvent(down, in: webView, at: point, clickCount: clickCount, modifiers: modifiers),
                  let release = mouseEvent(up, in: webView, at: point, clickCount: clickCount, modifiers: modifiers)
            else { return }
            if button == .left {
                webView.mouseDown(with: press)
                webView.mouseUp(with: release)
            } else {
                webView.rightMouseDown(with: press)
                webView.rightMouseUp(with: release)
            }
        }
        await afterMouseEvents(webView)
    }

    /// The page sees the pointer move (hover menus, tooltips). WebKit only follows the pointer
    /// in the window in front, so in a background window the page gets JavaScript hover events
    /// instead (see PageAgent.hover).
    static func move(_ webView: WKWebView, to point: CGPoint, modifiers: NSEvent.ModifierFlags = []) {
        guard let event = mouseEvent(.mouseMoved, in: webView, at: point, clickCount: 0, modifiers: modifiers) else { return }
        webView.mouseMoved(with: event)
    }

    static func drag(_ webView: WKWebView, from start: CGPoint, to end: CGPoint) async {
        move(webView, to: start)
        guard let press = mouseEvent(.leftMouseDown, in: webView, at: start, clickCount: 1) else { return }
        webView.mouseDown(with: press)
        let steps = 12
        for step in 1...steps {
            let t = CGFloat(step) / CGFloat(steps)
            let point = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
            if let dragged = mouseEvent(.leftMouseDragged, in: webView, at: point, clickCount: 1) {
                webView.mouseDragged(with: dragged)
            }
            try? await Task.sleep(for: .milliseconds(16))
        }
        if let release = mouseEvent(.leftMouseUp, in: webView, at: end, clickCount: 1) {
            webView.mouseUp(with: release)
        }
        await afterMouseEvents(webView)
    }

    /// A scroll wheel turn at `point` (pixels; positive dy scrolls down).
    static func scroll(_ webView: WKWebView, at point: CGPoint, dx: CGFloat, dy: CGFloat) {
        guard let window = webView.window,
              let event = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2,
                                  wheel1: Int32(-dy), wheel2: Int32(-dx), wheel3: 0) else { return }
        let inWindow = webView.convert(point, to: nil)
        let onScreen = window.convertPoint(toScreen: inWindow)
        let primaryHeight = NSScreen.screens.first?.frame.height ?? 0
        event.location = CGPoint(x: onScreen.x, y: primaryHeight - onScreen.y)
        guard let wheel = NSEvent(cgEvent: event) else { return }
        webView.scrollWheel(with: wheel)
    }

    // MARK: - Keyboard

    /// Inserts text into the focused element as typed text, bypassing input methods (a Korean
    /// or Japanese input source would otherwise turn the letters into its own).
    static func insert(_ text: String, into webView: WKWebView) {
        let selector = NSSelectorFromString("insertText:replacementRange:")
        guard webView.responds(to: selector) else { return }
        typealias Insert = @convention(c) (AnyObject, Selector, AnyObject, NSRange) -> Void
        unsafeBitCast(webView.method(for: selector), to: Insert.self)(
            webView, selector, text as NSString, NSRange(location: NSNotFound, length: 0)
        )
    }

    /// Presses keys written like "Enter", "cmd+a", "shift+Tab", "ArrowDown", "Tab Tab Enter".
    /// Returns the names it didn't understand.
    @discardableResult
    static func press(_ keys: String, in webView: WKWebView) async -> [String] {
        var unknown: [String] = []
        for combo in keys.split(whereSeparator: { $0 == " " || $0 == "\n" }) {
            if AutomationState.shared.shouldHalt { break }
            // Never ⌘Q: keys the page doesn't use go on to the menu, and it's not Claude's to quit Yuri.
            guard let stroke = KeyStroke(String(combo)), !stroke.quits else {
                unknown.append(String(combo))
                continue
            }
            await press(stroke, in: webView)
        }
        return unknown
    }

    private static func press(_ stroke: KeyStroke, in webView: WKWebView) async {
        // Editing shortcuts run the editing command itself, as the Edit menu would.
        if let command = stroke.editingCommand {
            await execute(command, in: webView)
            return
        }
        guard let window = webView.window else { return }
        (webView as? YuriWebView)?.bypassesInputMethod(for: .milliseconds(400))
        for type in [NSEvent.EventType.keyDown, .keyUp] {
            guard let event = NSEvent.keyEvent(
                with: type, location: .zero, modifierFlags: stroke.modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: stroke.characters, charactersIgnoringModifiers: stroke.charactersIgnoringModifiers,
                isARepeat: false, keyCode: stroke.keyCode
            ) else { continue }
            isPressing = true
            defer { isPressing = false }
            if type == .keyDown {
                pressed.add(event)
                webView.keyDown(with: event)
            } else {
                webView.keyUp(with: event)
            }
        }
        try? await Task.sleep(for: .milliseconds(30))
    }

    /// Not public API (`_executeEditCommand:argument:completion:`): runs an editing command
    /// ("SelectAll", "Copy", "Paste", "Undo"…) in the page.
    static func execute(_ command: String, argument: String? = nil, in webView: WKWebView) async {
        let selector = NSSelectorFromString("_executeEditCommand:argument:completion:")
        guard webView.responds(to: selector) else { return }
        typealias Execute = @convention(c) (AnyObject, Selector, NSString, NSString?, (@convention(block) (Bool) -> Void)?) -> Void
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            let done: @convention(block) (Bool) -> Void = { _ in continuation.resume() }
            unsafeBitCast(webView.method(for: selector), to: Execute.self)(
                webView, selector, command as NSString, argument as NSString?, done
            )
        }
    }

    // MARK: - Plumbing

    private static func mouseEvent(_ type: NSEvent.EventType, in webView: WKWebView, at point: CGPoint,
                                   clickCount: Int, modifiers: NSEvent.ModifierFlags = []) -> NSEvent? {
        guard let window = webView.window else { return nil }
        let pressure: Float = (type == .leftMouseDown || type == .rightMouseDown || type == .leftMouseDragged) ? 1 : 0
        return NSEvent.mouseEvent(
            with: type, location: webView.convert(point, to: nil), modifierFlags: modifiers,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
            context: nil, eventNumber: 0, clickCount: clickCount, pressure: pressure
        )
    }

    /// A right click shows the page's menu in a real browser; here the page gets its
    /// contextmenu event, but AppKit's menu (which would hold the app until dismissed) stays shut.
    private static func suppressContextMenu(of webView: WKWebView) {
        (webView as? YuriWebView)?.suppressesNextContextMenu = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            (webView as? YuriWebView)?.suppressesNextContextMenu = false
        }
    }

    /// Not public API (`_doAfterProcessingAllPendingMouseEvents:`): waits until the page has
    /// handled the mouse events sent so far (at most a second).
    static func afterMouseEvents(_ webView: WKWebView) async {
        let selector = NSSelectorFromString("_doAfterProcessingAllPendingMouseEvents:")
        guard webView.responds(to: selector) else {
            try? await Task.sleep(for: .milliseconds(100))
            return
        }
        typealias After = @convention(c) (AnyObject, Selector, @convention(block) () -> Void) -> Void
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            var resumed = false
            let finish = {
                guard !resumed else { return }
                resumed = true
                continuation.resume()
            }
            let block: @convention(block) () -> Void = { DispatchQueue.main.async { finish() } }
            unsafeBitCast(webView.method(for: selector), to: After.self)(webView, selector, block)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { finish() }
        }
    }
}

/// One key combination: "cmd+shift+z", "Enter", "a", "F5".
struct KeyStroke {
    var keyCode: UInt16
    var characters: String
    var charactersIgnoringModifiers: String
    var modifiers: NSEvent.ModifierFlags
    var editingCommand: String?

    /// ⌘Q, or ⌥⌘Q (Quit and Keep Windows).
    var quits: Bool { modifiers.contains(.command) && keyCode == 12 }

    init?(_ text: String) {
        var parts = text.split(separator: "+", omittingEmptySubsequences: false).map(String.init)
        // "cmd++" means cmd and the plus key.
        if text.hasSuffix("++") { parts = Array(parts.dropLast(2)) + ["+"] }
        guard let keyName = parts.last, !keyName.isEmpty else { return nil }
        var modifiers: NSEvent.ModifierFlags = []
        for name in parts.dropLast() {
            switch name.lowercased() {
            case "cmd", "command", "meta", "super", "win": modifiers.insert(.command)
            case "ctrl", "control": modifiers.insert(.control)
            case "alt", "option", "opt": modifiers.insert(.option)
            case "shift": modifiers.insert(.shift)
            case "fn": modifiers.insert(.function)
            default: return nil
            }
        }
        guard let key = Self.key(named: keyName) else { return nil }
        if key.isShifted { modifiers.insert(.shift) }
        // Linux and Windows habits: ctrl+c and the like mean the Mac's cmd shortcuts.
        let letter = key.base.lowercased()
        if modifiers.contains(.control), !modifiers.contains(.command), ["a", "c", "v", "x", "z", "y"].contains(letter) {
            modifiers.remove(.control)
            modifiers.insert(.command)
        }
        keyCode = key.code
        self.modifiers = modifiers.union(key.extraFlags)
        let shifted = modifiers.contains(.shift)
        charactersIgnoringModifiers = shifted ? key.shiftedCharacter : key.base
        if modifiers.contains(.control), let scalar = letter.unicodeScalars.first, letter.count == 1,
           ("a"..."z").contains(letter) {
            characters = String(UnicodeScalar(UInt8(scalar.value) & 0x1F))
        } else if modifiers.contains(.command) {
            characters = key.base
        } else {
            characters = charactersIgnoringModifiers
        }
        if modifiers.subtracting([.shift]) == .command {
            editingCommand = switch (letter, shifted) {
            case ("a", false): "SelectAll"
            case ("c", false): "Copy"
            case ("x", false): "Cut"
            case ("v", false): "Paste"
            case ("z", false): "Undo"
            case ("z", true), ("y", false): "Redo"
            default: nil
            }
        }
    }

    private struct Key {
        var code: UInt16
        var base: String
        var shiftedCharacter: String
        var isShifted = false
        var extraFlags: NSEvent.ModifierFlags = []
    }

    private static func function(_ code: UInt16, _ scalar: Int, flags: NSEvent.ModifierFlags = [.function]) -> Key {
        let character = String(UnicodeScalar(UInt16(scalar)).map(Character.init) ?? " ")
        return Key(code: code, base: character, shiftedCharacter: character, extraFlags: flags)
    }

    private static func key(named name: String) -> Key? {
        switch name.lowercased() {
        case "enter", "return", "kp_enter": return Key(code: 36, base: "\r", shiftedCharacter: "\r")
        case "tab": return Key(code: 48, base: "\t", shiftedCharacter: "\u{19}")
        case "space", "spacebar": return Key(code: 49, base: " ", shiftedCharacter: " ")
        case "backspace", "back_space", "delete_backward": return Key(code: 51, base: "\u{7F}", shiftedCharacter: "\u{7F}")
        case "delete", "del", "forwarddelete", "forward_delete":
            return function(117, NSDeleteFunctionKey)
        case "escape", "esc": return Key(code: 53, base: "\u{1B}", shiftedCharacter: "\u{1B}")
        case "up", "arrowup", "arrow_up": return function(126, NSUpArrowFunctionKey, flags: [.function, .numericPad])
        case "down", "arrowdown", "arrow_down": return function(125, NSDownArrowFunctionKey, flags: [.function, .numericPad])
        case "left", "arrowleft", "arrow_left": return function(123, NSLeftArrowFunctionKey, flags: [.function, .numericPad])
        case "right", "arrowright", "arrow_right": return function(124, NSRightArrowFunctionKey, flags: [.function, .numericPad])
        case "home": return function(115, NSHomeFunctionKey)
        case "end": return function(119, NSEndFunctionKey)
        case "pageup", "page_up", "prior": return function(116, NSPageUpFunctionKey)
        case "pagedown", "page_down", "next": return function(121, NSPageDownFunctionKey)
        default: break
        }
        let lower = name.lowercased()
        if lower.hasPrefix("f"), let number = Int(lower.dropFirst()), (1...20).contains(number) {
            let codes: [UInt16] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111, 105, 107, 113, 106, 64, 79, 80, 90]
            return function(codes[number - 1], NSF1FunctionKey + number - 1)
        }
        guard name.count == 1, let character = name.first else { return nil }
        let text = String(character)
        if let (code, shifted) = usLayout[text.lowercased()] {
            let isUpper = character.isUppercase
            return Key(code: code, base: text.lowercased(), shiftedCharacter: shifted, isShifted: isUpper)
        }
        for (base, entry) in usLayout where entry.1 == text {
            return Key(code: entry.0, base: base, shiftedCharacter: text, isShifted: true)
        }
        // Any other character: typed as itself.
        return Key(code: 0, base: text, shiftedCharacter: text)
    }

    /// US keyboard: character → (key code, character with shift).
    private static let usLayout: [String: (UInt16, String)] = [
        "a": (0, "A"), "s": (1, "S"), "d": (2, "D"), "f": (3, "F"), "h": (4, "H"), "g": (5, "G"),
        "z": (6, "Z"), "x": (7, "X"), "c": (8, "C"), "v": (9, "V"), "b": (11, "B"), "q": (12, "Q"),
        "w": (13, "W"), "e": (14, "E"), "r": (15, "R"), "y": (16, "Y"), "t": (17, "T"),
        "1": (18, "!"), "2": (19, "@"), "3": (20, "#"), "4": (21, "$"), "6": (22, "^"), "5": (23, "%"),
        "=": (24, "+"), "9": (25, "("), "7": (26, "&"), "-": (27, "_"), "8": (28, "*"), "0": (29, ")"),
        "]": (30, "}"), "o": (31, "O"), "u": (32, "U"), "[": (33, "{"), "i": (34, "I"), "p": (35, "P"),
        "l": (37, "L"), "j": (38, "J"), "'": (39, "\""), "k": (40, "K"), ";": (41, ":"), "\\": (42, "|"),
        ",": (43, "<"), "/": (44, "?"), "n": (45, "N"), "m": (46, "M"), ".": (47, ">"), "`": (50, "~"),
    ]
}
