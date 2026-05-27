import AppKit

@MainActor
protocol BrowserHosting: AnyObject {
    var view: NSView { get }
    var currentState: BrowserState { get }
    var stateDidChange: (@MainActor (BrowserState) -> Void)? { get set }
    /// Called when a favicon is fetched; nil image means fetch failed.
    var faviconDidUpdate: (@MainActor (NSImage?, String) -> Void)? { get set }
    /// Called when a popup / target="_blank" should open as a new tab.
    var openInNewTab: (@MainActor (String) -> Void)? { get set }

    func load(_ input: String)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func close()
}
