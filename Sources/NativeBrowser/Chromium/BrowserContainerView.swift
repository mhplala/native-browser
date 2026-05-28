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

    /// CEF's SetAsChild creates an NSView subview sized to whatever bounds
    /// we passed at CreateBrowser time. Its autoresizing isn't always
    /// reliable when Auto Layout grows us later (e.g. fullscreen), and in
    /// the macOS coordinate system a too-short child sticks to the BOTTOM
    /// of the parent — leaving a visible band at the TOP. Force every
    /// subview to match our bounds on each layout pass.
    override func layout() {
        super.layout()
        for sub in subviews {
            if sub.frame != bounds { sub.frame = bounds }
        }
    }

    /// CEF's CreateBrowser is async — the child NSView often lands AFTER
    /// our first layout() pass, so layout() can't resize it then. When the
    /// child finally arrives it carries the bounds we passed at create
    /// time (the initial 1180×694), which after Auto Layout has grown us
    /// taller leaves the white band at the top until something else
    /// triggers a layout (fullscreen, window resize). Catch the late
    /// arrival here and snap it to our current bounds immediately.
    override func didAddSubview(_ subview: NSView) {
        super.didAddSubview(subview)
        if subview.frame != bounds { subview.frame = bounds }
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

    // MARK: - First responder forwarding
    //
    // BrowserWindowController programmatically focuses the active tab's web
    // content via `window.makeFirstResponder(tab.browserHost.view)` on
    // tab-switch and on active-pill click. `view` here is *this* container,
    // not the CEF NSView — so without an accepts-first-responder override
    // those calls fail silently and keyboard focus stays in the chrome
    // (typed keys vanish, page scroll wheel hits no scroller). Accept, then
    // hand off to the CEF subview in becomeFirstResponder so focus ends up
    // where input actually needs to land.

    override var acceptsFirstResponder: Bool { true }

    override func becomeFirstResponder() -> Bool {
        // The single subview here is CEF's native NSView (created by
        // SetAsChild). Forward focus to it if it's mounted and willing —
        // AppKit handles the re-entrant makeFirstResponder cleanly.
        if let cefSubview = subviews.first(where: { $0.acceptsFirstResponder }),
           let window = self.window,
           window.firstResponder !== cefSubview {
            return window.makeFirstResponder(cefSubview)
        }
        return super.becomeFirstResponder()
    }
}
