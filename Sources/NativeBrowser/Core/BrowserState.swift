import Foundation

struct BrowserState: Equatable {
    var title: String
    var displayURL: String
    var isLoading: Bool
    var canGoBack: Bool
    var canGoForward: Bool
    var errorMessage: String?
    private var clampedLoadingProgress: Double?

    var loadingProgress: Double? {
        get {
            clampedLoadingProgress
        }
        set {
            clampedLoadingProgress = newValue.map { min(max($0, 0), 1) }
        }
    }

    var visibleErrorMessage: String? {
        guard let message = errorMessage?.trimmingCharacters(in: .whitespacesAndNewlines),
              !message.isEmpty else {
            return nil
        }
        return message
    }

    init(
        title: String,
        displayURL: String,
        isLoading: Bool,
        canGoBack: Bool,
        canGoForward: Bool,
        errorMessage: String?,
        loadingProgress: Double? = nil
    ) {
        self.title = title
        self.displayURL = displayURL
        self.isLoading = isLoading
        self.canGoBack = canGoBack
        self.canGoForward = canGoForward
        self.errorMessage = errorMessage
        self.clampedLoadingProgress = loadingProgress.map { min(max($0, 0), 1) }
    }

    static let initial = BrowserState(
        title: "Native Browser",
        displayURL: "",
        isLoading: false,
        canGoBack: false,
        canGoForward: false,
        errorMessage: nil,
        loadingProgress: nil
    )
}
