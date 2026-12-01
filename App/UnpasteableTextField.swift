import AppKit
import SwiftUI

/// A one-line text field that only takes typed text: paste (every variant), drag and drop, services
/// that return text, autofill, completion and text replacement are refused at the field editor.
/// `hidden` draws the text invisibly (the caret still shows), so the user types blind.
struct UnpasteableTextField: NSViewRepresentable {
    @Binding var text: String
    var hidden: Bool
    var identifier: String
    /// Called when a paste or drop was refused.
    var onRefused: () -> Void
    var onSubmit: () -> Void

    func makeNSView(context: Context) -> UnpasteableNSTextField {
        let field = UnpasteableNSTextField(frame: .zero)
        field.delegate = context.coordinator
        field.isEditable = true
        field.isSelectable = true
        field.isBordered = true
        field.isBezeled = true
        field.bezelStyle = .roundedBezel
        field.font = .monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        field.placeholderString = "Text"
        field.isAutomaticTextCompletionEnabled = false
        field.contentType = nil
        field.allowsEditingTextAttributes = false
        field.unregisterDraggedTypes()
        field.setAccessibilityIdentifier(identifier)
        return field
    }

    func updateNSView(_ field: UnpasteableNSTextField, context: Context) {
        context.coordinator.parent = self
        field.unpasteableCell.onRefused = onRefused
        field.textColor = hidden ? .clear : .labelColor
        if field.stringValue != text {
            field.stringValue = text
            if let editor = field.currentEditor() as? NSTextView, editor.string != text { editor.string = text }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        var parent: UnpasteableTextField

        init(parent: UnpasteableTextField) { self.parent = parent }

        func controlTextDidChange(_ note: Notification) {
            guard let field = note.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            if selector == #selector(NSResponder.insertNewline(_:)) {
                parent.onSubmit()
                return true
            }
            return false
        }
    }
}

/// The AppKit field behind `UnpasteableTextField`; its cell hands out an `UnpasteableFieldEditor`.
final class UnpasteableNSTextField: NSTextField {
    override class var cellClass: AnyClass? {
        get { UnpasteableTextFieldCell.self }
        set { super.cellClass = newValue }
    }

    var unpasteableCell: UnpasteableTextFieldCell { cell as! UnpasteableTextFieldCell }

    // The field itself takes no drops either.
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation { [] }
    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool { false }
}

final class UnpasteableTextFieldCell: NSTextFieldCell {
    var onRefused: (() -> Void)? {
        didSet { editor.onRefused = onRefused }
    }
    private let editor = UnpasteableFieldEditor()

    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }

    override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
        let t = super.setUpFieldEditorAttributes(textObj)
        (t as? NSTextView)?.insertionPointColor = .labelColor
        return t
    }
}

/// Field editor that refuses every way of inserting text other than typing.
final class UnpasteableFieldEditor: NSTextView {
    var onRefused: (() -> Void)?

    convenience init() {
        self.init(frame: .zero)
        isFieldEditor = true
        isRichText = false
        importsGraphics = false
        allowsUndo = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        smartInsertDeleteEnabled = false
        inlinePredictionType = .no
        if #available(macOS 15.0, *) { writingToolsBehavior = .none }
        unregisterDraggedTypes()
    }

    private func refuse() {
        NSSound.beep()
        onRefused?()
    }

    override func paste(_ sender: Any?) { refuse() }
    override func pasteAsPlainText(_ sender: Any?) { refuse() }
    override func pasteAsRichText(_ sender: Any?) { refuse() }
    override func pasteFont(_ sender: Any?) { refuse() }
    override func pasteRuler(_ sender: Any?) { refuse() }

    /// Nothing is read from a pasteboard: covers services, drops and any other route through it.
    override var readablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }
    override var acceptableDragTypes: [NSPasteboard.PasteboardType] { [] }

    override func readSelection(from pboard: NSPasteboard, type: NSPasteboard.PasteboardType) -> Bool {
        refuse()
        return false
    }

    override func readSelection(from pboard: NSPasteboard) -> Bool {
        refuse()
        return false
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        refuse()
        return false
    }

    /// Services may take the selection but never give text back.
    override func validRequestor(forSendType sendType: NSPasteboard.PasteboardType?,
                                 returnType: NSPasteboard.PasteboardType?) -> Any? {
        returnType == nil ? super.validRequestor(forSendType: sendType, returnType: returnType) : nil
    }

    override func complete(_ sender: Any?) {}

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(paste(_:)), #selector(pasteAsPlainText(_:)), #selector(pasteAsRichText(_:)):
            // Enabled, so a paste reaches `refuse` and the user learns why nothing happened.
            return true
        default:
            return super.validateUserInterfaceItem(item)
        }
    }
}
