import AppKit

/// NSWindow subclass that owns app-shortcut routing (Cmd+W, Cmd+T) and
/// blocks the cascade where Chromium's accelerator handling triggers
/// NSApp's "last window closed → terminate" path on Cmd+W.
///
/// Defence-in-depth, applied in this order:
///   1. sendEvent / performKeyEquivalent intercept Cmd+W early when
///      AppKit dispatch is intact (loaded pages).
///   2. close() refuses by default. The only paths that may set
///      `allowClose = true` are a real mouseUp on the red × button
///      (detected in windowShouldClose:) and the willTerminate
///      notification (Cmd+Q).
/// We deliberately do NOT rewire the red ×'s action — when we tried,
/// Chromium triggered the rewired action programmatically and tore
/// down the app. The mouseUp check is the only signal we can trust.
@MainActor
final class BrowserWindow: NSWindow, NSWindowDelegate {
    /// Closure → controller's tab close. Cmd+W routes here.
    var onCloseTab: (() -> Void)?
    /// Closure → controller's create tab.
    var onNewTab: (() -> Void)?
    /// Closure → controller's reload (or stop if loading).
    var onReload: (() -> Void)?
    /// Closure → controller's summarize current page (Cmd+Shift+S).
    var onSummarize: (() -> Void)?

    private var allowClose = false
    /// Set in windowShouldClose: when the close came from a real mouseUp
    /// on the close button; checked in windowWillClose: to terminate the
    /// app afterwards so red × keeps quitting the app like users expect.
    private var userInitiatedClose = false

    override init(contentRect: NSRect, styleMask: NSWindow.StyleMask,
                  backing: NSWindow.BackingStoreType, defer flag: Bool) {
        super.init(contentRect: contentRect, styleMask: styleMask,
                   backing: backing, defer: flag)
        delegate = self
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleAppWillTerminate),
            name: NSApplication.willTerminateNotification,
            object: nil
        )
    }

    @objc private func handleAppWillTerminate(_ n: Notification) {
        NSLog("BrowserWindow.handleAppWillTerminate → allowClose=true")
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
        guard let chars = event.charactersIgnoringModifiers?.lowercased()
        else { return false }

        // Cmd+Shift+S → AI page summarize. Has to be checked before the
        // plain-Cmd switch because the modifier set is different. Stays
        // here (rather than in BrowserWindowController.handleKeyDown)
        // so Chromium's own accelerator dispatch doesn't get a chance —
        // some sites bind Cmd+Shift+S themselves (e.g. download dialogs)
        // and we want ours to win unconditionally.
        if mods == [.command, .shift], chars == "s" {
            onSummarize?()
            return true
        }

        guard mods == .command else { return false }
        switch chars {
        case "w":
            onCloseTab?()
            return true
        case "t":
            onNewTab?()
            return true
        case "r":
            // Cmd+R must beat Chromium's own reload accelerator (which
            // would also reload, but bypass our state — and dropped
            // bytes can confuse the loading-progress bar).
            onReload?()
            return true
        default:
            return false
        }
    }

    // MARK: - Window delegate — distinguish red × from Chromium's stray close

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Real red × click: NSApp.currentEvent is a leftMouseUp at the
        // moment the button fires its action. Chromium's programmatic
        // close paths have either nil currentEvent or a keyDown.
        if let event = NSApp.currentEvent,
           event.type == .leftMouseUp || event.type == .leftMouseDown {
            NSLog("BrowserWindow.windowShouldClose: real click → allow")
            allowClose = true
            userInitiatedClose = true
            return true
        }
        NSLog("BrowserWindow.windowShouldClose: not a click (event=%@) → REFUSE",
              NSApp.currentEvent.map { "\($0.type.rawValue)" } ?? "nil")
        return false
    }

    func windowWillClose(_ notification: Notification) {
        if userInitiatedClose {
            NSLog("BrowserWindow.windowWillClose → NSApp.terminate")
            userInitiatedClose = false
            NSApp.terminate(self)
        }
    }

    // MARK: - Close gate

    override func close() {
        if allowClose {
            NSLog("BrowserWindow.close ALLOWED")
            allowClose = false
            super.close()
            return
        }
        NSLog("BrowserWindow.close REFUSED → onCloseTab")
        onCloseTab?()
    }
}
