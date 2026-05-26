import AppKit

@main
struct NativeBrowserMain {
    static func main() {
        #if CEF_ENABLED
        let application = CEFApplicationBridge.sharedApplication()

        // CEF must be initialized before the delegate gets installed and
        // the message loop starts. Using CEF's own message loop driver
        // (CefRunMessageLoop) avoids the renderer-spawn stalls seen with
        // external pumping on macOS.
        guard CEFApplicationBridge.start() else {
            let msg = CEFApplicationBridge.lastErrorMessage()
            let error = NSError(
                domain: "NativeBrowser.CEF",
                code: 1,
                userInfo: [NSLocalizedDescriptionKey: msg.isEmpty ? "CEF failed to start." : msg]
            )
            NSAlert(error: error).runModal()
            return
        }

        let delegate = BrowserAppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)

        CEFApplicationBridge.runMessageLoop()
        CEFApplicationBridge.shutdown()
        #else
        let application = NSApplication.shared
        let delegate = BrowserAppDelegate()
        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
        #endif
    }
}
