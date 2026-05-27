import AppKit

@MainActor
final class BrowserWindowController: NSWindowController {
    private let browserHost: BrowserHosting
    private let toolbarView = BrowserToolbarView()
    private let toolbarBackground = NSVisualEffectView()
    private let browserContainer = NSView()
    private let errorLabel = NSTextField(labelWithString: "")

    init(browserHost: BrowserHosting) {
        self.browserHost = browserHost

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1180, height: 760),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.minSize = NSSize(width: 760, height: 480)
        window.title = "Native Browser"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.center()

        super.init(window: window)
        configureContent()
        bindBrowser()
    }

    required init?(coder: NSCoder) {
        nil
    }

    override func close() {
        browserHost.close()
        super.close()
    }

    private func configureContent() {
        guard let contentView = window?.contentView else {
            return
        }

        // Chromium's macOS compositor attaches via CoreAnimation layers. The
        // browser's parent view chain must be layer-backed up to the window's
        // contentView, otherwise the renderer side cannot bind a surface and
        // Chromium silently falls back to an in-process / no-renderer path.
        contentView.wantsLayer = true

        let rootView = NSView()
        rootView.wantsLayer = true
        rootView.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(rootView)

        toolbarBackground.material = .headerView
        toolbarBackground.blendingMode = .withinWindow
        toolbarBackground.state = .active
        toolbarBackground.translatesAutoresizingMaskIntoConstraints = false

        toolbarView.translatesAutoresizingMaskIntoConstraints = false
        browserContainer.wantsLayer = true
        browserContainer.translatesAutoresizingMaskIntoConstraints = false
        browserHost.view.translatesAutoresizingMaskIntoConstraints = false
        errorLabel.font = NSFont.systemFont(ofSize: 14, weight: .medium)
        errorLabel.textColor = .secondaryLabelColor
        errorLabel.alignment = .center
        errorLabel.isHidden = true
        errorLabel.translatesAutoresizingMaskIntoConstraints = false

        rootView.addSubview(browserContainer)
        rootView.addSubview(toolbarBackground)
        toolbarBackground.addSubview(toolbarView)
        browserContainer.addSubview(browserHost.view)
        browserContainer.addSubview(errorLabel)

        NSLayoutConstraint.activate([
            rootView.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            rootView.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            rootView.topAnchor.constraint(equalTo: contentView.topAnchor),
            rootView.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),

            toolbarBackground.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            toolbarBackground.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            toolbarBackground.topAnchor.constraint(equalTo: rootView.topAnchor),
            toolbarBackground.heightAnchor.constraint(equalToConstant: 66),

            toolbarView.leadingAnchor.constraint(equalTo: toolbarBackground.leadingAnchor, constant: 84),
            toolbarView.trailingAnchor.constraint(equalTo: toolbarBackground.trailingAnchor, constant: -12),
            toolbarView.bottomAnchor.constraint(equalTo: toolbarBackground.bottomAnchor, constant: -8),
            toolbarView.heightAnchor.constraint(equalToConstant: 34),

            browserContainer.leadingAnchor.constraint(equalTo: rootView.leadingAnchor),
            browserContainer.trailingAnchor.constraint(equalTo: rootView.trailingAnchor),
            browserContainer.topAnchor.constraint(equalTo: toolbarBackground.bottomAnchor),
            browserContainer.bottomAnchor.constraint(equalTo: rootView.bottomAnchor),

            browserHost.view.leadingAnchor.constraint(equalTo: browserContainer.leadingAnchor),
            browserHost.view.trailingAnchor.constraint(equalTo: browserContainer.trailingAnchor),
            browserHost.view.topAnchor.constraint(equalTo: browserContainer.topAnchor),
            browserHost.view.bottomAnchor.constraint(equalTo: browserContainer.bottomAnchor),

            errorLabel.centerXAnchor.constraint(equalTo: browserContainer.centerXAnchor),
            errorLabel.centerYAnchor.constraint(equalTo: browserContainer.centerYAnchor),
            errorLabel.leadingAnchor.constraint(greaterThanOrEqualTo: browserContainer.leadingAnchor, constant: 40),
            errorLabel.trailingAnchor.constraint(lessThanOrEqualTo: browserContainer.trailingAnchor, constant: -40)
        ])
    }

    private func bindBrowser() {
        toolbarView.onNavigate = { [weak self] input in
            self?.browserHost.load(input)
        }
        toolbarView.onBack = { [weak self] in
            self?.browserHost.goBack()
        }
        toolbarView.onForward = { [weak self] in
            self?.browserHost.goForward()
        }
        toolbarView.onReloadOrStop = { [weak self] isLoading in
            if isLoading {
                self?.browserHost.stopLoading()
            } else {
                self?.browserHost.reload()
            }
        }

        browserHost.stateDidChange = { [weak self] state in
            self?.apply(state)
        }
        apply(browserHost.currentState)
    }

    private func apply(_ state: BrowserState) {
        window?.title = state.title.isEmpty ? "Native Browser" : state.title
        toolbarView.apply(state)

        if let errorMessage = state.visibleErrorMessage {
            errorLabel.stringValue = errorMessage
            errorLabel.isHidden = false
        } else {
            errorLabel.stringValue = ""
            errorLabel.isHidden = true
        }
    }
}
