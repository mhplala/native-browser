import AppKit

/// Builds the standard macOS menu bar. Without this, AppKit's standard
/// Cmd+C / Cmd+V / Cmd+X / Cmd+A shortcuts never dispatch — they're
/// driven by menu items, not by NSTextField directly. We also wire
/// up Cmd+Q, window controls, and Cmd+L for the address bar.
@MainActor
enum MainMenuBuilder {
    static func install(appName: String = "NativeBrowser") {
        let main = NSMenu()

        // ── Application menu (left-most, shown as the app name) ──
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "About \(appName)",
                        action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)),
                        keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Hide \(appName)",
                        action: #selector(NSApplication.hide(_:)),
                        keyEquivalent: "h")
        let hideOthers = appMenu.addItem(withTitle: "Hide Others",
                                         action: #selector(NSApplication.hideOtherApplications(_:)),
                                         keyEquivalent: "h")
        hideOthers.keyEquivalentModifierMask = [.command, .option]
        appMenu.addItem(withTitle: "Show All",
                        action: #selector(NSApplication.unhideAllApplications(_:)),
                        keyEquivalent: "")
        appMenu.addItem(NSMenuItem.separator())
        appMenu.addItem(withTitle: "Quit \(appName)",
                        action: #selector(NSApplication.terminate(_:)),
                        keyEquivalent: "q")
        appItem.submenu = appMenu
        main.addItem(appItem)

        // ── Edit menu — the reason we're building any of this ──
        // NSTextField/NSSearchField responds to undo:/redo:/cut:/copy:/paste:
        // /selectAll:; the system dispatches via these menu items.
        let editItem = NSMenuItem()
        let editMenu = NSMenu(title: "Edit")
        editMenu.addItem(withTitle: "Undo",
                         action: Selector(("undo:")),
                         keyEquivalent: "z")
        let redo = editMenu.addItem(withTitle: "Redo",
                                    action: Selector(("redo:")),
                                    keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        editMenu.addItem(NSMenuItem.separator())
        editMenu.addItem(withTitle: "Cut",
                         action: #selector(NSText.cut(_:)),
                         keyEquivalent: "x")
        editMenu.addItem(withTitle: "Copy",
                         action: #selector(NSText.copy(_:)),
                         keyEquivalent: "c")
        editMenu.addItem(withTitle: "Paste",
                         action: #selector(NSText.paste(_:)),
                         keyEquivalent: "v")
        let pasteMatch = editMenu.addItem(withTitle: "Paste and Match Style",
                                          action: Selector(("pasteAsPlainText:")),
                                          keyEquivalent: "v")
        pasteMatch.keyEquivalentModifierMask = [.command, .option, .shift]
        editMenu.addItem(withTitle: "Delete",
                         action: #selector(NSText.delete(_:)),
                         keyEquivalent: "")
        editMenu.addItem(withTitle: "Select All",
                         action: #selector(NSText.selectAll(_:)),
                         keyEquivalent: "a")
        editItem.submenu = editMenu
        main.addItem(editItem)

        // ── File menu — tab + window shortcuts ──
        // Routed via the responder chain to BrowserWindowController's
        // @objc methods (newTabFromMenu:, closeTabFromMenu:). Menu items
        // get priority over local event monitors, so they fire even when
        // CEF's child view has key focus.
        let fileItem = NSMenuItem()
        let fileMenu = NSMenu(title: "File")
        fileMenu.addItem(withTitle: "New Tab",
                         action: Selector(("newTabFromMenu:")),
                         keyEquivalent: "t")
        fileMenu.addItem(withTitle: "Close Tab",
                         action: Selector(("closeTabFromMenu:")),
                         keyEquivalent: "w")
        fileItem.submenu = fileMenu
        // Insert right after the app menu — App, File, Edit, Window
        main.insertItem(fileItem, at: 1)

        // ── Window menu ──
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "Window")
        windowMenu.addItem(withTitle: "Minimize",
                           action: #selector(NSWindow.performMiniaturize(_:)),
                           keyEquivalent: "m")
        windowMenu.addItem(withTitle: "Zoom",
                           action: #selector(NSWindow.performZoom(_:)),
                           keyEquivalent: "")
        windowMenu.addItem(NSMenuItem.separator())
        windowMenu.addItem(withTitle: "Bring All to Front",
                           action: #selector(NSApplication.arrangeInFront(_:)),
                           keyEquivalent: "")
        windowItem.submenu = windowMenu
        main.addItem(windowItem)

        NSApplication.shared.mainMenu = main
        NSApplication.shared.windowsMenu = windowMenu
    }
}
