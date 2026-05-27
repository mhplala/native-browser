import Foundation

@discardableResult
func expectEqual(_ actual: String?, _ expected: String?, _ message: String) -> Bool {
    if actual == expected {
        return true
    }

    fputs("FAIL: \(message)\n  expected: \(expected ?? "nil")\n  actual:   \(actual ?? "nil")\n", stderr)
    return false
}

@main
struct URLNormalizerTests {
    static func main() {
        var passed = true

        passed = expectEqual(URLNormalizer.normalize("https://example.com/path"), "https://example.com/path", "keeps https URL") && passed
        passed = expectEqual(URLNormalizer.normalize("http://localhost:3000"), "http://localhost:3000", "keeps localhost URL with scheme") && passed
        passed = expectEqual(URLNormalizer.normalize("example.com"), "https://example.com", "adds https to bare domain") && passed
        passed = expectEqual(URLNormalizer.normalize("example.com/path"), "https://example.com/path", "adds https to domain path") && passed
        passed = expectEqual(URLNormalizer.normalize("localhost:3000"), "http://localhost:3000", "adds http to localhost") && passed
        passed = expectEqual(URLNormalizer.normalize("localhost/status"), "http://localhost/status", "adds http to localhost path") && passed
        passed = expectEqual(URLNormalizer.normalize("127.0.0.1:8080"), "http://127.0.0.1:8080", "adds http to IPv4 host") && passed
        passed = expectEqual(URLNormalizer.normalize("127.0.0.1/api"), "http://127.0.0.1/api", "adds http to IPv4 host path") && passed
        passed = expectEqual(URLNormalizer.normalize("swift cef browser"), "https://duckduckgo.com/?q=swift%20cef%20browser", "turns text into search URL") && passed
        passed = expectEqual(URLNormalizer.normalize("  "), nil, "rejects blank input") && passed

        if !passed {
            exit(1)
        }

        print("URLNormalizerTests passed")
    }
}
