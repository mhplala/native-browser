import AppKit

@main
struct NativeBrowserMain {
    static func main() {
        let application = NSApplication.shared
        let delegate = BrowserAppDelegate()

        application.delegate = delegate
        application.setActivationPolicy(.regular)
        application.run()
    }
}
