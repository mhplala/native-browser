import AppKit

@MainActor
final class AddressBarField: NSTextField {
    var onSubmit: ((String) -> Void)?
    var suggestionsService: SuggestionsService?
    var popover: SuggestionsPopover?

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
        delegate = self
    }

    func focusForEditing() {
        window?.makeFirstResponder(self)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let editor = currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: stringValue.count)
        }
        return ok
    }

    @objc private func handleSubmit() {
        if let chosen = popover?.selected {
            onSubmit?(chosen.navigationURL)
        } else {
            onSubmit?(stringValue)
        }
        popover?.close()
    }
}

extension AddressBarField: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        guard let svc = suggestionsService, let popover else { return }
        svc.update(query: stringValue) { [weak self] results in
            guard let self else { return }
            popover.show(results: results, anchorBelow: self)
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // Don't immediately close — a click on the popover row needs the
        // field to keep ownership long enough for the click to register.
        // The popover closes itself when the user presses Enter or Esc.
    }

    /// Handle ↑ ↓ Esc to drive the popover. Tab autocompletes the
    /// highlighted suggestion into the field. Enter submission is
    /// handled by the target/action (`handleSubmit`) — not here.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let popover, !popover.results.isEmpty else { return false }
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            popover.selectNext()
            return true
        case #selector(NSResponder.moveUp(_:)):
            popover.selectPrevious()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            popover.close()
            return true
        case #selector(NSResponder.insertTab(_:)):
            if let s = popover.selected {
                stringValue = s.displayText
                if let editor = currentEditor() {
                    editor.selectedRange = NSRange(location: stringValue.count, length: 0)
                }
            }
            return true
        default:
            return false
        }
    }
}
