import AppKit

protocol BrowserHosting: AnyObject {
    var view: NSView { get }
    var stateDidChange: ((BrowserState) -> Void)? { get set }

    func load(_ input: String)
    func goBack()
    func goForward()
    func reload()
    func stopLoading()
    func close()
}
