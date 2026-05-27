import Foundation

final class FakeDDG: DDGFetching, @unchecked Sendable {
    var results: [Suggestion] = []
    var error: Error?
    var calls = 0
    func fetch(query: String) async throws -> [Suggestion] {
        calls += 1
        if let e = error { throw e }
        return results
    }
}

/// Stub history source so tests don't open real SQLite files.
@MainActor
final class StubHistorySource: HistorySourceProtocol {
    let canned: [Suggestion]
    init(canned: [Suggestion]) { self.canned = canned }
    func suggestions(for query: String, limit: Int) -> [Suggestion] {
        Array(canned.prefix(limit))
    }
}

@main
struct SuggestionsServiceTests {
    @MainActor
    static func main() {
        var passed = true

        passed = testEmptyQueryClearsResults() && passed
        passed = testHistoryOnlyImmediate() && passed
        passed = testMergeHistoryFirstThenDDG() && passed
        passed = testDuplicateURLDeduped() && passed
        passed = testDDGFailureKeepsHistoryOnly() && passed
        passed = testCancelPendingPreventsSecondCallback() && passed

        if !passed { exit(1) }
        print("SuggestionsServiceTests passed")
    }

    @MainActor
    static func makeService(history: [Suggestion] = [], ddg: [Suggestion] = [], ddgError: Error? = nil) -> (SuggestionsService, FakeDDG) {
        let historySource = StubHistorySource(canned: history)
        let fakeDDG = FakeDDG()
        fakeDDG.results = ddg
        fakeDDG.error = ddgError
        return (SuggestionsService(history: historySource, ddg: fakeDDG, debounceMs: 1), fakeDDG)
    }

    @MainActor
    static func testEmptyQueryClearsResults() -> Bool {
        let (svc, _) = makeService(history: [.init(kind: .history, displayText: "x", navigationURL: "https://x.com/", rank: 1)])
        nonisolated(unsafe) var received: [[Suggestion]] = []
        svc.update(query: "") { received.append($0) }
        waitMs(50)
        guard received == [[]] else {
            fputs("FAIL: empty query should produce one [] callback, got \(received)\n", stderr)
            return false
        }
        return true
    }

    @MainActor
    static func testHistoryOnlyImmediate() -> Bool {
        let hist = [Suggestion(kind: .history, displayText: "apple.com", navigationURL: "https://apple.com/", rank: 5)]
        let (svc, _) = makeService(history: hist, ddg: [])
        nonisolated(unsafe) var received: [[Suggestion]] = []
        svc.update(query: "app") { received.append($0) }
        guard received.first == hist else {
            fputs("FAIL: expected history immediately, got \(received.first ?? [])\n", stderr)
            return false
        }
        waitMs(50)
        return true
    }

    @MainActor
    static func testMergeHistoryFirstThenDDG() -> Bool {
        let hist = [Suggestion(kind: .history, displayText: "apple.com", navigationURL: "https://apple.com/", rank: 5)]
        let ddg = [Suggestion(kind: .search, displayText: "apple store", navigationURL: "https://duckduckgo.com/?q=apple%20store", rank: 0)]
        let (svc, _) = makeService(history: hist, ddg: ddg)
        nonisolated(unsafe) var received: [[Suggestion]] = []
        svc.update(query: "app") { received.append($0) }
        waitMs(100)
        guard received.count == 2 else {
            fputs("FAIL: expected 2 callbacks (history then merged), got \(received.count)\n", stderr)
            return false
        }
        guard received[1].count == 2 else {
            fputs("FAIL: merged callback expected 2 items, got \(received[1].count)\n", stderr)
            return false
        }
        guard received[1][0].kind == .history, received[1][1].kind == .search else {
            fputs("FAIL: order wrong: \(received[1])\n", stderr)
            return false
        }
        return true
    }

    @MainActor
    static func testDuplicateURLDeduped() -> Bool {
        let hist = [Suggestion(kind: .history, displayText: "apple", navigationURL: "https://apple.com/", rank: 5)]
        let ddg = [
            Suggestion(kind: .search, displayText: "apple.com", navigationURL: "https://apple.com/", rank: 0),
            Suggestion(kind: .search, displayText: "apple store", navigationURL: "https://duckduckgo.com/?q=apple%20store", rank: 0),
        ]
        let (svc, _) = makeService(history: hist, ddg: ddg)
        nonisolated(unsafe) var received: [[Suggestion]] = []
        svc.update(query: "app") { received.append($0) }
        waitMs(100)
        let merged = received.last ?? []
        guard merged.count == 2 else {
            fputs("FAIL: dedupe failed, got \(merged.count) items: \(merged)\n", stderr)
            return false
        }
        guard merged.filter({ $0.navigationURL == "https://apple.com/" }).count == 1 else {
            fputs("FAIL: apple.com appears more than once: \(merged)\n", stderr)
            return false
        }
        return true
    }

    @MainActor
    static func testDDGFailureKeepsHistoryOnly() -> Bool {
        let hist = [Suggestion(kind: .history, displayText: "x", navigationURL: "https://x.com/", rank: 5)]
        let (svc, _) = makeService(history: hist, ddg: [], ddgError: NSError(domain: "test", code: 1))
        nonisolated(unsafe) var received: [[Suggestion]] = []
        svc.update(query: "x") { received.append($0) }
        waitMs(100)
        guard !received.isEmpty, received.last == hist else {
            fputs("FAIL: expected history-only after DDG failure, got \(received)\n", stderr)
            return false
        }
        return true
    }

    @MainActor
    static func testCancelPendingPreventsSecondCallback() -> Bool {
        let hist = [Suggestion(kind: .history, displayText: "x", navigationURL: "https://x.com/", rank: 5)]
        let ddg = [Suggestion(kind: .search, displayText: "xyz", navigationURL: "https://duckduckgo.com/?q=xyz", rank: 0)]
        let (svc, fakeDDG) = makeService(history: hist, ddg: ddg)
        nonisolated(unsafe) var received: [[Suggestion]] = []
        svc.update(query: "x") { received.append($0) }
        svc.cancelPending()
        waitMs(100)
        guard received.count == 1 else {
            fputs("FAIL: cancelPending should have prevented merge callback, got \(received.count) callbacks\n", stderr)
            return false
        }
        guard fakeDDG.calls == 0 else {
            fputs("FAIL: cancelPending should have prevented DDG fetch, but it ran \(fakeDDG.calls) times\n", stderr)
            return false
        }
        return true
    }

    static func waitMs(_ ms: Int) {
        let deadline = Date().addingTimeInterval(TimeInterval(ms) / 1000.0)
        while Date() < deadline {
            RunLoop.current.run(mode: .default, before: deadline)
        }
    }
}
