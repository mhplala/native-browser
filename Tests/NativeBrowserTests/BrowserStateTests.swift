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

        print("BrowserStateTests passed")
    }
}
