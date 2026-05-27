import AppKit

/// Plain NSView whose only job is to host the native NSView subview CEF
/// creates via `SetAsChild`. Chromium handles all rendering, input,
/// focus and context menus inside its own subview; this container just
/// participates in the AppKit view hierarchy and lets autoresizing keep
/// the CEF view in sync with our bounds.
///
/// Replaces the OSRRenderingView once Task 3 lands. The bridge stores a
/// weak reference here so it can use this view's NSWindow handle if
/// needed, but no paint or input plumbing crosses this boundary.
@objc(BrowserContainerView)
@MainActor
final class BrowserContainerView: NSView {
    @objc weak var bridge: CEFBrowserBridge?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // No explicit background — any tiny gap between this container and the
        // CEF child surface should show the window's natural backing, not an
        // extra grey band.
        autoresizesSubviews = true
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { nil }

    /// CEF's `SetAsChild` needs the parent NSView to be in a real window
    /// (so it can create the GPU surface). The bridge defers
    /// `createBrowser` until we're parented; ping it here.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        bridge?.containerViewDidMoveToWindow()
    }
}
