import AppKit

@MainActor
final class BrowserAppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: BrowserWindowController?
    private var historyStore: HistoryStore?
    private var bookmarksStore: BookmarksStore?
    private var readLaterStore: ReadLaterStore?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Install the menu bar before creating any windows. Without an
        // Edit menu, NSTextField/NSSearchField shortcuts (Cmd+C/V/X/A)
        // never dispatch — they ride on the menu items' key equivalents.
        MainMenuBuilder.install()

        ensureStores()

        let tabManager = TabManager { [weak self] url in
            #if CEF_ENABLED
            return ChromiumBrowserHost(initialURL: url, historyStore: self?.historyStore)
            #else
            return EmptyBrowserHost(initialURL: url)
            #endif
        }

        let controller = BrowserWindowController(
            tabManager: tabManager,
            bookmarksStore: bookmarksStore,
            readLaterStore: readLaterStore
        )
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    /// Open the three SQLite stores under Application Support. Failures are
    /// non-fatal — the affected feature just stops persisting until restart.
    @MainActor
    private func ensureStores() {
        guard historyStore == nil else { return }
        do {
            let dir = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            ).appendingPathComponent("NativeBrowser", isDirectory: true)

            historyStore   = try HistoryStore(path: dir.appendingPathComponent("history.sqlite"))
            bookmarksStore = try BookmarksStore(path: dir.appendingPathComponent("bookmarks.sqlite"))
            readLaterStore = try ReadLaterStore(path: dir.appendingPathComponent("readlater.sqlite"))
        } catch {
            NSLog("NativeBrowser: failed to open persistent stores: \(error)")
        }
    }

    /// macOS hands us URLs the user opened from other apps (or from the
    /// system's "open with" menu) once we're declared as a default-browser
    /// candidate via CFBundleURLTypes. Open each in a new tab.
    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            windowController?.openExternalURL(url.absoluteString)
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
        return false
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        return .terminateNow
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
