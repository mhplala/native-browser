import AppKit

@MainActor
final class BrowserToolbarView: NSView {
    var onNavigate: ((String) -> Void)?
    var onBack: (() -> Void)?
    var onForward: (() -> Void)?
    var onReloadOrStop: ((Bool) -> Void)?

    private let backButton = BrowserToolbarView.makeSymbolButton("chevron.left", description: "Back")
    private let forwardButton = BrowserToolbarView.makeSymbolButton("chevron.right", description: "Forward")
    private let reloadButton = BrowserToolbarView.makeSymbolButton("arrow.clockwise", description: "Reload")
    private let addressField = NSSearchField()
    private let progressBar = NSProgressIndicator()
    private var isLoading = false

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        configure()
    }

    required init?(coder: NSCoder) {
        nil
    }

    func apply(_ state: BrowserState) {
        isLoading = state.isLoading
        backButton.isEnabled = state.canGoBack
        forwardButton.isEnabled = state.canGoForward
        addressField.stringValue = state.displayURL
        progressBar.isHidden = !state.isLoading
        if state.isLoading {
            if let loadingProgress = state.loadingProgress {
                progressBar.isIndeterminate = false
                progressBar.doubleValue = loadingProgress
                progressBar.stopAnimation(nil)
            } else {
                progressBar.isIndeterminate = true
                progressBar.startAnimation(nil)
            }
        } else {
            progressBar.stopAnimation(nil)
        }
        reloadButton.image = NSImage(
            systemSymbolName: state.isLoading ? "xmark" : "arrow.clockwise",
            accessibilityDescription: state.isLoading ? "Stop" : "Reload"
        )
    }

    private func configure() {
        translatesAutoresizingMaskIntoConstraints = false

        backButton.target = self
        backButton.action = #selector(backPressed)
        forwardButton.target = self
        forwardButton.action = #selector(forwardPressed)
        reloadButton.target = self
        reloadButton.action = #selector(reloadPressed)

        addressField.target = self
        addressField.action = #selector(addressSubmitted)
        addressField.focusRingType = .none
        addressField.bezelStyle = .roundedBezel
        addressField.sendsSearchStringImmediately = false
        addressField.translatesAutoresizingMaskIntoConstraints = false

        progressBar.isIndeterminate = true
        progressBar.minValue = 0
        progressBar.maxValue = 1
        progressBar.style = .bar
        progressBar.controlSize = .mini
        progressBar.isHidden = true
        progressBar.translatesAutoresizingMaskIntoConstraints = false

        [backButton, forwardButton, reloadButton, addressField, progressBar].forEach(addSubview)

        NSLayoutConstraint.activate([
            backButton.leadingAnchor.constraint(equalTo: leadingAnchor),
            backButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            backButton.widthAnchor.constraint(equalToConstant: 28),
            backButton.heightAnchor.constraint(equalToConstant: 28),

            forwardButton.leadingAnchor.constraint(equalTo: backButton.trailingAnchor, constant: 2),
            forwardButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            forwardButton.widthAnchor.constraint(equalToConstant: 28),
            forwardButton.heightAnchor.constraint(equalToConstant: 28),

            reloadButton.leadingAnchor.constraint(equalTo: forwardButton.trailingAnchor, constant: 6),
            reloadButton.centerYAnchor.constraint(equalTo: centerYAnchor),
            reloadButton.widthAnchor.constraint(equalToConstant: 28),
            reloadButton.heightAnchor.constraint(equalToConstant: 28),

            addressField.leadingAnchor.constraint(equalTo: reloadButton.trailingAnchor, constant: 10),
            addressField.trailingAnchor.constraint(equalTo: trailingAnchor),
            addressField.centerYAnchor.constraint(equalTo: centerYAnchor),
            addressField.heightAnchor.constraint(equalToConstant: 30),

            progressBar.leadingAnchor.constraint(equalTo: addressField.leadingAnchor, constant: 8),
            progressBar.trailingAnchor.constraint(equalTo: addressField.trailingAnchor, constant: -8),
            progressBar.bottomAnchor.constraint(equalTo: addressField.bottomAnchor, constant: -2),
            progressBar.heightAnchor.constraint(equalToConstant: 2)
        ])
    }

    @objc private func addressSubmitted() {
        onNavigate?(addressField.stringValue)
    }

    @objc private func backPressed() {
        onBack?()
    }

    @objc private func forwardPressed() {
        onForward?()
    }

    @objc private func reloadPressed() {
        onReloadOrStop?(isLoading)
    }

    private static func makeSymbolButton(_ symbolName: String, description: String) -> NSButton {
        let image = NSImage(systemSymbolName: symbolName, accessibilityDescription: description) ?? NSImage()
        let button = NSButton(image: image, target: nil, action: nil)
        button.isBordered = false
        button.bezelStyle = .texturedRounded
        button.translatesAutoresizingMaskIntoConstraints = false
        button.contentTintColor = .labelColor
        return button
    }
}
