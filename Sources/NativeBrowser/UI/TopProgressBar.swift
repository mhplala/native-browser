import AppKit

/// Thin progress bar that sits flush below the toolbar — Safari-style.
///
/// Drives off the active tab's BrowserState:
///   - .show() when isLoading flips on
///   - .setProgress(p) as CEF reports loadingProgress
///   - .hide() when isLoading flips off (jumps to 100% then fades out)
///
/// Suppressed for `app://` URLs since the newtab page loads instantly
/// and a bar would just flash.
@MainActor
final class TopProgressBar: NSView {
    private let barLayer = CALayer()
    private var lastProgress: CGFloat = 0
    /// Set to true between show() and hide() so we know whether to
    /// jump-to-100% on completion. Without this we'd flash a tiny bar
    /// every time a tab swaps without ever loading.
    private var loading = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        barLayer.backgroundColor = NSColor.controlAccentColor.cgColor
        layer?.addSublayer(barLayer)
        alphaValue = 0
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        barLayer.frame = CGRect(x: 0, y: 0,
                                width: bounds.width * lastProgress,
                                height: bounds.height)
    }

    /// Move the bar to a new width. Animates unless `animated` is false.
    func setProgress(_ progress: Double, animated: Bool = true) {
        let clamped = CGFloat(max(0, min(1, progress)))
        // Don't allow progress to slide backwards mid-load — Chrome doesn't.
        if loading, clamped < lastProgress { return }
        lastProgress = clamped
        let width = bounds.width * lastProgress
        CATransaction.begin()
        CATransaction.setAnimationDuration(animated ? 0.25 : 0)
        barLayer.frame = CGRect(x: 0, y: 0, width: width, height: bounds.height)
        CATransaction.commit()
    }

    /// Begin showing the bar. If we have no concrete progress yet, jump
    /// to a small starting value so the user sees motion immediately.
    func show(initialProgress: Double = 0.08) {
        loading = true
        animator().alphaValue = 1
        // Restart from scratch if we were already at 100% from a previous load
        if lastProgress >= 0.99 { setProgress(0, animated: false) }
        setProgress(max(initialProgress, Double(lastProgress)))
    }

    /// Finish: jump to 100%, then fade out and reset.
    func hide() {
        loading = false
        setProgress(1.0)
        // Brief delay so the user actually sees the fill complete.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.18) { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.18
                self.animator().alphaValue = 0
            }, completionHandler: { [weak self] in
                self?.setProgress(0, animated: false)
            })
        }
    }
}
