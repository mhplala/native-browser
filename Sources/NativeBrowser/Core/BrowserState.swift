import Foundation

struct BrowserState: Equatable {
    var title: String
    var displayURL: String
    var isLoading: Bool
    var canGoBack: Bool
    var canGoForward: Bool
    var errorMessage: String?

    static let initial = BrowserState(
        title: "Native Browser",
        displayURL: "",
        isLoading: false,
        canGoBack: false,
        canGoForward: false,
        errorMessage: nil
    )
}
