import AppKit

@MainActor
final class BrowserAppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: BrowserWindowController?
    private var historyStore: HistoryStore?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Install the menu bar before creating any windows. Without an
        // Edit menu, NSTextField/NSSearchField shortcuts (Cmd+C/V/X/A)
        // never dispatch — they ride on the menu items' key equivalents.
        MainMenuBuilder.install()

        ensureHistoryStore()

        let tabManager = TabManager { [weak self] url in
            #if CEF_ENABLED
            return ChromiumBrowserHost(initialURL: url, historyStore: self?.historyStore)
            #else
            return EmptyBrowserHost(initialURL: url)
            #endif
        }

        let controller = BrowserWindowController(tabManager: tabManager)
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    private func ensureHistoryStore() {
        guard historyStore == nil else { return }
        do {
            let appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            )
            let dbURL = appSupport.appendingPathComponent("NativeBrowser/history.sqlite")
            historyStore = try HistoryStore(path: dbURL)
        } catch {
            NSLog("NativeBrowser: failed to open history DB: \(error). Visit recording disabled.")
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        // CRITICAL: must return false. When Chromium closes a browser
        // (Cmd+W on a focused page input), NSApp incorrectly fires this
        // delegate hook — even though our actual window is still on screen.
        // Returning true here would terminate the app immediately. The red ×
        // button is wired in BrowserWindow.init to explicitly call
        // NSApp.terminate when clicked, so window-close → app-quit still
        // works for the legitimate path.
        NSLog("BrowserAppDelegate.applicationShouldTerminateAfterLastWindowClosed → false")
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        NSLog("BrowserAppDelegate.applicationShouldTerminate")
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        NSLog("BrowserAppDelegate.applicationWillTerminate")
        windowController?.close()

        #if CEF_ENABLED
        // Ask the CEF-owned message loop to return so main() can call
        // CefShutdown after we unwind out of -[NSApplication run].
        CEFApplicationBridge.quitMessageLoop()
        #endif
    }
}
