import AppKit

@MainActor
final class BrowserAppDelegate: NSObject, NSApplicationDelegate {
    private var windowController: BrowserWindowController?
    private var cefPumpTimer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let initialURL = "https://www.apple.com"
        let browserHost: BrowserHosting

        #if CEF_ENABLED
        if CEFApplicationBridge.start() {
            browserHost = ChromiumBrowserHost(initialURL: initialURL)
            startCEFMessagePump()
        } else {
            presentCEFStartupFailure()
            browserHost = EmptyBrowserHost(initialURL: initialURL)
        }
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
        cefPumpTimer?.invalidate()
        cefPumpTimer = nil
        windowController?.close()

        #if CEF_ENABLED
        CEFApplicationBridge.drainMessageLoopBeforeShutdown()
        CEFApplicationBridge.shutdown()
        #endif
    }

    #if CEF_ENABLED
    private func startCEFMessagePump() {
        cefPumpTimer?.invalidate()
        cefPumpTimer = Timer.scheduledTimer(withTimeInterval: 0.01, repeats: true) { _ in
            CEFApplicationBridge.doMessageLoopWork()
        }
        if let cefPumpTimer {
            RunLoop.main.add(cefPumpTimer, forMode: .common)
        }
    }

    private func presentCEFStartupFailure() {
        let message = CEFApplicationBridge.lastErrorMessage()
        let error = NSError(
            domain: "NativeBrowser.CEF",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey: message.isEmpty ? "CEF failed to start." : message
            ]
        )
        NSAlert(error: error).runModal()
    }
    #endif
}
