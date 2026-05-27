import AppKit

@MainActor
protocol BrowserHosting: AnyObject {
    var view: NSView { get }
    var currentState: BrowserState { get }
    var stateDidChange: (@MainActor (BrowserState) -> Void)? { get set }

    func load(_ input: String)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func close()
}
