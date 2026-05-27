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
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        windowController?.close()

        #if CEF_ENABLED
        // Ask the CEF-owned message loop to return so main() can call
        // CefShutdown after we unwind out of -[NSApplication run].
        CEFApplicationBridge.quitMessageLoop()
        #endif
    }
}
