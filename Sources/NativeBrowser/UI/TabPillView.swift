import AppKit

// ---------------------------------------------------------------------------
// TabPillView — clickable pill: [favicon/letter | title | hover ×]
//
// Intentionally avoids nesting NSButton inside the view — text field subviews
// would eat mouseDown before the button ever sees it. Instead TabPillView
// owns the mouse handling directly, and hitTest redirects non-interactive
// subview hits back to self so the button below them never intercepts.
//
// No background fill on rest, hover, or press — clicks are silent visually,
// hover only reveals the × close button.
// ---------------------------------------------------------------------------
@MainActor
final class TabPillView: NSView {

    // MARK: - Callbacks
    var onActivate: (() -> Void)?
    var onClose: (() -> Void)?

    // MARK: - Subviews
    private let faviconView  = NSImageView()
    /// Shown when there is no favicon — first letter of the page title.
    private let letterLabel  = NSTextField(labelWithString: "")
    private let titleLabel   = NSTextField(labelWithString: "")
    private let closeButton  = NSButton()

    private var trackingArea: NSTrackingArea?

    // MARK: - Init

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
        wantsLayer = true
        setupSubviews()
        updateTrackingArea()
        // Resist being stretched by the toolbar's centre group.
        setContentHuggingPriority(.required, for: .horizontal)
        setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var canBecomeKeyView: Bool { false }

    /// NSToolbarItem's deprecated minSize/maxSize are ignored on macOS 12+.
    /// Provide an explicit intrinsic size so the toolbar's layout pass
    /// gives us a pill, not a runway across the whole centre group.
    override var intrinsicContentSize: NSSize {
        NSSize(width: 160, height: 28)
    }

    // MARK: - Public API

    /// Last-applied values — used to skip redundant NSTextField /
    /// NSImageView writes on every CEF state push. configure(with:) gets
    /// called from `handleTabStateChanged`, which fires many times per
    /// second during a load. Re-assigning the same NSImage / stringValue
    /// is a small redraw, but multiplied by every pill + every callback
    /// it shows up as a perceptible toolbar flicker.
    private var lastShortTitle: String?
    private var lastLetter: String?
    private var lastFavicon: NSImage?

    func configure(title: String, favicon: NSImage?, tabID: UUID) {
        let short = shortTitle(from: title)
        if lastShortTitle != short {
            titleLabel.stringValue = short
            lastShortTitle = short
        }
        if let img = favicon {
            if lastFavicon !== img {
                faviconView.image = img
                lastFavicon = img
            }
            if faviconView.isHidden { faviconView.isHidden = false }
            if !letterLabel.isHidden { letterLabel.isHidden = true }
        } else {
            if !faviconView.isHidden { faviconView.isHidden = true }
            let letter = firstLetter(from: title)
            if lastLetter != letter {
                letterLabel.stringValue = letter
                lastLetter = letter
            }
            if letterLabel.isHidden { letterLabel.isHidden = false }
        }
    }

    // MARK: - Calm appear animation on first appearance

    /// Guard so the entrance plays once per pill lifetime. AppKit can fire
    /// viewDidMoveToWindow again during fullscreen / toolbar reflow, and
    /// re-running the animation would visibly stutter the pill.
    private var didPlayAppearAnimation = false

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil, !didPlayAppearAnimation else { return }
        didPlayAppearAnimation = true
        // No spring: easeOut scale + fade is calmer and matches the rest
        // of the system's chrome animations. ~180 ms, 0.96→1.0 scale is
        // subtle enough to read as "easing in" without bouncing.
        let scale = CABasicAnimation(keyPath: "transform.scale")
        scale.fromValue = 0.96
        scale.toValue   = 1.0

        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 0
        fade.toValue   = 1

