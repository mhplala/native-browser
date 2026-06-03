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
        // "Set as Default Browser…" — first-responder dispatch into
        // BrowserWindowController.setAsDefaultBrowser. target=nil lets
        // AppKit walk the responder chain; NSWindowController sits in it
        // whenever a browser window is key, and exposes the @objc method.
        // Selector typed via Selector("…") so this file doesn't have to
        // import BrowserWindowController (keeps MainMenuBuilder dependency-
        // free + ordering-safe in the build script).
        let setDefault = appMenu.addItem(withTitle: "设为默认浏览器…",
                                         action: Selector(("setAsDefaultBrowser")),
                                         keyEquivalent: "")
        setDefault.target = nil  // dispatch through responder chain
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

        // Cmd+T / Cmd+W are handled directly in BrowserWindow.sendEvent,
        // not via menu items — putting them in the menu actually interferes
        // with that interception because NSApp consults menu key equivalents
        // BEFORE the window's sendEvent runs.

        // ── AI menu ──
        // Discoverable entry points for the AI features. Menu key
        // equivalents go through NSApp's menu dispatch BEFORE windows
        // see the event — which is fine for these because they're
        // pure first-responder actions (no Chromium accelerator
        // race like Cmd+W/Cmd+T have).
        let aiItem = NSMenuItem()
        let aiMenu = NSMenu(title: "AI")
        let summarize = aiMenu.addItem(withTitle: "Summarize Page",
                                       action: #selector(BrowserWindowController.summarizePage(_:)),
                                       keyEquivalent: "s")
        summarize.keyEquivalentModifierMask = [.command, .shift]
        aiItem.submenu = aiMenu
        main.addItem(aiItem)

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
