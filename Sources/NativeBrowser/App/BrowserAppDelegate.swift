import AppKit

@MainActor
final class BrowserAppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: BrowserWindowController?
    private var historyStore: HistoryStore?
    private var suggestionsService: SuggestionsService?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Install the menu bar before creating any windows. Without an
        // Edit menu, NSTextField/NSSearchField shortcuts (Cmd+C/V/X/A)
        // never dispatch — they ride on the menu items' key equivalents.
        MainMenuBuilder.install()

        let initialURL = "app://newtab"
        let svc = ensureSuggestions()  // also primes self.historyStore
        let browserHost: BrowserHosting

        #if CEF_ENABLED
        // CEF is already started in NativeBrowserMain.main() before the
        // delegate is installed, so we just create the host here.
        browserHost = ChromiumBrowserHost(initialURL: initialURL, historyStore: historyStore)
        #else
        browserHost = EmptyBrowserHost(initialURL: initialURL)
        #endif

        let controller = BrowserWindowController(
            browserHost: browserHost,
            suggestionsService: svc
        )
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    @MainActor
    private func ensureSuggestions() -> SuggestionsService? {
        if let s = suggestionsService { return s }
        do {
            let appSupport = try FileManager.default.url(
                for: .applicationSupportDirectory, in: .userDomainMask,
                appropriateFor: nil, create: true
            )
            let dbURL = appSupport.appendingPathComponent("NativeBrowser/history.sqlite")
            let store = try HistoryStore(path: dbURL)
            let svc = SuggestionsService(history: HistorySource(store: store), ddg: DDGSource())
            historyStore = store
            suggestionsService = svc
            return svc
        } catch {
            NSLog("NativeBrowser: failed to open history DB: \(error). Suggestions disabled.")
            return nil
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
