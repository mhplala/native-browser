import AppKit

/// NSWindow subclass that intercepts Cmd+W (and Cmd+T) at the
/// performKeyEquivalent layer — BEFORE the event reaches the view
/// hierarchy. CEF's child NSView aggressively handles keyboard
/// shortcuts via its own performKeyEquivalent implementation (Chromium
/// treats Cmd+W as "close tab" and on macOS that ends up calling
/// `[window close]` directly, bypassing performClose: and therefore
/// our windowShouldClose: delegate). By intercepting first we make sure
/// every Cmd+W in this app goes through our handlers regardless of who
/// holds the first responder.
@MainActor
final class BrowserWindow: NSWindow {
    /// Called when the user presses Cmd+W. The controller decides what
    /// to do (close a tab, or no-op when only one tab is open).
    var onCloseTab: (() -> Void)?
    /// Called when the user presses Cmd+T.
    var onNewTab: (() -> Void)?

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        // Must be exactly Cmd + key (no Shift/Option/Ctrl) — otherwise we'd
        // shadow ⌘⇧W, ⌘⌥T, etc.
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if mods == .command, let chars = event.charactersIgnoringModifiers?.lowercased() {
            switch chars {
            case "w":
                onCloseTab?()
                return true
            case "t":
                onNewTab?()
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }
}
