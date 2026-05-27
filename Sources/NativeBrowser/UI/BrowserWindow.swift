import AppKit

/// NSWindow subclass that owns app-shortcut routing (Cmd+W, Cmd+T) and
/// guards against Chromium's habit of calling `[window close]` directly
/// when it processes Cmd+W in a focused page input.
///
/// The Chromium event path on macOS, when the focused widget is inside
/// the CEF child view, swallows the keyDown before our sendEvent or
/// performKeyEquivalent overrides see it, then asynchronously calls
/// `[window close]` with no enclosing event context. That bypasses
/// `windowShouldClose:` too. The only place left to catch it is the
/// final `close()` itself.
///
/// Strategy: refuse close() by default. Allowed paths must opt in:
///   - performClose: (red × button)      → set flag, then call super
///   - applicationWillTerminate (Cmd+Q)  → set flag once globally
@MainActor
final class BrowserWindow: NSWindow {
    /// Closure → controller's tab close. Pressed Cmd+W routes here.
    var onCloseTab: (() -> Void)?
    /// Closure → controller's create tab.
    var onNewTab: (() -> Void)?

    /// Only set to true by performClose: (red ×) or the will-terminate
    /// notification (Cmd+Q / app quit). Cleared after each close.
    private var allowClose = false

    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask,
                  backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask,
                   backing: backing, defer: flag)
        // App-wide quit must let us close. Mark allowClose once.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillTerminate),
            name: NSApplication.willTerminateNotification,
            object: nil
        )
    }

    @objc private func handleAppWillTerminate(_ n: Notification) {
        allowClose = true
    }

    // MARK: - Shortcut interception (early-out paths)

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if handleAppShortcut(event) { return true }
        return super.performKeyEquivalent(with: event)
    }

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, handleAppShortcut(event) { return }
        super.sendEvent(event)
    }

    private func handleAppShortcut(_ event: NSEvent) -> Bool {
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

    // MARK: - Close gate

    override func performClose(_ sender: Any?) {
        // Legit user-initiated close (red × button, File > Close from the
        // standard menu if any). Opens the gate.
        allowClose = true
        super.performClose(sender)
    }

    override func close() {
        if allowClose {
            allowClose = false
            super.close()
            return
        }
        // Almost certainly Chromium dispatching a stray close after it
        // processed Cmd+W internally. Route to closeTab instead.
        onCloseTab?()
    }
}
