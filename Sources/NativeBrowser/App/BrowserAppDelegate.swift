import AppKit

@MainActor
final class BrowserAppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: BrowserWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let initialURL = "https://www.apple.com"
        let browserHost: BrowserHosting

        #if CEF_ENABLED
        // CEF is already started in NativeBrowserMain.main() before the
        // delegate is installed, so we just create the host here.
        browserHost = ChromiumBrowserHost(initialURL: initialURL)
        #else
        browserHost = EmptyBrowserHost(initialURL: initialURL)
        #endif

        let controller = BrowserWindowController(browserHost: browserHost)
        windowController = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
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
