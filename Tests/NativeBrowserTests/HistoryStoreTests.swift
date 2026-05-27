import Foundation

@main
@MainActor
struct HistoryStoreTests {
    static func main() {
        var passed = true

        passed = testFreshDBCreatesSchema() && passed
        passed = testRecordVisitInsertsRow() && passed
        passed = testRecordVisitRepeatIncrementsCount() && passed
        passed = testQueryMatchesURLAndTitle() && passed
        passed = testQueryRankingPrefersFrequentRecent() && passed
        passed = testEmptyQueryReturnsAll() && passed

        if !passed { exit(1) }
        print("HistoryStoreTests passed")
    }

    static func tempDBURL() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("native-browser-test-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("history.sqlite")
    }

    static func testFreshDBCreatesSchema() -> Bool {
        let url = tempDBURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try HistoryStore(path: url)
            let rows = store.query(matching: "anything", limit: 5)
            store.close()
            guard rows.isEmpty else {
                fputs("FAIL: fresh DB should return no rows, got \(rows.count)\n", stderr)
                return false
            }
            return true
        } catch {
            fputs("FAIL: fresh DB threw: \(error)\n", stderr)
            return false
        }
    }

    static func testRecordVisitInsertsRow() -> Bool {
        let url = tempDBURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try HistoryStore(path: url)
            store.recordVisit(url: "https://example.com/", title: "Example")
            let rows = store.query(matching: "example", limit: 5)
            store.close()
            guard rows.count == 1 else {
                fputs("FAIL: expected 1 row after recordVisit, got \(rows.count)\n", stderr)
                return false
            }
            guard rows[0].url == "https://example.com/", rows[0].title == "Example", rows[0].visitCount == 1 else {
                fputs("FAIL: row mismatch \(rows[0])\n", stderr)
                return false
            }
            return true
        } catch {
            fputs("FAIL: recordVisit test threw: \(error)\n", stderr)
            return false
        }
    }

    static func testRecordVisitRepeatIncrementsCount() -> Bool {
        let url = tempDBURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try HistoryStore(path: url)
            store.recordVisit(url: "https://example.com/", title: "First")
            store.recordVisit(url: "https://example.com/", title: "Second")
            store.recordVisit(url: "https://example.com/", title: "Third")
            let rows = store.query(matching: "example", limit: 5)
            store.close()
            guard rows.count == 1, rows[0].visitCount == 3, rows[0].title == "Third" else {
                fputs("FAIL: expected count=3 title=Third, got \(rows.first.map(String.init(describing:)) ?? "none")\n", stderr)
                return false
            }
            return true
        } catch {
            fputs("FAIL: repeat visit test threw: \(error)\n", stderr)
            return false
        }
    }

    static func testQueryMatchesURLAndTitle() -> Bool {
        let url = tempDBURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try HistoryStore(path: url)
            store.recordVisit(url: "https://apple.com/iphone", title: "iPhone")
            store.recordVisit(url: "https://github.com/", title: "GitHub")
            store.recordVisit(url: "https://news.example.org/", title: "Apple news today")

            let byURL = store.query(matching: "iphone", limit: 5)
            let byTitle = store.query(matching: "Apple news", limit: 5)
            store.close()

            guard byURL.count == 1, byURL[0].url.contains("iphone") else {
                fputs("FAIL: URL match: \(byURL)\n", stderr)
                return false
            }
            guard byTitle.count == 1, byTitle[0].url.contains("news.example") else {
                fputs("FAIL: title match: \(byTitle)\n", stderr)
                return false
            }
            return true
        } catch {
            fputs("FAIL: match test threw: \(error)\n", stderr)
            return false
        }
    }

    static func testQueryRankingPrefersFrequentRecent() -> Bool {
        let url = tempDBURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try HistoryStore(path: url)
            store.recordVisit(url: "https://test.com/old", title: "old", at: Date(timeIntervalSinceNow: -86400 * 30))
            for _ in 0..<5 {
                store.recordVisit(url: "https://test.com/new", title: "new")
            }
            let rows = store.query(matching: "test", limit: 5)
            store.close()
            guard rows.count == 2 else {
                fputs("FAIL: expected 2 rows, got \(rows.count)\n", stderr)
                return false
            }
            guard rows[0].url.contains("/new") else {
                fputs("FAIL: expected /new first (5 recent visits beats 1 old), got \(rows[0].url)\n", stderr)
                return false
            }
            return true
        } catch {
            fputs("FAIL: ranking test threw: \(error)\n", stderr)
            return false
        }
    }

    static func testEmptyQueryReturnsAll() -> Bool {
        let url = tempDBURL()
        defer { try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        do {
            let store = try HistoryStore(path: url)
            store.recordVisit(url: "https://a.com/", title: "A")
            store.recordVisit(url: "https://b.com/", title: "B")
            let rows = store.query(matching: "", limit: 5)
            store.close()
            guard rows.count == 2 else {
                fputs("FAIL: empty query should return all rows, got \(rows.count)\n", stderr)
                return false
            }
            return true
        } catch {
            fputs("FAIL: empty query test threw: \(error)\n", stderr)
            return false
        }
    }
}
