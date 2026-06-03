import AppKit

@MainActor
final class ChromiumBrowserHost: NSObject, BrowserHosting, CEFBrowserBridgeDelegate, CEFBrowserBridgeHistorySink {
    let view: NSView
    var currentState: BrowserState {
        state
    }
    var stateDidChange: (@MainActor (BrowserState) -> Void)?
    /// Delivers a resized 16×16 favicon image (or nil on fetch failure) + source URL.
    /// Wired by TabManager.createTab to update the tab's pill icon.
    var faviconDidUpdate: (@MainActor (NSImage?, String) -> Void)?
    /// Called when a popup/target="_blank" should open in a new tab.
    /// Wired by TabManager.createTab.
    var openInNewTab: (@MainActor (String) -> Void)?

    private let bridge: CEFBrowserBridge
    private let historyStore: HistoryStore?
    private var state: BrowserState {
        didSet {
            stateDidChange?(state)
        }
    }

    init(initialURL: String, historyStore: HistoryStore?) {
        self.historyStore = historyStore
        let normalizedURL = URLNormalizer.normalize(initialURL) ?? "https://www.apple.com"
        let bridge = CEFBrowserBridge(initialURL: normalizedURL)

        self.bridge = bridge
        self.view = bridge.view
        self.state = BrowserState(
            title: "Native Browser",
            displayURL: normalizedURL,
            isLoading: true,
            canGoBack: false,
            canGoForward: false,
            errorMessage: nil,
            loadingProgress: nil
        )

        super.init()
        bridge.delegate = self
        bridge.historySink = self
    }

    func load(_ input: String) {
        guard let normalizedURL = URLNormalizer.normalize(input) else {
            updateState {
                $0.errorMessage = "Enter a URL or search term."
                $0.isLoading = false
            }
            return
        }

        updateState {
            $0.displayURL = normalizedURL
            $0.isLoading = true
            $0.errorMessage = nil
            $0.loadingProgress = nil
        }
        bridge.loadURL(normalizedURL)
    }

    func goBack() {
        bridge.goBack()
    }

    func goForward() {
        bridge.goForward()
    }

    func reload() {
        updateState {
            $0.isLoading = true
            $0.errorMessage = nil
            $0.loadingProgress = nil
        }
        bridge.reload()
    }

    func stopLoading() {
        bridge.stopLoading()
    }

    func close() {
        bridge.close()
    }

    /// Extract current page's display text via CEF's CefFrame::GetText
    /// (renderer-async). Completion fires on the main actor with the
    /// text on success or nil if extraction failed (no browser, dead
    /// frame, empty page). Used by Cmd+Shift+S summarize flow.
    func extractPageText() async -> String? {
        await withCheckedContinuation { continuation in
            bridge.extractPageText { text in
                // CEFBridge guarantees the callback is on main queue.
                continuation.resume(returning: text)
            }
        }
    }

    nonisolated func browserBridgeDidCreateBrowser() {
        Task { @MainActor [weak self] in
            guard let self else {
                return
            }
            stateDidChange?(state)
        }
    }

    nonisolated func browserBridgeDidChangeTitle(_ title: String) {
        Task { @MainActor [weak self] in
            self?.updateState {
                $0.title = title.isEmpty ? "Native Browser" : title
            }
        }
    }

    nonisolated func browserBridgeDidChangeURL(_ url: String) {
        Task { @MainActor [weak self] in
            self?.updateState {
                $0.displayURL = url
                $0.errorMessage = nil
            }
        }
    }

    nonisolated func browserBridgeDidChangeLoading(_ isLoading: Bool, canGoBack: Bool, canGoForward: Bool) {
        Task { @MainActor [weak self] in
            self?.updateState {
                $0.isLoading = isLoading
                $0.canGoBack = canGoBack
                $0.canGoForward = canGoForward
                if isLoading {
                    $0.errorMessage = nil
                } else {
                    $0.loadingProgress = nil
                }
            }
        }
    }

    nonisolated func browserBridgeDidChangeLoadingProgress(_ progress: Double) {
        Task { @MainActor [weak self] in
            self?.updateState {
                $0.loadingProgress = progress
            }
        }
    }

    nonisolated func browserBridgeDidFail(withMessage message: String, failingURL url: String) {
        Task { @MainActor [weak self] in
            self?.updateState {
                if !url.isEmpty {
                    $0.displayURL = url
                }
                $0.isLoading = false
                $0.errorMessage = message
                $0.loadingProgress = nil
            }
        }
    }

    nonisolated func browserBridgeDidChangeFaviconURL(_ faviconURL: String) {
        Task { @MainActor [weak self] in
            guard let self, let url = URL(string: faviconURL) else { return }
            await self.fetchAndDeliverFavicon(from: url, originalURL: faviconURL)
        }
    }

    nonisolated func browserBridgeDidRequestNewTab(withURL url: String) {
        Task { @MainActor [weak self] in
            self?.openInNewTab?(url)
        }
    }

    private func fetchAndDeliverFavicon(from url: URL, originalURL: String) async {
        do {
            let (data, _) = try await URLSession.shared.data(from: url)
            guard let image = NSImage(data: data) else { return }
            let icon = resizedFavicon(image)
            faviconDidUpdate?(icon, originalURL)
        } catch {
            faviconDidUpdate?(nil, originalURL)
        }
    }

    private func resizedFavicon(_ image: NSImage) -> NSImage {
        let size = NSSize(width: 16, height: 16)
        let result = NSImage(size: size)
        result.lockFocus()
        image.draw(in: NSRect(origin: .zero, size: size),
                   from: NSRect(origin: .zero, size: image.size),
                   operation: .copy,
                   fraction: 1)
        result.unlockFocus()
        return result
    }

    nonisolated func recordVisit(_ url: String, title: String) {
        Task { @MainActor [weak self] in
            self?.historyStore?.recordVisit(url: url, title: title)
        }
    }

    private func updateState(_ changes: (inout BrowserState) -> Void) {
        var nextState = state
        changes(&nextState)
        state = nextState
    }
}
