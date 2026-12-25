import SwiftUI
import WebKit

/// Find in page (⌘F): floats at the top right of the page.
/// Return finds the next match, Shift-Return the previous one, Escape closes.
struct FindBar: View {
    @Bindable var find: FindController
    /// The page under the bar, while the pointer is over the bar.
    @State private var hushedPage = HushedPage()

    var body: some View {
        HStack(spacing: 2) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.trailing, 4)
            FindTextField(
                text: $find.query,
                focusRequest: find.focusRequest,
                needsFocus: { find.needsFocus },
                onFocus: { find.didFocus(in: $0) },
                onNext: { find.next() },
                onPrevious: { find.previous() },
                onCancel: { find.hide() }
            )
            // Narrower where there's less room (a small mini window).
            .frame(minWidth: 40, maxWidth: 180)
            .frame(height: 20)
            .pointerStyle(.horizontalText)
            .onContinuousHover { if case .active = $0 { NSCursor.iBeam.set() } }
            .onChange(of: find.query) { find.queryChanged() }
            Text(status)
                .font(.system(size: 11))
                .monospacedDigit()
                .foregroundStyle(find.matchCount == 0 && !find.query.isEmpty ? .red : .secondary)
                .padding(.horizontal, 4)
            IconButton(systemName: "chevron.up", help: "Previous (⇧⌘G)", emphasized: true) { find.previous() }
                .disabled(find.matchCount == 0)
            IconButton(systemName: "chevron.down", help: "Next (⌘G)", emphasized: true) { find.next() }
                .disabled(find.matchCount == 0)
            IconButton(systemName: "xmark", help: "Done (Esc)", emphasized: true) { find.hide() }
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(height: 36)
        // Solid, not see-through: over a bright page a translucent bar washed its buttons out.
        .background(Color(nsColor: .windowBackgroundColor), in: .capsule)
        .overlay { Capsule().stroke(.primary.opacity(0.2), lineWidth: 0.5) }
        .shadow(color: .black.opacity(0.25), radius: 10, y: 3)
        .onHover { hushedPage.page = $0 ? find.page() : nil }
        .onDisappear { hushedPage.page = nil }
    }

    private var status: String {
        if find.query.isEmpty { return "" }
        if find.matchCount == 0 { return "No matches" }
        return "\(find.currentMatch)/\(find.matchCount)\(find.hasMoreMatches ? "+" : "")"
    }
}

/// Keeps the page under a floating bar from following the pointer: WebKit watches the mouse
/// over all of its page, also where something covers it, and kept setting its own cursor (an
/// arrow over the find field). Not public API: `_setIgnoresMouseMoveEvents:`.
@MainActor
final class HushedPage {
    weak var page: WKWebView? {
        willSet { if page !== newValue { set(false) } }
        didSet {
            guard page !== oldValue, page != nil else { return }
            set(true)
            NSCursor.arrow.set()
        }
    }

    private func set(_ ignores: Bool) {
        let selector = NSSelectorFromString("_setIgnoresMouseMoveEvents:")
        guard let page, page.responds(to: selector) else { return }
        typealias Set = @convention(c) (AnyObject, Selector, Bool) -> Void
        unsafeBitCast(page.method(for: selector), to: Set.self)(page, selector, ignores)
    }
}

/// The find field. An AppKit field, so the query includes the letter still being composed
/// (Korean, Japanese…): "안녕하세요" is searched as typed, not "안녕하세" until another key.
/// Return finds the next match, Shift-Return the previous one, Escape closes.
struct FindTextField: NSViewRepresentable {
    @Binding var text: String
    var focusRequest: Int
    /// The last request still stands (the bar wasn't closed meanwhile).
    var needsFocus: () -> Bool
    var onFocus: (NSWindow) -> Void
    var onNext: () -> Void
    var onPrevious: () -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = ComposingTextField(string: text)
        // A letter being composed changes no "text did change": its own editor reports it.
        (field.cell as? ComposingTextField.Cell)?.editor.onComposingChange = { [weak field, coordinator = context.coordinator] in
            guard let editor = field?.currentEditor() as? NSTextView else { return }
            coordinator.parent.text = editor.string
        }
        field.onEnterWindow = { [weak field, coordinator = context.coordinator] in
            guard let field else { return }
            coordinator.focusIfNeeded(field)
        }
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.placeholderString = "Find in page"
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        // Never while a letter is being composed (that would cut it off).
        let isComposing = (field.currentEditor() as? NSTextView)?.hasMarkedText() == true
        if !isComposing, field.stringValue != text { field.stringValue = text }
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            context.coordinator.focusIfNeeded(field)
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: FindTextField
        var focusRequest = Int.min

        init(_ parent: FindTextField) { self.parent = parent }

        /// ⌘F (again): focus with the text selected, so typing replaces it. A new field is
        /// often not in the window yet when SwiftUI first updates it; the request then stands
        /// until it is (`onEnterWindow`). After this view update: focus changes SwiftUI state.
        func focusIfNeeded(_ field: NSTextField) {
            DispatchQueue.main.async { [weak self, weak field] in
                guard let self, let field, let window = field.window, parent.needsFocus() else { return }
                // Pressed in a popover of this window (an extension's): the keyboard comes back.
                if let key = NSApp.keyWindow, key !== window, key.browserWindow === window { window.makeKey() }
                window.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
                parent.onFocus(window)
            }
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            // The editor's text includes what is still being composed.
            parent.text = (field.currentEditor() as? NSTextView)?.string ?? field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertLineBreak(_:)),
                 #selector(NSResponder.insertNewlineIgnoringFieldEditor(_:)):
                parent.text = textView.string
                if NSApp.currentEvent?.modifierFlags.contains(.shift) == true { parent.onPrevious() } else { parent.onNext() }
                return true
            case #selector(NSResponder.cancelOperation(_:)):
                parent.onCancel()
                return true
            default:
                return false
            }
        }
    }
}

/// A text field whose editor says when the letter being composed changes (AppKit only
/// reports finished text to the field's delegate).
final class ComposingTextField: NSTextField {
    var onEnterWindow: (() -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if window != nil { onEnterWindow?() }
    }

    final class Editor: NSTextView {
        var onComposingChange: (() -> Void)?

        override func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
            super.setMarkedText(string, selectedRange: selectedRange, replacementRange: replacementRange)
            onComposingChange?()
        }

        override func unmarkText() {
            super.unmarkText()
            onComposingChange?()
        }
    }

    final class Cell: NSTextFieldCell {
        lazy var editor: Editor = {
            let editor = Editor()
            editor.isFieldEditor = true
            return editor
        }()

        override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
    }

    override class var cellClass: AnyClass? {
        get { Cell.self }
        set {}
    }
}

/// A short message over the page ("Link copied", "125%").
struct ToastView: View {
    let text: String

    var body: some View {
        Text(text)
            .font(.system(size: 12, weight: .medium))
            .padding(.horizontal, 14)
            .frame(height: 30)
            .background(.regularMaterial, in: .capsule)
            .overlay { Capsule().stroke(.primary.opacity(0.12), lineWidth: 0.5) }
            .shadow(color: .black.opacity(0.12), radius: 8, y: 2)
            .allowsHitTesting(false)
    }
}
