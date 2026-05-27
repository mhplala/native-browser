import AppKit

// ---------------------------------------------------------------------------
// TabPillView — a single inactive-tab pill in the toolbar
//
// Layout inside the native pill button: [favicon/letter | title | close ×]
// The outer NSButton with isBordered=true gives the native Tahoe glass chrome.
// The × close button overlays the right side, hidden until mouse enters.
// ---------------------------------------------------------------------------
@MainActor
final class TabPillView: NSView {

    // MARK: - Callbacks
    var onActivate: (() -> Void)?
    var onClose: (() -> Void)?

    // MARK: - Subviews
    private let pillButton = NSButton()
    private let faviconView = NSImageView()
    private let letterLabel = NSTextField()
    private let titleLabel  = NSTextField()
    private let closeButton = NSButton()

    private var trackingArea: NSTrackingArea?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupViews()
        updateTrackingArea()
    }
    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    // MARK: - Configuration

    func configure(title: String, favicon: NSImage?, tabID: UUID) {
        titleLabel.stringValue = shortTitle(from: title)
        if let img = favicon {
            faviconView.image = img
            faviconView.isHidden = false
            letterLabel.isHidden = true
        } else {
            faviconView.isHidden = true
            letterLabel.stringValue = firstLetter(from: title)
            letterLabel.isHidden = false
        }
    }

    // MARK: - Setup

    private func setupViews() {
        pillButton.bezelStyle = .smallSquare
        pillButton.isBordered = true
        pillButton.setButtonType(.momentaryPushIn)
        pillButton.title = ""
        pillButton.target = self
        pillButton.action = #selector(didClickPill)
        pillButton.translatesAutoresizingMaskIntoConstraints = false
        addSubview(pillButton)
        NSLayoutConstraint.activate([
            pillButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            pillButton.trailingAnchor.constraint(equalTo: trailingAnchor),
            pillButton.topAnchor.constraint(equalTo: topAnchor),
            pillButton.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])

        faviconView.imageScaling = .scaleProportionallyDown
        faviconView.translatesAutoresizingMaskIntoConstraints = false
        faviconView.isHidden = true
        pillButton.addSubview(faviconView)

        letterLabel.isEditable = false
        letterLabel.isBordered = false
        letterLabel.drawsBackground = false
        letterLabel.font = .systemFont(ofSize: 11, weight: .medium)
        letterLabel.alignment = .center
        letterLabel.translatesAutoresizingMaskIntoConstraints = false
        pillButton.addSubview(letterLabel)

        titleLabel.isEditable = false
        titleLabel.isBordered = false
        titleLabel.drawsBackground = false
        titleLabel.font = .systemFont(ofSize: 12)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        pillButton.addSubview(titleLabel)

        closeButton.bezelStyle = .circular
        closeButton.isBordered = false
        closeButton.image = NSImage(systemSymbolName: "xmark", accessibilityDescription: "Close Tab")
        closeButton.imageScaling = .scaleProportionallyDown
        closeButton.target = self
        closeButton.action = #selector(didClickClose)
        closeButton.isHidden = true
        closeButton.translatesAutoresizingMaskIntoConstraints = false
        pillButton.addSubview(closeButton)

        let iconSize: CGFloat = 14
        let closeSize: CGFloat = 14
        let pad: CGFloat = 6

        NSLayoutConstraint.activate([
            faviconView.leadingAnchor.constraint(equalTo: pillButton.leadingAnchor, constant: pad),
            faviconView.centerYAnchor.constraint(equalTo: pillButton.centerYAnchor),
            faviconView.widthAnchor.constraint(equalToConstant: iconSize),
            faviconView.heightAnchor.constraint(equalToConstant: iconSize),

            letterLabel.leadingAnchor.constraint(equalTo: pillButton.leadingAnchor, constant: pad),
            letterLabel.centerYAnchor.constraint(equalTo: pillButton.centerYAnchor),
            letterLabel.widthAnchor.constraint(equalToConstant: iconSize),

            titleLabel.leadingAnchor.constraint(equalTo: pillButton.leadingAnchor, constant: pad + iconSize + 4),
            titleLabel.trailingAnchor.constraint(equalTo: pillButton.trailingAnchor, constant: -(pad + closeSize + 4)),
            titleLabel.centerYAnchor.constraint(equalTo: pillButton.centerYAnchor),

            closeButton.trailingAnchor.constraint(equalTo: pillButton.trailingAnchor, constant: -pad),
            closeButton.centerYAnchor.constraint(equalTo: pillButton.centerYAnchor),
            closeButton.widthAnchor.constraint(equalToConstant: closeSize),
            closeButton.heightAnchor.constraint(equalToConstant: closeSize),
        ])
    }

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

    override func mouseEntered(with event: NSEvent) { closeButton.isHidden = false }
    override func mouseExited(with event: NSEvent)  { closeButton.isHidden = true  }

    @objc private func didClickPill()  { onActivate?() }
    @objc private func didClickClose() { onClose?() }

    private func shortTitle(from title: String) -> String {
        let raw = title.isEmpty ? "New Tab" : title
        return raw.count > 30 ? String(raw.prefix(30)) : raw
    }

    private func firstLetter(from title: String) -> String {
        String((title.first ?? "N").uppercased())
    }
}

// ---------------------------------------------------------------------------
// TabPillItem — NSToolbarItem wrapper for TabPillView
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
        view = pillView
        minSize = NSSize(width: 80, height: 28)
        maxSize = NSSize(width: 180, height: 28)
    }

    func configure(with tab: TabItem) {
        pillView.configure(title: tab.state.title, favicon: tab.favicon, tabID: tab.id)
    }
}
