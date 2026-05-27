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
        if handleAppShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    /// Intercept at the sendEvent layer too — CEF can swallow shortcuts
    /// inside its own performKeyEquivalent before reaching ours, so we
    /// look at every keyDown that hits this window and short-circuit
    /// before dispatch.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleAppShortcut(event) { return }
        super.sendEvent(event)
    }

    /// Returns true if we consumed the event.
    private func handleAppShortcut(_ event: NSEvent) -> Bool {
        // Must be exactly Cmd + key (no Shift/Option/Ctrl) — otherwise we'd
        // shadow ⌘⇧W, ⌘⌥T, etc.
        let mods = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        guard mods == .command,
              let chars = event.charactersIgnoringModifiers?.lowercased()
        else { return false }
        switch chars {
        case "w":
            onCloseTab?()
            return true
        case "t":
            onNewTab?()
            return true
        default:
            return false
        }
    }
}
