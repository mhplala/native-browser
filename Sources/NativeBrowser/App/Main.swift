import AppKit

@main
struct NativeBrowserMain {
    static func main() {
        #if CEF_ENABLED
        let application = CEFApplicationBridge.sharedApplication()
        #else
        let application = NSApplication.shared
        #endif
        let delegate = BrowserAppDelegate()

        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
    }
}
