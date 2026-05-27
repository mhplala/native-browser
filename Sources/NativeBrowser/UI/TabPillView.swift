import AppKit

// ---------------------------------------------------------------------------
// TabPillView — clickable pill: [favicon/letter | title | hover ×]
//
// Intentionally avoids nesting NSButton inside the view — text field subviews
// would eat mouseDown before the button ever sees it. Instead TabPillView
// owns the mouse handling directly, and hitTest redirects non-interactive
// subview hits back to self so the button below them never intercepts.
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

    // MARK: - Visual-feedback layer
    private let bgLayer = CALayer()

    // MARK: - Hover / press state
    private var trackingArea: NSTrackingArea?
    private var isHovered = false
    private var isPressed = false

    // MARK: - Init

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        focusRingType = .none
        setupBgLayer()
        setupSubviews()
        updateTrackingArea()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    override var canBecomeKeyView: Bool { false }

    // MARK: - Public API

    func configure(title: String, favicon: NSImage?, tabID: UUID) {
        titleLabel.stringValue = shortTitle(from: title)
        if let img = favicon {
            faviconView.image = img
            faviconView.isHidden  = false
            letterLabel.isHidden  = true
        } else {
            faviconView.isHidden  = true
            letterLabel.stringValue = firstLetter(from: title)
            letterLabel.isHidden  = false
        }
    }

    // MARK: - Rubber-band spring animation on first appearance

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else { return }
        let spring = CASpringAnimation(keyPath: "transform.scale")
        spring.fromValue     = 0.72
        spring.toValue       = 1.0
        spring.mass          = 0.8
        spring.stiffness     = 380
        spring.damping       = 18
        spring.initialVelocity = 6
        spring.duration      = spring.settlingDuration
        layer?.add(spring, forKey: "pillAppear")
    }

    // MARK: - Background layer

    private func setupBgLayer() {
        wantsLayer = true
        bgLayer.cornerRadius   = 7
        bgLayer.masksToBounds  = true
        bgLayer.backgroundColor = NSColor.clear.cgColor
        layer?.addSublayer(bgLayer)
    }

    override func layout() {
        super.layout()
        bgLayer.frame = bounds.insetBy(dx: 2, dy: 3)
    }

    private func applyBackground() {
        // Hover shows nothing on the pill itself — only the × button appears.
        // Press still flashes a very subtle dim so the click is felt.
        let isDark = effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        let alpha: CGFloat = isPressed ? (isDark ? 0.14 : 0.08) : 0

        CATransaction.begin()
        CATransaction.setAnimationDuration(isPressed ? 0.0 : 0.10)
        bgLayer.backgroundColor = NSColor.labelColor.withAlphaComponent(alpha).cgColor
        CATransaction.commit()
    }

    // MARK: - Hit-test: redirect label/icon hits to self (keep close button's own area)

    override func hitTest(_ point: NSPoint) -> NSView? {
        let hit = super.hitTest(point)
        // Non-interactive subviews: pass event to the pill itself
        if hit === letterLabel || hit === titleLabel || hit === faviconView || hit === self {
            return bounds.contains(convert(point, from: superview)) ? self : nil
        }
        return hit  // closeButton or nil
    }

    // MARK: - Mouse events

    override var acceptsFirstResponder: Bool { false }

    override func mouseDown(with event: NSEvent) {
        isPressed = true
        applyBackground()
    }

    override func mouseUp(with event: NSEvent) {
        isPressed = false
        applyBackground()
        let loc = convert(event.locationInWindow, from: nil)
        if bounds.contains(loc) { onActivate?() }
    }

    /// Absorb drag so it doesn't accidentally fire the parent's drag handler.
    override func mouseDragged(with event: NSEvent) {}

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
        applyBackground()
        closeButton.isHidden = false
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
        isPressed = false
        applyBackground()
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
        let raw = title.isEmpty ? "New Tab" : title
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
        pillView = TabPillView(frame: NSRect(x: 0, y: 0, width: 140, height: 28))
        super.init(itemIdentifier: itemIdentifier)
        pillView.configure(title: tab.state.title, favicon: tab.favicon, tabID: tab.id)
        view     = pillView
        minSize  = NSSize(width: 80,  height: 28)
        maxSize  = NSSize(width: 200, height: 28)
    }

    func configure(with tab: TabItem) {
        pillView.configure(title: tab.state.title, favicon: tab.favicon, tabID: tab.id)
    }
}
