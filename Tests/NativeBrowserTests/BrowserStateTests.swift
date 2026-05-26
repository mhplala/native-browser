import Foundation

@main
struct BrowserStateTests {
    static func main() {
        let initial = BrowserState.initial

        guard initial.title == "Native Browser" else {
            fputs("FAIL: initial title\n", stderr)
            exit(1)
        }

        guard initial.displayURL.isEmpty else {
            fputs("FAIL: initial display URL should be empty\n", stderr)
            exit(1)
        }

        guard initial.isLoading == false && initial.canGoBack == false && initial.canGoForward == false else {
            fputs("FAIL: initial navigation flags\n", stderr)
            exit(1)
        }

        guard initial.errorMessage == nil else {
            fputs("FAIL: initial error should be nil\n", stderr)
            exit(1)
        }

        guard initial.loadingProgress == nil else {
            fputs("FAIL: initial progress should be nil\n", stderr)
            exit(1)
        }

        let lowProgress = BrowserState(
            title: "Native Browser",
            displayURL: "https://example.com",
            isLoading: true,
            canGoBack: false,
            canGoForward: false,
            errorMessage: nil,
            loadingProgress: -0.2
        )
        guard lowProgress.loadingProgress == 0 else {
            fputs("FAIL: progress should clamp to lower bound\n", stderr)
            exit(1)
        }

        let highProgress = BrowserState(
            title: "Native Browser",
            displayURL: "https://example.com",
            isLoading: true,
            canGoBack: false,
            canGoForward: false,
            errorMessage: nil,
            loadingProgress: 1.4
        )
        guard highProgress.loadingProgress == 1 else {
            fputs("FAIL: progress should clamp to upper bound\n", stderr)
            exit(1)
        }

        let blankError = BrowserState(
            title: "Native Browser",
            displayURL: "https://example.invalid",
            isLoading: false,
            canGoBack: false,
            canGoForward: false,
            errorMessage: "   ",
            loadingProgress: nil
        )
        guard blankError.visibleErrorMessage == nil else {
            fputs("FAIL: blank error should not be visible\n", stderr)
            exit(1)
        }

        let readableError = BrowserState(
            title: "Native Browser",
            displayURL: "https://example.invalid",
            isLoading: false,
            canGoBack: false,
            canGoForward: false,
            errorMessage: "  Name not resolved  ",
            loadingProgress: nil
        )
        guard readableError.visibleErrorMessage == "Name not resolved" else {
            fputs("FAIL: readable error should be trimmed\n", stderr)
            exit(1)
        }

        print("BrowserStateTests passed")
    }
}
