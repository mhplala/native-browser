import AppKit

/// Address bar as a `NSSearchToolbarItem` subclass so it inherits the same
/// native Tahoe pill chrome as the adjacent bordered toolbar items. We
/// cannot get that chrome on a custom `item.view` — only the search /
/// menu / sharing toolbar-item subclasses bring their own.
///
/// The chrome is provided by AppKit. We just configure the underlying
/// `searchField` and host the suggestions popover + Enter/↑↓/Tab/Esc
/// behaviour that used to live in `AddressBarField`.
@MainActor
final class AddressToolbarItem: NSSearchToolbarItem, NSSearchFieldDelegate {
    var onSubmit: ((String) -> Void)?
    var suggestionsService: SuggestionsService?
    var popover: SuggestionsPopover?

    override init(itemIdentifier: NSToolbarItem.Identifier) {
        super.init(itemIdentifier: itemIdentifier)
        let field = searchField
        field.placeholderString = "Search or enter URL"
        field.font = .systemFont(ofSize: 13.5)
        // Deliberately do NOT wire target/action on the search field.
        // NSSearchField fires its action on focus loss as well as on
        // Enter — which made clicking outside the bar briefly re-submit
        // the current URL and flash the stop (X) icon on the reload
        // button. Instead we catch Enter ourselves via `insertNewline:`
        // in `doCommandBy`.
        field.sendsSearchStringImmediately = false
        field.sendsWholeSearchString = false
        field.delegate = self

        // Drop the magnifying-glass icon — an address bar doesn't need it.
        // The native pill chrome remains intact.
        if let cell = field.cell as? NSSearchFieldCell {
            cell.searchButtonCell?.image = nil
            cell.searchButtonCell?.alternateImage = nil
        }

        // Give the address bar room to actually be wide — the default
        // search-toolbar-item width is much too narrow for URLs.
        preferredWidthForSearchField = 520
    }

    // MARK: - External surface (replaces old AddressBarField API)

    var stringValue: String {
        get { searchField.stringValue }
        set { searchField.stringValue = newValue }
    }

    func currentEditor() -> NSText? { searchField.currentEditor() }

    func focusForEditing() {
        searchField.window?.makeFirstResponder(searchField)
    }

    // MARK: - Submit

    private func handleSubmit() {
        if let chosen = popover?.selected {
            onSubmit?(chosen.navigationURL)
        } else {
            onSubmit?(searchField.stringValue)
        }
        popover?.close()
    }

    // MARK: - NSSearchFieldDelegate / NSTextFieldDelegate

    func controlTextDidBeginEditing(_ obj: Notification) {
        // Safari-style: focusing the bar selects the whole URL so the
        // user can type a replacement immediately. Fires once per focus
        // session, so a second click positions the cursor normally.
        if let editor = searchField.currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: searchField.stringValue.count)
        }
    }

    func controlTextDidChange(_ obj: Notification) {
        guard let svc = suggestionsService, let popover else { return }
        svc.update(query: searchField.stringValue) { [weak self] results in
            guard let self else { return }
            popover.show(results: results, anchorBelow: self.searchField)
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // Field lost focus → close the popover. Safe even for row clicks
        // because SuggestionsPopover's panel is a .nonactivatingPanel.
        popover?.close()
    }

    /// Handle Enter (submit), ↑ ↓ Esc Tab (drive the popover).
    func control(_ control: NSControl,
                 textView: NSTextView,
                 doCommandBy commandSelector: Selector) -> Bool {
        // Enter always submits — even with no popover results — so this
        // case runs before the popover guard below.
        if commandSelector == #selector(NSResponder.insertNewline(_:)) {
            handleSubmit()
            return true
        }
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
                searchField.stringValue = s.displayText
                if let editor = searchField.currentEditor() {
                    editor.selectedRange = NSRange(location: searchField.stringValue.count, length: 0)
                }
            }
            return true
        default:
            return false
        }
    }
}
