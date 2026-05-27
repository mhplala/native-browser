import AppKit

@MainActor
final class AddressBarField: NSTextField {
    /// Called when the user submits (Enter) with no popover selection.
    /// Receives the raw text — caller normalizes + navigates.
    var onSubmit: ((String) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }
    required init?(coder: NSCoder) { nil }

    private func commonInit() {
        placeholderString = "Search or enter URL"
        font = .systemFont(ofSize: 13)
        bezelStyle = .roundedBezel
        cell?.usesSingleLineMode = true
        cell?.lineBreakMode = .byTruncatingTail
        target = self
        action = #selector(handleSubmit)
    }

    /// Make field first responder and select all the text.
    func focusForEditing() {
        window?.makeFirstResponder(self)
        if let editor = currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: stringValue.count)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let editor = currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: stringValue.count)
        }
        return ok
    }

    @objc private func handleSubmit() {
        onSubmit?(stringValue)
    }
}
