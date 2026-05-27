import AppKit

@MainActor
final class EmptyBrowserHost: BrowserHosting {
    let view: NSView
    var currentState: BrowserState {
        state
    }
    var stateDidChange: (@MainActor (BrowserState) -> Void)?
    var faviconDidUpdate: (@MainActor (NSImage?, String) -> Void)?
    var openInNewTab: (@MainActor (String) -> Void)?

    private let titleLabel = NSTextField(labelWithString: "Chromium will appear here after CEF is connected.")
    private var state = BrowserState.initial {
        didSet {
            stateDidChange?(state)
        }
    }

    init(initialURL: String) {
        let container = NSView()
        container.wantsLayer = true
        container.layer?.backgroundColor = NSColor.windowBackgroundColor.cgColor

        titleLabel.font = NSFont.systemFont(ofSize: 15, weight: .medium)
        titleLabel.textColor = .secondaryLabelColor
        titleLabel.alignment = .center
        titleLabel.translatesAutoresizingMaskIntoConstraints = false

        container.addSubview(titleLabel)
        NSLayoutConstraint.activate([
            titleLabel.centerXAnchor.constraint(equalTo: container.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: container.centerYAnchor)
        ])

        view = container
        load(initialURL)
    }

    func load(_ input: String) {
        guard let normalizedURL = URLNormalizer.normalize(input) else {
            state.errorMessage = "Enter a URL or search term."
            return
        }

        titleLabel.stringValue = "CEF not connected yet\n\(normalizedURL)"
        state = BrowserState(
            title: "Native Browser",
            displayURL: normalizedURL,
            isLoading: false,
            canGoBack: false,
            canGoForward: false,
            errorMessage: nil,
            loadingProgress: nil
        )
    }

    func goBack() {}
    func goForward() {}
    func reload() {
        load(state.displayURL)
    }
    func stopLoading() {}
    func close() {}
}
