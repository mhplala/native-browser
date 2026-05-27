import Foundation

/// A URLProtocol that returns canned responses from an in-memory map.
final class StubURLProtocol: URLProtocol {
    nonisolated(unsafe) static var responses: [String: Data] = [:]
    nonisolated(unsafe) static var errors: [String: Error] = [:]

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let key = request.url?.absoluteString ?? ""
        if let err = Self.errors[key] {
            client?.urlProtocol(self, didFailWithError: err)
            return
        }
        if let data = Self.responses[key] {
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
            return
        }
        let err = NSError(domain: "test", code: 404)
        client?.urlProtocol(self, didFailWithError: err)
    }

    override func stopLoading() {}
}

@main
struct DDGSourceTests {
    static func main() {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: cfg)
        let source = DDGSource(session: session)

        var passed = true
        passed = runSync { await testSimpleQuery(source: source) } && passed
        passed = runSync { await testEmptyResults(source: source) } && passed
        passed = runSync { await testNetworkError(source: source) } && passed
        passed = runSync { await testMalformedJSON(source: source) } && passed

        if !passed { exit(1) }
        print("DDGSourceTests passed")
    }

    static func runSync(_ body: @escaping @Sendable () async -> Bool) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result = false
        Task {
            result = await body()
            sem.signal()
        }
        sem.wait()
        return result
    }

    static func testSimpleQuery(source: DDGSource) async -> Bool {
        let url = "https://duckduckgo.com/ac/?q=swift&type=list"
        StubURLProtocol.responses = [url: Data(#"["swift",["swift tutorial","swift language","swift airlines"]]"#.utf8)]
        StubURLProtocol.errors = [:]
        do {
            let results = try await source.fetch(query: "swift")
            guard results.count == 3 else {
                fputs("FAIL: expected 3 results, got \(results.count)\n", stderr)
                return false
            }
            guard results[0].displayText == "swift tutorial", results[0].kind == .search else {
                fputs("FAIL: first result wrong: \(results[0])\n", stderr)
                return false
            }
            guard results[0].navigationURL.hasPrefix("https://duckduckgo.com/?q=swift%20tutorial") else {
                fputs("FAIL: navigationURL: \(results[0].navigationURL)\n", stderr)
                return false
            }
            return true
        } catch {
            fputs("FAIL: simple query threw: \(error)\n", stderr)
            return false
        }
    }

    static func testEmptyResults(source: DDGSource) async -> Bool {
        let url = "https://duckduckgo.com/ac/?q=xyzqq&type=list"
        StubURLProtocol.responses = [url: Data(#"["xyzqq",[]]"#.utf8)]
        StubURLProtocol.errors = [:]
        do {
            let results = try await source.fetch(query: "xyzqq")
            guard results.isEmpty else {
                fputs("FAIL: expected empty, got \(results)\n", stderr)
                return false
            }
            return true
        } catch {
            fputs("FAIL: empty query threw: \(error)\n", stderr)
            return false
        }
    }

    static func testNetworkError(source: DDGSource) async -> Bool {
        let url = "https://duckduckgo.com/ac/?q=err&type=list"
        StubURLProtocol.responses = [:]
        StubURLProtocol.errors = [url: NSError(domain: "test", code: -1)]
        do {
            _ = try await source.fetch(query: "err")
            fputs("FAIL: expected throw on network error\n", stderr)
            return false
        } catch {
            return true
        }
    }

    static func testMalformedJSON(source: DDGSource) async -> Bool {
        let url = "https://duckduckgo.com/ac/?q=bad&type=list"
        StubURLProtocol.responses = [url: Data("not valid json".utf8)]
        StubURLProtocol.errors = [:]
        do {
            _ = try await source.fetch(query: "bad")
            fputs("FAIL: expected throw on malformed JSON\n", stderr)
            return false
        } catch {
            return true
        }
    }
}
