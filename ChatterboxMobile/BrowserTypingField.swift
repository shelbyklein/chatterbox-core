import SwiftUI
import UIKit

/// Brings up iOS's keyboard, with its dictation and AutoFill, for typing on the page. Its own text
/// never shows: the page does.
struct BrowserTypingField: UIViewRepresentable {
    let typing: BrowserPageTyping
    let onPaste: () -> Void

    func makeUIView(context: Context) -> Field {
        let field = Field()
        field.typing = typing
        field.textColor = .clear
        field.tintColor = .clear
        field.borderStyle = .none
        field.font = .preferredFont(forTextStyle: .subheadline)
        field.autocorrectionType = .no
        field.autocapitalizationType = .none
        field.spellCheckingType = .no
        field.smartQuotesType = .no
        field.smartDashesType = .no
        field.smartInsertDeleteType = .no
        field.inlinePredictionType = .no
        field.accessibilityIdentifier = "browser-typing-field"
        field.accessibilityLabel = "Typing goes to the page"
        field.delegate = field
        field.addTarget(field, action: #selector(Field.edited), for: .editingChanged)
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        typing.clearField = { [weak field] in
            if field?.text?.isEmpty == false { field?.text = "" }
        }
        return field
    }

    func updateUIView(_ field: Field, context: Context) { field.onPaste = onPaste }

    final class Field: UITextField, UITextFieldDelegate {
        var typing: BrowserPageTyping?
        var onPaste: () -> Void = {}

        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { DispatchQueue.main.async { [weak self] in self?.becomeFirstResponder() } }
        }

        @objc func edited() {
            guard markedTextRange == nil else { return } // still being composed (Japanese, Chinese…)
            typing?.changed(text ?? "")
        }

        func textFieldShouldReturn(_ textField: UITextField) -> Bool {
            typing?.press(.enter)
            return false
        }

        // The page may have text when this has none: Delete works on, held down too.
        override var hasText: Bool { true }
        override func deleteBackward() {
            if (text ?? "").isEmpty { typing?.deleteOnPage() } else { super.deleteBackward() }
        }

        // A field would turn pasted lines into one.
        override func paste(_ sender: Any?) { onPaste() }

        // The page's cursor is where the typing ends, so a touch here never puts this one elsewhere.
        override func closestPosition(to point: CGPoint) -> UITextPosition? { endOfDocument }
        override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
            switch action {
            case #selector(select(_:)), #selector(selectAll(_:)), #selector(copy(_:)), #selector(cut(_:)): false
            default: super.canPerformAction(action, withSender: sender)
            }
        }

        override func beginFloatingCursor(at point: CGPoint) { typing?.slideBegan(at: point) }
        override func updateFloatingCursor(at point: CGPoint) { typing?.slid(to: point) }
        override func endFloatingCursor() { typing?.slideEnded() }

        /// A connected keyboard's other keys.
        override var keyCommands: [UIKeyCommand]? {
            [UIKeyCommand.inputLeftArrow, UIKeyCommand.inputRightArrow, UIKeyCommand.inputUpArrow,
             UIKeyCommand.inputDownArrow, UIKeyCommand.inputEscape, "\t"].map {
                let command = UIKeyCommand(input: $0, modifierFlags: [], action: #selector(pressed(_:)))
                command.wantsPriorityOverSystemBehavior = true
                return command
            }
        }

        @objc private func pressed(_ command: UIKeyCommand) {
            let stroke: PageStroke? = switch command.input {
            case UIKeyCommand.inputLeftArrow: .left
            case UIKeyCommand.inputRightArrow: .right
            case UIKeyCommand.inputUpArrow: .up
            case UIKeyCommand.inputDownArrow: .down
            case UIKeyCommand.inputEscape: .key("Escape", code: "Escape", vk: 27, text: nil, shift: false)
            case "\t": .key("Tab", code: "Tab", vk: 9, text: nil, shift: false)
            default: nil
            }
            if let stroke { typing?.press(stroke) }
        }
    }
}
