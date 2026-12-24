import SwiftUI
import AppKit

/// NSTextField-backed address input with browser-style inline completion:
/// the completed part is inserted as a selection, so typing replaces it,
/// Backspace removes it, and Tab / → accepts it.
struct AddressTextField: NSViewRepresentable {
    @Binding var text: String
    var placeholder: String
    var focusRequest: Int
    var fontSize: CGFloat = 13
    var focusOnAppear = false
    /// Called on every edit with the typed text; returns the inline completion to show, if any.
    var onType: (_ typed: String, _ allowInline: Bool) -> String?
    /// ↑ / ↓ in the field; return true if handled.
    var onMove: (Int) -> Bool
    var onFocusChange: (Bool) -> Void
    var onCommit: () -> Void
    /// Esc. Defaults to leaving the field.
    var onCancel: (() -> Void)? = nil

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> FocusAwareTextField {
        let field = FocusAwareTextField()
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: fontSize)
        field.placeholderString = placeholder
        field.lineBreakMode = .byTruncatingTail
        field.cell?.isScrollable = true
        field.cell?.wraps = false
        field.delegate = context.coordinator
        field.stringValue = text
        field.onFocus = { [weak coordinator = context.coordinator] in coordinator?.didFocus() }
        context.coordinator.lastFocusRequest = focusRequest
        if focusOnAppear {
            DispatchQueue.main.async { field.window?.makeFirstResponder(field) }
        }
        return field
    }

    func updateNSView(_ field: FocusAwareTextField, context: Context) {
        let coordinator = context.coordinator
        coordinator.parent = self

        if let editor = field.currentEditor() {
            // Text replaced from outside while editing (e.g. full URL on focus): select all.
            // Only a real outside change counts: while typing, the field is ahead of `text`
            // (a Korean syllable being composed isn't reported yet), and replacing it here
            // wiped what was being typed whenever the view redrew.
            let composing = (editor as? NSTextView)?.hasMarkedText() == true
            if !composing, text != coordinator.lastReported, editor.string != text {
                editor.string = text
                editor.selectAll(nil)
            }
            coordinator.lastReported = text
        } else if field.stringValue != text {
            field.stringValue = text
        }

        if focusRequest != coordinator.lastFocusRequest {
            coordinator.lastFocusRequest = focusRequest
            DispatchQueue.main.async {
                field.window?.makeFirstResponder(field)
                field.currentEditor()?.selectAll(nil)
            }
        }
    }

    final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: AddressTextField
        var lastFocusRequest = 0
        /// The text last reported by (or pushed into) the field, to tell typing apart from
        /// a change made from outside.
        var lastReported = ""
        private var lastTypedLength = 0
        private var suppressNextCompletion = false

        init(_ parent: AddressTextField) {
            self.parent = parent
        }

        func didFocus() {
            lastTypedLength = 0
            parent.onFocusChange(true)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            parent.onFocusChange(false)
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField,
                  let editor = field.currentEditor() as? NSTextView else { return }
            let typed = editor.string
            let typedLength = (typed as NSString).length
            defer { lastTypedLength = typedLength }

            // No completion while composing (Korean IME), after a deletion, or when not growing.
            let allowInline = !editor.hasMarkedText() && !suppressNextCompletion && typedLength > lastTypedLength
            suppressNextCompletion = false

            if let completed = parent.onType(typed, allowInline), allowInline,
               (completed as NSString).length > typedLength {
                editor.string = completed
                editor.setSelectedRange(NSRange(location: typedLength, length: (completed as NSString).length - typedLength))
                lastReported = completed
                parent.text = completed
            } else {
                lastReported = typed
                parent.text = typed
            }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            switch selector {
            case #selector(NSResponder.insertNewline(_:)):
                lastReported = textView.string
                parent.text = textView.string
                parent.onCommit()
                return true
            case #selector(NSResponder.moveUp(_:)):
                return parent.onMove(-1)
            case #selector(NSResponder.moveDown(_:)):
                return parent.onMove(1)
            case #selector(NSResponder.cancelOperation(_:)):
                if let onCancel = parent.onCancel {
                    onCancel()
                } else {
                    control.window?.makeFirstResponder(nil)
                }
                return true
            case #selector(NSResponder.deleteBackward(_:)), #selector(NSResponder.deleteForward(_:)):
                suppressNextCompletion = true
                return false
            case #selector(NSResponder.insertTab(_:)), #selector(NSResponder.moveRight(_:)):
                // Accept the inline completion by moving the caret to the end.
                let range = textView.selectedRange()
                let length = (textView.string as NSString).length
                if range.length > 0, NSMaxRange(range) == length {
                    textView.setSelectedRange(NSRange(location: length, length: 0))
                    return true
                }
                return false
            default:
                return false
            }
        }
    }
}

final class FocusAwareTextField: NSTextField {
    var onFocus: (() -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { onFocus?() }
        return accepted
    }
}