        let group = CAAnimationGroup()
        group.animations     = [scale, fade]
        group.duration       = 0.18
        group.timingFunction = CAMediaTimingFunction(name: .easeOut)
        layer?.add(group, forKey: "pillAppear")
    }

    // MARK: - Hit-test: redirect label/icon hits to self (keep close button's own area)

    override func hitTest(_ point: NSPoint) -> NSView? {
        // super.hitTest already returns nil when `point` is outside our frame,
        // so by the time `hit` is non-nil and lands on a non-interactive
        // subview we're guaranteed to be inside bounds. The old extra
        // `bounds.contains(convert(point, from: superview))` check on top
        // of that was redundant and easy to misread as a coord-space bug
        // (NSView hitTest's `point` is in the SUPERVIEW's coords, not ours).
        let hit = super.hitTest(point)
        // Redirect non-interactive subview hits back to self so mouseDown
        // lands on the pill (otherwise NSTextField/NSImageView eats it).
        // closeButton (and nil) pass through unchanged.
        if hit === letterLabel || hit === titleLabel || hit === faviconView {
            return self
        }
        return hit
    }

    // MARK: - Mouse events

    override var acceptsFirstResponder: Bool { false }

    override func mouseDown(with event: NSEvent) { /* swallow press */ }

    override func mouseUp(with event: NSEvent) {
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) { onActivate?() }
    }

    /// Absorb drag so it doesn't accidentally fire the parent's drag handler.
    override func mouseDragged(with event: NSEvent) {}

    override func mouseEntered(with event: NSEvent) {
        closeButton.isHidden = false
    }

    override func mouseExited(with event: NSEvent) {
        closeButton.isHidden = true
    }

    // MARK: - Tracking area

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        updateTrackingArea()
    }

    private func updateTrackingArea() {
        if let old = trackingArea { removeTrackingArea(old) }
        let area = NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeInKeyWindow],
            owner: self,
            userInfo: nil
        )
        addTrackingArea(area)
        trackingArea = area
    }

    // MARK: - Subview layout

    private func setupSubviews() {
        let iconSize:  CGFloat = 14
        let closeSize: CGFloat = 14
        let pad:       CGFloat = 8

        // favicon image
        faviconView.imageScaling = .scaleProportionallyDown
        faviconView.translatesAutoresizingMaskIntoConstraints = false
        faviconView.isHidden = true
        addSubview(faviconView)

        // letter placeholder — NSTextField(labelWithString:) is non-editable,
        // non-selectable, so it won't intercept mouse events
        letterLabel.font      = .systemFont(ofSize: 11, weight: .medium)
        letterLabel.alignment = .center
        letterLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(letterLabel)

        // page title
        titleLabel.font                = .systemFont(ofSize: 12)
        titleLabel.lineBreakMode       = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(titleLabel)

        // close ×
        closeButton.bezelStyle    = .circular
        closeButton.isBordered    = false
        let xConfig = NSImage.SymbolConfiguration(pointSize: 13, weight: .regular)
        closeButton.image = NSImage(systemSymbolName: "xmark.circle.fill",
                                    accessibilityDescription: "Close Tab")?
            .withSymbolConfiguration(xConfig)
        closeButton.contentTintColor = NSColor.secondaryLabelColor
        closeButton.imageScaling  = .scaleProportionallyDown
        closeButton.target        = self
        closeButton.action        = #selector(didClickClose)
        closeButton.isHidden      = true
        closeButton.focusRingType = .none
        closeButton.refusesFirstResponder = true
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(closeButton)

        NSLayoutConstraint.activate([
            // favicon / letter — left side
            faviconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            faviconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            faviconView.widthAnchor.constraint(equalToConstant: iconSize),
            faviconView.heightAnchor.constraint(equalToConstant: iconSize),

            letterLabel.leadingAnchor.constraint(equalTo: leadingAnchor, constant: pad),
            letterLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            letterLabel.widthAnchor.constraint(equalToConstant: iconSize),

            // title — centre, leaves room for close button
            titleLabel.leadingAnchor.constraint(equalTo: leadingAnchor,
                                                constant: pad + iconSize + 4),
            titleLabel.trailingAnchor.constraint(equalTo: trailingAnchor,
                                                 constant: -(pad + closeSize + 4)),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),

            // close ×  — right side
            closeButton.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -pad),
            closeButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: closeSize),
            closeButton.heightAnchor.constraint(equalToConstant: closeSize),
        ])
    }

    @objc private func didClickClose() { onClose?() }

    // MARK: - Helpers

    private func shortTitle(from title: String) -> String {
        // Treat whitespace-only titles as empty — some sites set <title>
        // to a single space, or leave it blank during the initial paint
        // and only fill it in after JS runs.
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = trimmed.isEmpty ? "New Tab" : trimmed
        return raw.count > 30 ? String(raw.prefix(30)) : raw
    }

    private func firstLetter(from title: String) -> String {
        String((title.first ?? "N").uppercased())
    }
}

// ---------------------------------------------------------------------------
// TabPillItem — NSToolbarItem wrapper
// ---------------------------------------------------------------------------
@MainActor
final class TabPillItem: NSToolbarItem {
    private let pillView: TabPillView

    var onActivate: (() -> Void)? {
        get { pillView.onActivate }
        set { pillView.onActivate = newValue }
    }
    var onClose: (() -> Void)? {
        get { pillView.onClose }
        set { pillView.onClose = newValue }
    }

    init(itemIdentifier: NSToolbarItem.Identifier, tab: TabItem) {
        pillView = TabPillView(frame: NSRect(x: 0, y: 0, width: 160, height: 28))
        super.init(itemIdentifier: itemIdentifier)
        pillView.configure(title: tab.state.title, favicon: tab.favicon, tabID: tab.id)
        view     = pillView
        // TabPillView publishes its size via intrinsicContentSize +
        // .required content-hugging horizontally; that's what holds the
        // pill at ~160pt. The legacy NSToolbarItem min/max sizes below
        // are kept for pre-Sonoma but ignored on macOS 12+.
        minSize  = NSSize(width: 100, height: 28)
        maxSize  = NSSize(width: 200, height: 28)
    }

    func configure(with tab: TabItem) {
        pillView.configure(title: tab.state.title, favicon: tab.favicon, tabID: tab.id)
    }
}
