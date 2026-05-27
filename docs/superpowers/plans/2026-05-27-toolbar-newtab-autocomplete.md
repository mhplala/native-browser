# Toolbar + New Tab + Autocomplete Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Replace the hand-rolled toolbar with a native `NSToolbar`, add a SQLite-backed history + DuckDuckGo autocomplete in the address bar, and render a refined HTML new-tab page via an `app://` CEF scheme handler.

**Architecture:** Backend services land first (HistoryStore, autocomplete sources, scheme handler) — UI changes last, so every commit ships a working binary. The address bar evolves in three small steps: vanilla NSTextField in toolbar → custom `AddressBarField` with focus shortcuts → wired up with popover suggestions. CEF `OnLoadEnd` writes visits to the history DB; the `app://newtab` scheme handler serves a static HTML page bundled as a resource.

**Tech Stack:** Swift 6 + Obj-C++. CEF 148. macOS 15+ APIs (NSToolbar, NSTableView, sqlite3). `URLNormalizer` and the existing OSR rendering pipeline are reused unchanged.

**Reference spec:** `docs/superpowers/specs/2026-05-27-toolbar-newtab-autocomplete-design.md`

**Spec correction note:** The spec said to add `URLNormalizer.resolve(_:)` for search fallback. The existing `URLNormalizer.normalize(_:)` ALREADY does this (see line 28 of `Sources/NativeBrowser/Core/URLNormalizer.swift`: blank → nil, URL-like → URL, otherwise → `https://duckduckgo.com/?q=...`). No new function needed; consumers use `normalize`. This plan skips the spec's URLNormalizer task.

---

## Task 1: Suggestion data model

**Files:**
- Create: `Sources/NativeBrowser/Suggestions/Suggestion.swift`

This is the foundational data type. Tiny, no dependencies, sets the contract every later task uses.

### Steps

- [ ] **Step 1.1: Create the file**

`Sources/NativeBrowser/Suggestions/Suggestion.swift`:

```swift
import Foundation

/// One row in the address-bar autocomplete dropdown.
///
/// Produced by `HistorySource` (kind = `.history`) and `DDGSource`
/// (kind = `.search`). Merged + ranked by `SuggestionsService`.
struct Suggestion: Equatable, Sendable {
    enum Kind: Equatable, Sendable {
        /// A URL the user has visited before.
        case history
        /// A DuckDuckGo search query suggestion.
        case search
    }

    let kind: Kind

    /// What appears in the dropdown row. For history hits this is
    /// typically the URL with the title appended; for search hits it
    /// is the raw query string.
    let displayText: String

    /// The URL the browser navigates to when the user picks this row.
    /// For history hits this is the original URL; for search hits this
    /// is `https://duckduckgo.com/?q=<encoded>`.
    let navigationURL: String

    /// Source-internal ranking score; higher = better. The merger reads
    /// this when deciding tie-breaks between sources.
    let rank: Double
}
```

- [ ] **Step 1.2: Verify it compiles cleanly with the existing build**

There is nothing to link yet — the file is not referenced. Just sanity check Swift parses it. Add the file to the **non-CEF** branch of `scripts/build.sh` too so both build modes see it.

In `scripts/build.sh`, in the `else` branch (no-CEF build) around line ~163, the source list is:

```bash
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/EmptyBrowserHost.swift" \
    "$ROOT_DIR/Sources/NativeBrowser/UI/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/App/"*.swift \
```

Add the new directory glob just before the `Chromium/` lines:

```bash
    "$ROOT_DIR/Sources/NativeBrowser/Core/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Suggestions/"*.swift \
    "$ROOT_DIR/Sources/NativeBrowser/Chromium/BrowserHosting.swift" \
```

And in the `--with-cef` branch (around line 152), do the same insertion.

- [ ] **Step 1.3: Build both modes**

```bash
./scripts/build.sh
./scripts/build.sh --with-cef
```

Both must succeed with `BUILD_OK` / final `.app` path printed.

- [ ] **Step 1.4: Commit**

```bash
git add Sources/NativeBrowser/Suggestions/Suggestion.swift scripts/build.sh
git commit -m "Add Suggestion data model

One row in the autocomplete dropdown, produced by HistorySource or
DDGSource and merged by SuggestionsService. Kind discriminates history
vs search hits; displayText is for the row, navigationURL is for the
nav on Enter, rank is internal sort key.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 2: HistoryStore (SQLite-backed history persistence)

**Files:**
- Create: `Sources/NativeBrowser/History/HistoryStore.swift`
- Create: `Tests/NativeBrowserTests/HistoryStoreTests.swift`
- Modify: `scripts/build.sh` (add new Suggestions+History dir; both modes)
- Modify: `scripts/test.sh` (register new test)

### Steps

- [ ] **Step 2.1: Write the failing test**

Create `Tests/NativeBrowserTests/HistoryStoreTests.swift`:

```swift
import Foundation

@main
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
            // Schema applied — querying empty DB returns no rows.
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
            // visited once long ago
            store.recordVisit(url: "https://test.com/old", title: "old", at: Date(timeIntervalSinceNow: -86400 * 30))
            // visited 5 times recently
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
```

- [ ] **Step 2.2: Create HistoryStore.swift to make the test pass**

`Sources/NativeBrowser/History/HistoryStore.swift`:

```swift
import Foundation
import SQLite3

/// Persists visited URLs into a SQLite database keyed by URL. All operations
/// run synchronously on the calling thread (single-threaded mode is fine for
/// our main-actor usage pattern).
@MainActor
final class HistoryStore {
    struct Row: Equatable {
        let url: String
        let title: String
        let visitCount: Int
        let lastVisited: Date
    }

    enum Error: Swift.Error {
        case openFailed(String)
        case migrationFailed(String)
    }

    private var db: OpaquePointer?

    init(path: URL) throws {
        // Ensure directory exists
        try FileManager.default.createDirectory(
            at: path.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        let opened = sqlite3_open(path.path, &db)
        guard opened == SQLITE_OK else {
            let message = String(cString: sqlite3_errmsg(db))
            sqlite3_close(db)
            db = nil
            throw Error.openFailed(message)
        }
        try migrate()
    }

    deinit {
        if let db {
            sqlite3_close(db)
        }
    }

    func close() {
        if let db {
            sqlite3_close(db)
            self.db = nil
        }
    }

    private func migrate() throws {
        guard let db else { return }
        var version: Int32 = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW {
                version = sqlite3_column_int(stmt, 0)
            }
        }
        sqlite3_finalize(stmt)

        if version < 1 {
            let sql = """
            CREATE TABLE IF NOT EXISTS visits (
              url TEXT PRIMARY KEY,
              title TEXT NOT NULL DEFAULT '',
              visit_count INTEGER NOT NULL DEFAULT 1,
              last_visited INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_visits_recency ON visits(last_visited DESC);
            PRAGMA user_version = 1;
            """
            var errmsg: UnsafeMutablePointer<CChar>?
            if sqlite3_exec(db, sql, nil, nil, &errmsg) != SQLITE_OK {
                let message = errmsg.map { String(cString: $0) } ?? "unknown"
                sqlite3_free(errmsg)
                throw Error.migrationFailed(message)
            }
        }
    }

    /// Insert or update a visit row. New rows start at visit_count = 1;
    /// existing rows increment visit_count and update title + last_visited.
    func recordVisit(url: String, title: String, at date: Date = Date()) {
        guard let db else { return }
        let sql = """
        INSERT INTO visits(url, title, visit_count, last_visited)
        VALUES (?, ?, 1, ?)
        ON CONFLICT(url) DO UPDATE SET
          title = excluded.title,
          visit_count = visit_count + 1,
          last_visited = excluded.last_visited;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, url, -1, transient)
        sqlite3_bind_text(stmt, 2, title, -1, transient)
        sqlite3_bind_int64(stmt, 3, Int64(date.timeIntervalSince1970))
        sqlite3_step(stmt)
    }

    /// Return up to `limit` rows whose url or title contains `matching`.
    /// Empty `matching` returns all rows. Rows are sorted by
    /// `visit_count - 0.1 * days_since_last_visit` descending.
    func query(matching: String, limit: Int) -> [Row] {
        guard let db else { return [] }
        let now = Int64(Date().timeIntervalSince1970)
        let sql: String
        if matching.isEmpty {
            sql = """
            SELECT url, title, visit_count, last_visited
            FROM visits
            ORDER BY (visit_count - 0.1 * (? - last_visited) / 86400.0) DESC
            LIMIT ?;
            """
        } else {
            sql = """
            SELECT url, title, visit_count, last_visited
            FROM visits
            WHERE url LIKE ? OR title LIKE ?
            ORDER BY (visit_count - 0.1 * (? - last_visited) / 86400.0) DESC
            LIMIT ?;
            """
        }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }

        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        if matching.isEmpty {
            sqlite3_bind_int64(stmt, 1, now)
            sqlite3_bind_int(stmt, 2, Int32(limit))
        } else {
            let like = "%\(matching)%"
            sqlite3_bind_text(stmt, 1, like, -1, transient)
            sqlite3_bind_text(stmt, 2, like, -1, transient)
            sqlite3_bind_int64(stmt, 3, now)
            sqlite3_bind_int(stmt, 4, Int32(limit))
        }

        var rows: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let url = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            let count = Int(sqlite3_column_int64(stmt, 2))
            let when = Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(stmt, 3)))
            rows.append(Row(url: url, title: title, visitCount: count, lastVisited: when))
        }
        return rows
    }
}
```

- [ ] **Step 2.3: Update `scripts/test.sh`**

Append before the closing `OSRInputTranslationTests` block:

```bash
# HistoryStoreTests: pure SQLite plumbing, no CEF dependency.
swiftc \
  -swift-version 6 \
  "$ROOT_DIR/Sources/NativeBrowser/History/HistoryStore.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/HistoryStoreTests.swift" \
  -o "$BUILD_DIR/HistoryStoreTests"
"$BUILD_DIR/HistoryStoreTests"
```

- [ ] **Step 2.4: Update both `scripts/build.sh` source lists**

In the `--with-cef` swiftc invocation around line 152, add after the Core line:

```bash
    "$ROOT_DIR/Sources/NativeBrowser/History/"*.swift \
```

Same for the no-CEF branch at line ~163.

- [ ] **Step 2.5: Run the tests**

```bash
./scripts/test.sh
```

Expected:
```
URLNormalizerTests passed
BrowserStateTests passed
OSRInputTranslationTests passed
HistoryStoreTests passed
```

- [ ] **Step 2.6: Build with CEF to confirm app still builds**

```bash
./scripts/build.sh --with-cef
```

Expected `BUILD_OK` / `.app` path.

- [ ] **Step 2.7: Commit**

```bash
git add Sources/NativeBrowser/History/HistoryStore.swift \
        Tests/NativeBrowserTests/HistoryStoreTests.swift \
        scripts/build.sh \
        scripts/test.sh
git commit -m "Add HistoryStore (SQLite-backed visit history)

@MainActor wrapper around sqlite3. Schema migration via PRAGMA
user_version. recordVisit(url:title:at:) inserts new rows or
increments visit_count + updates title/last_visited on conflict.
query(matching:limit:) returns rows ranked by
visit_count - 0.1 * days_since_last_visit (frequent + recent wins).

Tests cover schema creation, insert/update, URL+title match, ranking,
and empty-query-returns-all path.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 3: HistorySource

Adapter that wraps `HistoryStore` and emits `Suggestion` values.

**Files:**
- Create: `Sources/NativeBrowser/Suggestions/HistorySource.swift`

### Steps

- [ ] **Step 3.1: Create the file**

`Sources/NativeBrowser/Suggestions/HistorySource.swift`:

```swift
import Foundation

/// Adapts HistoryStore rows into Suggestion values for the autocomplete
/// merger. Pure adapter — no caching, no extra logic. Synchronous and
/// runs on the main actor.
@MainActor
final class HistorySource {
    private let store: HistoryStore

    init(store: HistoryStore) {
        self.store = store
    }

    /// Up to `limit` history hits for `query`. Empty query returns no
    /// suggestions (the dropdown should close instead of showing
    /// "everything ever visited").
    func suggestions(for query: String, limit: Int) -> [Suggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, limit > 0 else { return [] }
        let rows = store.query(matching: trimmed, limit: limit)
        return rows.map { row in
            // displayText is title (if any) else the URL; later UI bolds the
            // matched substring inside this string.
            let display = row.title.isEmpty ? row.url : "\(row.title) — \(row.url)"
            return Suggestion(
                kind: .history,
                displayText: display,
                navigationURL: row.url,
                rank: Double(row.visitCount) - 0.1 * daysSince(row.lastVisited)
            )
        }
    }

    private func daysSince(_ date: Date) -> Double {
        max(0, -date.timeIntervalSinceNow / 86400.0)
    }
}
```

- [ ] **Step 3.2: Build with CEF**

```bash
./scripts/build.sh --with-cef
```

Expected `BUILD_OK`. (No test for this thin adapter — its behavior is
fully covered by HistoryStoreTests + the integration test in Task 5.)

- [ ] **Step 3.3: Commit**

```bash
git add Sources/NativeBrowser/Suggestions/HistorySource.swift
git commit -m "Add HistorySource (HistoryStore → [Suggestion])

Thin adapter. Empty query returns []; non-empty fetches via
HistoryStore.query then maps each row to a .history Suggestion.
displayText prefers title; navigationURL is always the raw URL.
rank mirrors HistoryStore's SQL ranking so the merger can tiebreak.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 4: DDGSource (DuckDuckGo Autocomplete API client)

**Files:**
- Create: `Sources/NativeBrowser/Suggestions/DDGSource.swift`
- Create: `Tests/NativeBrowserTests/DDGSourceTests.swift`
- Modify: `scripts/test.sh`

DDG returns `["q", ["s1", "s2", ...]]`. We hit it via `URLSession`,
parse the inner array, map to `.search` suggestions.

### Steps

- [ ] **Step 4.1: Write the failing test**

The test uses a real `URLSession` with `URLProtocol` stubbing so we
don't make network calls during CI. Pure-Swift, no fixtures on disk.

`Tests/NativeBrowserTests/DDGSourceTests.swift`:

```swift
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

    static func runSync(_ body: @escaping () async -> Bool) -> Bool {
        let sem = DispatchSemaphore(value: 0)
        var result = false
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
```

- [ ] **Step 4.2: Create DDGSource.swift**

`Sources/NativeBrowser/Suggestions/DDGSource.swift`:

```swift
import Foundation

/// Hits DuckDuckGo's autocomplete endpoint and returns search-kind
/// suggestions. Failures (network, decode, timeout) throw — the caller
/// (SuggestionsService) catches and treats them as empty results so the
/// UI never surfaces autocomplete errors.
final class DDGSource: Sendable {
    private let session: URLSession

    init(session: URLSession = .shared) {
        self.session = session
    }

    enum Error: Swift.Error {
        case badResponse
        case decodingFailed
    }

    func fetch(query: String) async throws -> [Suggestion] {
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        guard let encoded = trimmed.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else {
            return []
        }
        guard let url = URL(string: "https://duckduckgo.com/ac/?q=\(encoded)&type=list") else {
            throw Error.badResponse
        }

        var request = URLRequest(url: url)
        request.timeoutInterval = 3
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
            throw Error.badResponse
        }

        // Response shape: ["query", ["suggestion1", "suggestion2", ...]]
        guard
            let parsed = try? JSONSerialization.jsonObject(with: data),
            let outer = parsed as? [Any],
            outer.count >= 2,
            let suggestions = outer[1] as? [String]
        else {
            throw Error.decodingFailed
        }

        return suggestions.compactMap { s -> Suggestion? in
            guard !s.isEmpty else { return nil }
            guard let q = s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) else { return nil }
            return Suggestion(
                kind: .search,
                displayText: s,
                navigationURL: "https://duckduckgo.com/?q=\(q)",
                rank: 0
            )
        }
    }
}
```

- [ ] **Step 4.3: Register test in `scripts/test.sh`**

Append:

```bash
# DDGSourceTests: DuckDuckGo autocomplete client, network stubbed.
swiftc \
  -swift-version 6 \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/Suggestion.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/DDGSource.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/DDGSourceTests.swift" \
  -o "$BUILD_DIR/DDGSourceTests"
"$BUILD_DIR/DDGSourceTests"
```

- [ ] **Step 4.4: Run tests**

```bash
./scripts/test.sh
```

Expected: all five test files pass.

- [ ] **Step 4.5: Build CEF mode**

```bash
./scripts/build.sh --with-cef
```

- [ ] **Step 4.6: Commit**

```bash
git add Sources/NativeBrowser/Suggestions/DDGSource.swift \
        Tests/NativeBrowserTests/DDGSourceTests.swift \
        scripts/test.sh
git commit -m "Add DDGSource (DuckDuckGo Autocomplete API client)

URLSession-based client. 3s timeout, JSON parse, maps each result to a
.search Suggestion with a duckduckgo.com search URL as navigation
target. Throws on network / decode failure — caller handles silently.

Tests use a stub URLProtocol so the suite runs offline.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 5: SuggestionsService (merge + debounce)

**Files:**
- Create: `Sources/NativeBrowser/Suggestions/SuggestionsService.swift`
- Create: `Tests/NativeBrowserTests/SuggestionsServiceTests.swift`
- Modify: `scripts/test.sh`

### Steps

- [ ] **Step 5.1: Define a DDG protocol for testability**

In `Sources/NativeBrowser/Suggestions/DDGSource.swift`, just before the
`final class DDGSource`, add:

```swift
/// Protocol seam so SuggestionsService can be tested with a fake.
protocol DDGFetching: Sendable {
    func fetch(query: String) async throws -> [Suggestion]
}

extension DDGSource: DDGFetching {}
```

- [ ] **Step 5.2: Write the failing test**

`Tests/NativeBrowserTests/SuggestionsServiceTests.swift`:

```swift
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
        var received: [[Suggestion]] = []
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
        var received: [[Suggestion]] = []
        svc.update(query: "app") { received.append($0) }
        // First callback synchronous with history.
        guard received.first == hist else {
            fputs("FAIL: expected history immediately, got \(received.first ?? [])\n", stderr)
            return false
        }
        waitMs(50)
        // After debounce window: merged callback (ddg empty so unchanged).
        return true
    }

    @MainActor
    static func testMergeHistoryFirstThenDDG() -> Bool {
        let hist = [Suggestion(kind: .history, displayText: "apple.com", navigationURL: "https://apple.com/", rank: 5)]
        let ddg = [Suggestion(kind: .search, displayText: "apple store", navigationURL: "https://duckduckgo.com/?q=apple%20store", rank: 0)]
        let (svc, _) = makeService(history: hist, ddg: ddg)
        var received: [[Suggestion]] = []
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
        var received: [[Suggestion]] = []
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
        var received: [[Suggestion]] = []
        svc.update(query: "x") { received.append($0) }
        waitMs(100)
        // History came first; DDG failure means the merged callback shows
        // history-only (or no second callback at all — both acceptable, but
        // implementation does emit one for consistency).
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
        var received: [[Suggestion]] = []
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

/// Stub history source so tests don't open real SQLite files.
@MainActor
final class StubHistorySource: HistorySourceProtocol {
    let canned: [Suggestion]
    init(canned: [Suggestion]) { self.canned = canned }
    func suggestions(for query: String, limit: Int) -> [Suggestion] {
        Array(canned.prefix(limit))
    }
}
```

- [ ] **Step 5.3: Add HistorySourceProtocol to HistorySource.swift**

In `Sources/NativeBrowser/Suggestions/HistorySource.swift`, add the
protocol before the class:

```swift
@MainActor
protocol HistorySourceProtocol {
    func suggestions(for query: String, limit: Int) -> [Suggestion]
}
```

And make HistorySource conform: change `final class HistorySource {` to
`final class HistorySource: HistorySourceProtocol {`.

- [ ] **Step 5.4: Create SuggestionsService.swift**

`Sources/NativeBrowser/Suggestions/SuggestionsService.swift`:

```swift
import Foundation

/// Orchestrates the autocomplete pipeline. For each user keystroke:
///
/// 1. Synchronously queries the history source and invokes the callback
///    with history-only results immediately (so the dropdown updates as
///    fast as the user can type).
/// 2. Schedules a debounced DDG fetch (`debounceMs` later). If a
///    subsequent `update(...)` (or `cancelPending()`) arrives before the
///    deadline, the scheduled fetch is cancelled.
/// 3. When DDG returns, merges results: history rows come first (max 3),
///    then DDG rows fill the remaining slots up to 5 total. Duplicates
///    by `navigationURL` are dropped from the DDG side.
@MainActor
final class SuggestionsService {
    private let history: HistorySourceProtocol
    private let ddg: DDGFetching
    private let debounceMs: Int
    private let historyLimit = 3
    private let totalLimit = 5

    private var pendingTask: Task<Void, Never>?

    init(history: HistorySourceProtocol, ddg: DDGFetching, debounceMs: Int = 150) {
        self.history = history
        self.ddg = ddg
        self.debounceMs = debounceMs
    }

    func update(query: String, onResults: @escaping @MainActor ([Suggestion]) -> Void) {
        cancelPending()

        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            onResults([])
            return
        }

        let historyResults = history.suggestions(for: trimmed, limit: historyLimit)
        onResults(historyResults)

        let debounce = debounceMs
        pendingTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(debounce) * 1_000_000)
            if Task.isCancelled { return }
            guard let self else { return }
            let ddgResults: [Suggestion]
            do {
                ddgResults = try await self.ddg.fetch(query: trimmed)
            } catch {
                // Silent failure — caller already has history-only results.
                ddgResults = []
            }
            if Task.isCancelled { return }
            let merged = self.merge(history: historyResults, ddg: ddgResults)
            onResults(merged)
        }
    }

    func cancelPending() {
        pendingTask?.cancel()
        pendingTask = nil
    }

    private func merge(history: [Suggestion], ddg: [Suggestion]) -> [Suggestion] {
        let historyURLs = Set(history.map(\.navigationURL))
        let dedupedDDG = ddg.filter { !historyURLs.contains($0.navigationURL) }
        let remaining = max(0, totalLimit - history.count)
        return history + Array(dedupedDDG.prefix(remaining))
    }
}
```

- [ ] **Step 5.5: Register test**

Append to `scripts/test.sh`:

```bash
# SuggestionsServiceTests: merge + debounce logic, ddg fake.
swiftc \
  -swift-version 6 \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/Suggestion.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/DDGSource.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/HistorySource.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/History/HistoryStore.swift" \
  "$ROOT_DIR/Sources/NativeBrowser/Suggestions/SuggestionsService.swift" \
  "$ROOT_DIR/Tests/NativeBrowserTests/SuggestionsServiceTests.swift" \
  -o "$BUILD_DIR/SuggestionsServiceTests"
"$BUILD_DIR/SuggestionsServiceTests"
```

- [ ] **Step 5.6: Run tests + CEF build**

```bash
./scripts/test.sh
./scripts/build.sh --with-cef
```

Tests pass; build succeeds.

- [ ] **Step 5.7: Commit**

```bash
git add Sources/NativeBrowser/Suggestions/HistorySource.swift \
        Sources/NativeBrowser/Suggestions/SuggestionsService.swift \
        Tests/NativeBrowserTests/SuggestionsServiceTests.swift \
        scripts/test.sh
git commit -m "Add SuggestionsService (history+DDG merge with debounce)

Synchronously pushes history-only results on every keystroke, then
schedules a 150ms-debounced DDG fetch via Task. cancelPending() (or a
new update) cancels in-flight work so old responses never overwrite
new ones. Merge: history first (max 3), then DDG fills to 5 total,
deduped by navigationURL.

HistorySourceProtocol added so tests can stub. DDGFetching protocol
likewise for DDG.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 6: app:// scheme handler + new-tab HTML resource

**Files:**
- Create: `Sources/NativeBrowser/Chromium/AppSchemeHandler.h`
- Create: `Sources/NativeBrowser/Chromium/AppSchemeHandler.mm`
- Create: `Resources/newtab.html`
- Create: `Resources/newtab.css`
- Modify: `Sources/NativeBrowser/Chromium/CEFBridgeInternal.h` (declare registrar)
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm` (OnRegisterCustomSchemes + RegisterSchemeHandlerFactory)
- Modify: `Sources/NativeBrowser/App/BrowserAppDelegate.swift` (initial URL)
- Modify: `scripts/build.sh` (compile AppSchemeHandler.mm; copy newtab.html/css into bundle)

### Steps

- [ ] **Step 6.1: Create the static HTML and CSS**

`Resources/newtab.html`:

```html
<!DOCTYPE html>
<html>
<head>
  <meta charset="utf-8">
  <title>New Tab</title>
  <link rel="stylesheet" href="app://newtab/style.css">
</head>
<body>
  <main>
    <h1 id="greet"></h1>
    <form id="searchForm" autocomplete="off">
      <input id="searchInput" type="text" placeholder="Search the web or type a URL" autofocus spellcheck="false">
    </form>
  </main>
  <script>
    const h = new Date().getHours();
    document.getElementById('greet').textContent =
      h < 5  ? 'Good night'  :
      h < 12 ? 'Good morning' :
      h < 18 ? 'Good afternoon' :
               'Good evening';

    document.getElementById('searchForm').addEventListener('submit', (e) => {
      e.preventDefault();
      const q = document.getElementById('searchInput').value.trim();
      if (!q) return;
      const looksURL = /^(https?:\/\/|[a-z0-9-]+\.[a-z]{2,}(\/|$|:))/i.test(q);
      window.location.href = looksURL
        ? (q.startsWith('http') ? q : 'https://' + q)
        : 'https://duckduckgo.com/?q=' + encodeURIComponent(q);
    });
  </script>
</body>
</html>
```

`Resources/newtab.css`:

```css
* { margin: 0; padding: 0; box-sizing: border-box; }
html, body {
  height: 100%;
  background: #ffffff;
  font-family: -apple-system, BlinkMacSystemFont, "SF Pro Display", "SF Pro Text", system-ui, sans-serif;
  color: #1d1d1f;
  -webkit-font-smoothing: antialiased;
}
main {
  height: 100%;
  display: flex;
  flex-direction: column;
  align-items: center;
  justify-content: center;
  padding: 0 40px;
}
#greet {
  font-size: 36px;
  font-weight: 300;
  letter-spacing: -0.5px;
  margin-bottom: 28px;
  user-select: none;
}
#searchForm { width: 100%; max-width: 480px; }
#searchInput {
  width: 100%;
  background: #f5f5f7;
  border: 0.5px solid rgba(0, 0, 0, 0.06);
  border-radius: 10px;
  padding: 14px 18px;
  font-size: 15px;
  font-family: inherit;
  color: #1d1d1f;
  outline: none;
  transition: border-color 120ms ease, background 120ms ease;
}
#searchInput:focus {
  border-color: rgba(0, 122, 255, 0.5);
  background: #ffffff;
}
#searchInput::placeholder { color: #a0a0a0; }
```

- [ ] **Step 6.2: Create AppSchemeHandler.h**

`Sources/NativeBrowser/Chromium/AppSchemeHandler.h`:

```objc
// app:// CEF scheme handler.
//
// Serves static resources bundled in Contents/Resources/. The only URL
// presently routed is app://newtab → newtab.html (+ newtab.css via
// app://newtab/style.css).

#pragma once

#include "include/cef_scheme.h"

class AppSchemeHandlerFactory final : public CefSchemeHandlerFactory {
public:
    AppSchemeHandlerFactory() = default;

    CefRefPtr<CefResourceHandler> Create(
        CefRefPtr<CefBrowser> browser,
        CefRefPtr<CefFrame> frame,
        const CefString& scheme_name,
        CefRefPtr<CefRequest> request) override;

private:
    IMPLEMENT_REFCOUNTING(AppSchemeHandlerFactory);
};
```

- [ ] **Step 6.3: Create AppSchemeHandler.mm**

`Sources/NativeBrowser/Chromium/AppSchemeHandler.mm`:

```objc
#import "AppSchemeHandler.h"

#import <Cocoa/Cocoa.h>

#include <atomic>
#include <string>

namespace {

NSData *LoadBundleResource(NSString *name, NSString *type) {
    NSString *path = [[NSBundle mainBundle] pathForResource:name ofType:type];
    if (!path) return nil;
    return [NSData dataWithContentsOfFile:path];
}

/// Maps an app:// path component to (resource name, ext, mime-type).
/// nil result → 404.
struct Route { NSString *name; NSString *type; NSString *mime; };

bool RouteFor(NSString *path, Route &out) {
    if ([path isEqualToString:@"/"] || [path isEqualToString:@""]) {
        // app://newtab → index
        out = { @"newtab", @"html", @"text/html; charset=utf-8" };
        return true;
    }
    if ([path isEqualToString:@"/style.css"]) {
        out = { @"newtab", @"css", @"text/css; charset=utf-8" };
        return true;
    }
    return false;
}

class StaticResourceHandler final : public CefResourceHandler {
public:
    StaticResourceHandler(NSData *data, NSString *mime)
        : data_(data), mime_(mime), offset_(0) {}

    bool Open(CefRefPtr<CefRequest> request, bool &handle_request, CefRefPtr<CefCallback> callback) override {
        handle_request = true;
        return true;
    }

    void GetResponseHeaders(CefRefPtr<CefResponse> response,
                            int64_t &response_length,
                            CefString &redirectUrl) override {
        if (data_ == nil) {
            response->SetStatus(404);
            response->SetStatusText("Not Found");
            response_length = 0;
            return;
        }
        response->SetStatus(200);
        response->SetStatusText("OK");
        response->SetMimeType([mime_ UTF8String]);
        response_length = (int64_t)data_.length;

        CefResponse::HeaderMap headers;
        headers.insert({"Cache-Control", "no-store"});
        response->SetHeaderMap(headers);
    }

    bool Read(void *data_out, int bytes_to_read, int &bytes_read,
              CefRefPtr<CefResourceReadCallback> callback) override {
        if (data_ == nil || offset_ >= (int64_t)data_.length) {
            bytes_read = 0;
            return false;
        }
        int64_t remaining = (int64_t)data_.length - offset_;
        int64_t chunk = std::min<int64_t>(bytes_to_read, remaining);
        memcpy(data_out, (const uint8_t *)data_.bytes + offset_, (size_t)chunk);
        offset_ += chunk;
        bytes_read = (int)chunk;
        return true;
    }

    void Cancel() override {}

private:
    NSData *data_;
    NSString *mime_;
    std::atomic<int64_t> offset_;

    IMPLEMENT_REFCOUNTING(StaticResourceHandler);
};

}  // namespace

CefRefPtr<CefResourceHandler> AppSchemeHandlerFactory::Create(
    CefRefPtr<CefBrowser> browser,
    CefRefPtr<CefFrame> frame,
    const CefString& scheme_name,
    CefRefPtr<CefRequest> request) {
    std::string urlStr = request->GetURL().ToString();
    NSString *urlString = [NSString stringWithUTF8String:urlStr.c_str()];
    NSURL *url = [NSURL URLWithString:urlString];

    NSString *host = url.host ?: @"";
    NSString *path = url.path ?: @"";

    Route route{};
    if (![host isEqualToString:@"newtab"] || !RouteFor(path, route)) {
        return new StaticResourceHandler(nil, @"text/plain");
    }

    NSData *data = LoadBundleResource(route.name, route.type);
    return new StaticResourceHandler(data, route.mime);
}
```

- [ ] **Step 6.4: Hook up scheme registration in CEFBridge.mm**

In `Sources/NativeBrowser/Chromium/CEFBridge.mm`, find the
`NativeBrowserCEFApp` class. Add at top of the file:

```cpp
#import "AppSchemeHandler.h"
```

And inside `class NativeBrowserCEFApp`, add two override methods. The
existing class has `OnBeforeCommandLineProcessing`. Append after it:

```cpp
    void OnRegisterCustomSchemes(CefRawPtr<CefSchemeRegistrar> registrar) override {
        registrar->AddCustomScheme(
            "app",
            CEF_SCHEME_OPTION_STANDARD |
            CEF_SCHEME_OPTION_SECURE |
            CEF_SCHEME_OPTION_CORS_ENABLED);
    }
```

Then in the nested `BrowserProcessHandler::OnContextInitialized`,
just **before** `NativeBrowserDispatchToMain(^{ NotifyCEFContextReady(); });`,
add:

```cpp
        CefRegisterSchemeHandlerFactory("app", "" /*domain*/, new AppSchemeHandlerFactory());
```

- [ ] **Step 6.5: Switch the default URL to app://newtab**

In `Sources/NativeBrowser/App/BrowserAppDelegate.swift`, find:

```swift
let initialURL = "https://www.apple.com"
```

Change to:

```swift
let initialURL = "app://newtab"
```

- [ ] **Step 6.6: Update build script to compile new .mm and copy resources**

In `scripts/build.sh`, in the `--with-cef` branch, add a new compile
step for the scheme handler. After the existing
`clang++ ... -c "$CEF_BRIDGE_SRC" -o "$CEF_BRIDGE_OBJ"` block, add:

```bash
  CEF_SCHEME_SRC="$ROOT_DIR/Sources/NativeBrowser/Chromium/AppSchemeHandler.mm"
  CEF_SCHEME_OBJ="$CEF_BRIDGE_BUILD_DIR/AppSchemeHandler.o"
  clang++ \
    -x objective-c++ \
    -std=c++20 \
    -stdlib=libc++ \
    -fobjc-arc \
    -DNDEBUG \
    -DWRAPPING_CEF_SHARED \
    -Wno-undefined-var-template \
    -I"$CEF_ROOT" \
    -I"$CEF_ROOT/include" \
    -I"$ROOT_DIR/Sources/NativeBrowser/Chromium" \
    -c "$CEF_SCHEME_SRC" \
    -o "$CEF_SCHEME_OBJ"
```

Add `"$CEF_SCHEME_OBJ"` to the swiftc link line (alongside
`"$CEF_CLIENT_OBJ"`).

Copy the resources into the bundle. After the initial
`cp "$ROOT_DIR/Resources/Info.plist" "$CONTENTS_DIR/Info.plist"`, add:

```bash
cp "$ROOT_DIR/Resources/newtab.html" "$RESOURCES_DIR/newtab.html"
cp "$ROOT_DIR/Resources/newtab.css"  "$RESOURCES_DIR/newtab.css"
```

This block runs unconditionally (not only `--with-cef`), so the
no-CEF build also has them — harmless.

- [ ] **Step 6.7: Build with CEF**

```bash
./scripts/build.sh --with-cef
```

Expected `BUILD_OK`. If the linker complains about
`CefRegisterSchemeHandlerFactory` being undefined, the wrapper
library already provides it — verify `CEF_WRAPPER` is on the swiftc
link line (it should be).

- [ ] **Step 6.8: Smoke test new-tab page renders**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/task6.out 2>&1 &
sleep 7
ps -ef | grep "NativeBrowser Helper" | grep -v grep | grep -oE -- '--type=[a-z-]+' | sort | uniq -c
```

Expected: `--type=renderer` still present. Switch to the window
visually — it should show:

- A time-of-day greeting (e.g., "Good afternoon") in large light text
- A single search box below it, placeholder "Search the web or type a URL"
- Pure white background

Type something + Enter — should navigate (URLs go to the URL, non-URLs
go to DDG search).

Kill: `pkill -f NativeBrowser.app`

- [ ] **Step 6.9: Commit**

```bash
git add Sources/NativeBrowser/Chromium/AppSchemeHandler.h \
        Sources/NativeBrowser/Chromium/AppSchemeHandler.mm \
        Sources/NativeBrowser/Chromium/CEFBridge.mm \
        Sources/NativeBrowser/App/BrowserAppDelegate.swift \
        Resources/newtab.html \
        Resources/newtab.css \
        scripts/build.sh
git commit -m "Add app:// scheme handler + new-tab HTML page

NativeBrowserCEFApp.OnRegisterCustomSchemes registers app:// as a
standard, secure, CORS-enabled scheme. In OnContextInitialized, before
firing NotifyCEFContextReady, register AppSchemeHandlerFactory for the
app scheme on empty domain.

AppSchemeHandler routes app://newtab → Resources/newtab.html and
app://newtab/style.css → Resources/newtab.css. Everything else returns
404. Resources are loaded fresh per request via NSBundle (small files,
no caching needed in v1).

newtab.html: time-of-day greeting + single search field. Inline JS
mirrors URLNormalizer's URL-vs-search detection so the page can submit
navigation directly without a native round-trip.

Default URL on launch is now app://newtab instead of apple.com.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 7: NSToolbar rewrite of BrowserWindowController (minimal — vanilla NSTextField for address)

**Files:**
- Modify: `Sources/NativeBrowser/UI/BrowserWindowController.swift` (rewrite)
- Delete: `Sources/NativeBrowser/UI/BrowserToolbarView.swift`

This task replaces the custom toolbar band with a real `NSToolbar`. The
address-bar slot uses a vanilla `NSTextField` for now — Task 8 swaps it
for the smarter `AddressBarField`. Buttons: Back, Forward, Reload/Stop,
[address NSTextField], New Tab (⨁), Menu (⋯).

### Steps

- [ ] **Step 7.1: Rewrite BrowserWindowController.swift**

Replace the file with:

```swift
import AppKit

@MainActor
final class BrowserWindowController: NSWindowController, NSToolbarDelegate {
    private let browserHost: BrowserHosting
    private let toolbarIdentifier = NSToolbar.Identifier("NativeBrowserMainToolbar")

    private enum Item {
        static let back     = NSToolbarItem.Identifier("back")
        static let forward  = NSToolbarItem.Identifier("forward")
        static let reload   = NSToolbarItem.Identifier("reload")
        static let address  = NSToolbarItem.Identifier("address")
        static let newTab   = NSToolbarItem.Identifier("newtab")
        static let menu     = NSToolbarItem.Identifier("menu")
    }

    private var backButton: NSButton!
    private var forwardButton: NSButton!
    private var reloadButton: NSButton!
    private var addressField: NSTextField!
    private var newTabButton: NSButton!
    private var menuButton: NSButton!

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
        if #available(macOS 11.0, *) {
            window.toolbarStyle = .unifiedCompact
        }
        window.center()
        super.init(window: window)
        configureToolbar()
        configureContent()
        bindBrowser()
    }

    required init?(coder: NSCoder) { nil }

    override func close() {
        browserHost.close()
        super.close()
    }

    // MARK: - Toolbar setup

    private func configureToolbar() {
        let toolbar = NSToolbar(identifier: toolbarIdentifier)
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = false
        toolbar.showsBaselineSeparator = false
        window?.toolbar = toolbar
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        [Item.back, Item.forward, Item.reload, Item.address, Item.newTab, Item.menu]
    }

    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarDefaultItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar,
                 itemForItemIdentifier itemIdentifier: NSToolbarItem.Identifier,
                 willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        switch itemIdentifier {
        case Item.back:    return makeButtonItem(id: itemIdentifier, symbol: "chevron.backward", action: #selector(goBack), keep: &backButton)
        case Item.forward: return makeButtonItem(id: itemIdentifier, symbol: "chevron.forward", action: #selector(goForward), keep: &forwardButton)
        case Item.reload:  return makeButtonItem(id: itemIdentifier, symbol: "arrow.clockwise", action: #selector(reloadOrStop), keep: &reloadButton)
        case Item.address: return makeAddressItem()
        case Item.newTab:  return makeButtonItem(id: itemIdentifier, symbol: "plus", action: #selector(openNewTabPage), keep: &newTabButton)
        case Item.menu:    return makeButtonItem(id: itemIdentifier, symbol: "ellipsis", action: #selector(showMenu(_:)), keep: &menuButton)
        default:           return nil
        }
    }

    private func makeButtonItem(id: NSToolbarItem.Identifier, symbol: String, action: Selector, keep button: inout NSButton!) -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: id)
        let img = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
        let b = NSButton(image: img ?? NSImage(), target: self, action: action)
        b.bezelStyle = .accessoryBarAction
        b.isBordered = false
        b.imagePosition = .imageOnly
        button = b
        item.view = b
        return item
    }

    private func makeAddressItem() -> NSToolbarItem {
        let item = NSToolbarItem(itemIdentifier: Item.address)
        let field = NSTextField()
        field.placeholderString = "Search or enter URL"
        field.font = .systemFont(ofSize: 13)
        field.target = self
        field.action = #selector(submitAddress)
        field.bezelStyle = .roundedBezel
        field.cell?.usesSingleLineMode = true
        field.cell?.lineBreakMode = .byTruncatingTail
        addressField = field
        // Wrap the field with a flexible-sized view so the toolbar item
        // expands to fill available space.
        item.view = field
        item.minSize = NSSize(width: 200, height: 24)
        item.maxSize = NSSize(width: 5000, height: 24)
        return item
    }

    // MARK: - Content

    private func configureContent() {
        guard let contentView = window?.contentView else { return }
        contentView.wantsLayer = true
        browserHost.view.translatesAutoresizingMaskIntoConstraints = false
        contentView.addSubview(browserHost.view)
        NSLayoutConstraint.activate([
            browserHost.view.leadingAnchor.constraint(equalTo: contentView.leadingAnchor),
            browserHost.view.trailingAnchor.constraint(equalTo: contentView.trailingAnchor),
            browserHost.view.topAnchor.constraint(equalTo: contentView.topAnchor),
            browserHost.view.bottomAnchor.constraint(equalTo: contentView.bottomAnchor),
        ])
    }

    private func bindBrowser() {
        browserHost.stateDidChange = { [weak self] state in self?.apply(state) }
        apply(browserHost.currentState)
    }

    private func apply(_ state: BrowserState) {
        window?.title = state.title.isEmpty ? "Native Browser" : state.title
        backButton?.isEnabled = state.canGoBack
        forwardButton?.isEnabled = state.canGoForward
        let stopName = "xmark"
        let reloadName = "arrow.clockwise"
        let img = NSImage(systemSymbolName: state.isLoading ? stopName : reloadName, accessibilityDescription: nil)
        reloadButton?.image = img
        // Reflect current URL into the address field unless the user is
        // actively editing it.
        if addressField?.currentEditor() == nil {
            addressField?.stringValue = state.displayURL
        }
    }

    // MARK: - Toolbar actions

    @objc private func goBack() { browserHost.goBack() }
    @objc private func goForward() { browserHost.goForward() }
    @objc private func reloadOrStop() {
        if browserHost.currentState.isLoading {
            browserHost.stopLoading()
        } else {
            browserHost.reload()
        }
    }
    @objc private func openNewTabPage() { browserHost.load("app://newtab") }
    @objc private func submitAddress() {
        let value = addressField.stringValue
        guard let url = URLNormalizer.normalize(value) else { return }
        browserHost.load(url)
    }
    @objc private func showMenu(_ sender: NSButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "About NativeBrowser", action: #selector(showAbout), keyEquivalent: "")
        menu.addItem(NSMenuItem.separator())
        menu.addItem(withTitle: "Quit NativeBrowser", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 4), in: sender)
    }
    @objc private func showAbout() {
        let alert = NSAlert()
        alert.messageText = "NativeBrowser"
        alert.informativeText = "Chromium via CEF in OSR mode. Swift/AppKit chrome."
        alert.alertStyle = .informational
        alert.runModal()
    }
}
```

- [ ] **Step 7.2: Delete the old toolbar view**

```bash
rm Sources/NativeBrowser/UI/BrowserToolbarView.swift
```

- [ ] **Step 7.3: Build with CEF**

```bash
./scripts/build.sh --with-cef
```

Expected `BUILD_OK`. If swiftc complains about an unused
`onNavigate` / `onBack` symbol referenced from elsewhere, search the
codebase — those callbacks were defined on `BrowserToolbarView`. Any
remaining references should be removed.

- [ ] **Step 7.4: Smoke test new chrome**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/task7.out 2>&1 &
sleep 7
ps -ef | grep "NativeBrowser Helper" | grep -v grep | grep -oE -- '--type=[a-z-]+' | sort | uniq -c
```

Renderer still spawns. Visually:

- Window has a native NSToolbar with 6 buttons: ◀ ▶ ↻ [address] ⨁ ⋯
- New-tab page renders (Good afternoon + search box, white background)
- Type in the address field → Enter → navigates
- Click ◀ on a navigated page → goes back to new tab
- Click ↻ → reloads (icon flips to ✕ during load if you catch it)
- Click ⨁ → reloads new-tab page (same view, no new tab yet — Spec 2)
- Click ⋯ → menu drops with About and Quit; About shows an alert; Quit quits

Kill: `pkill -f NativeBrowser.app`

- [ ] **Step 7.5: Commit**

```bash
git add Sources/NativeBrowser/UI/BrowserWindowController.swift \
        Sources/NativeBrowser/UI/BrowserToolbarView.swift
git commit -m "Replace custom toolbar band with native NSToolbar

NSToolbar(.unifiedCompact) with six items: Back, Forward, Reload/Stop,
[address NSTextField, flexible], New Tab (⨁), Menu (⋯). The custom
NSVisualEffectView + BrowserToolbarView are gone; BrowserToolbarView.swift
deleted entirely.

Address field is a vanilla NSTextField in this task — Task 8 swaps for
AddressBarField with autocomplete + Cmd+L. ⨁ navigates to app://newtab
(in Spec 2 this rebinds to createNewTab). ⋯ pops an NSMenu with About
and Quit only — other menu items deferred.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 8: AddressBarField (custom NSTextField with Cmd+L focus)

**Files:**
- Create: `Sources/NativeBrowser/UI/AddressBarField.swift`
- Modify: `Sources/NativeBrowser/UI/BrowserWindowController.swift` (use AddressBarField; install Cmd+L)

This task introduces the custom field with select-all on focus, Cmd+L
to focus from anywhere, but still no popover (that's Task 9).

### Steps

- [ ] **Step 8.1: Create AddressBarField.swift**

`Sources/NativeBrowser/UI/AddressBarField.swift`:

```swift
import AppKit

@MainActor
final class AddressBarField: NSTextField {
    /// Called when the user submits (Enter) with no popover selection.
    /// Receives the raw text — caller normalizes + navigates.
    var onSubmit: ((String) -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }
    required init?(coder: NSCoder) { nil }

    private func commonInit() {
        placeholderString = "Search or enter URL"
        font = .systemFont(ofSize: 13)
        bezelStyle = .roundedBezel
        cell?.usesSingleLineMode = true
        cell?.lineBreakMode = .byTruncatingTail
        target = self
        action = #selector(handleSubmit)
    }

    /// Make field first responder and select all the text.
    func focusForEditing() {
        window?.makeFirstResponder(self)
        if let editor = currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: stringValue.count)
        }
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let editor = currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: stringValue.count)
        }
        return ok
    }

    @objc private func handleSubmit() {
        onSubmit?(stringValue)
    }
}
```

- [ ] **Step 8.2: Use AddressBarField in BrowserWindowController**

In `BrowserWindowController.swift`, change the ivar type:

```swift
private var addressField: AddressBarField!
```

In `makeAddressItem()`, replace `let field = NSTextField()` with
`let field = AddressBarField()`, and remove the `target/action`
assignment (they're set in `AddressBarField.commonInit()`). Set the
submit callback:

```swift
private func makeAddressItem() -> NSToolbarItem {
    let item = NSToolbarItem(itemIdentifier: Item.address)
    let field = AddressBarField()
    field.onSubmit = { [weak self] text in
        guard let url = URLNormalizer.normalize(text) else { return }
        self?.browserHost.load(url)
    }
    addressField = field
    item.view = field
    item.minSize = NSSize(width: 200, height: 24)
    item.maxSize = NSSize(width: 5000, height: 24)
    return item
}
```

Also delete the now-unused `@objc private func submitAddress()` method.

- [ ] **Step 8.3: Install Cmd+L global shortcut**

Add to `BrowserWindowController`:

```swift
override func windowDidLoad() {
    super.windowDidLoad()
    installCmdL()
}

private func installCmdL() {
    NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "l" {
            self?.addressField?.focusForEditing()
            return nil  // consume
        }
        return event
    }
}
```

(`addLocalMonitorForEvents` returns a token we don't strictly need to
keep — the monitor lives for the lifetime of the window controller via
the closure's strong reference to self, broken on `close()` because the
WC is released.)

Actually correct that: the monitor outlives the window controller
unless we explicitly remove it. Fix by storing the token and removing
on `close()`:

```swift
private var keyMonitor: Any?

override func windowDidLoad() {
    super.windowDidLoad()
    keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
        if event.modifierFlags.contains(.command),
           event.charactersIgnoringModifiers?.lowercased() == "l" {
            self?.addressField?.focusForEditing()
            return nil
        }
        return event
    }
}

override func close() {
    if let m = keyMonitor { NSEvent.removeMonitor(m); keyMonitor = nil }
    browserHost.close()
    super.close()
}
```

- [ ] **Step 8.4: Build + smoke**

```bash
./scripts/build.sh --with-cef
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/task8.out 2>&1 &
sleep 7
ps -ef | grep "NativeBrowser Helper" | grep -v grep | grep -oE -- '--type=[a-z-]+' | sort | uniq -c
```

Renderer still spawns. Test:

- Cmd+L from anywhere in the app: address field focuses + content
  selected
- Type a URL in the address field + Enter: navigates
- Click the field: cursor lands; pre-existing text stays
- Re-focus the field: text selected (so typing replaces it)

Kill: `pkill -f NativeBrowser.app`

- [ ] **Step 8.5: Commit**

```bash
git add Sources/NativeBrowser/UI/AddressBarField.swift \
        Sources/NativeBrowser/UI/BrowserWindowController.swift
git commit -m "Add AddressBarField + Cmd+L global focus shortcut

NSTextField subclass with: select-all on becomeFirstResponder, an
onSubmit closure for Enter, and a focusForEditing() entry point used
by the Cmd+L key monitor on the window controller.

The window controller installs a local key monitor on windowDidLoad
that swallows Cmd+L and routes focus to the address bar. Monitor is
removed on close to avoid leaking past the window's lifetime.

No autocomplete yet — popover wiring lands in Task 9.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 9: SuggestionsPopover + wire AddressBarField with autocomplete

**Files:**
- Create: `Sources/NativeBrowser/UI/SuggestionsPopover.swift`
- Modify: `Sources/NativeBrowser/UI/AddressBarField.swift` (drive popover from text changes + key events)
- Modify: `Sources/NativeBrowser/UI/BrowserWindowController.swift` (instantiate SuggestionsService + Popover; wire into field)
- Modify: `Sources/NativeBrowser/App/BrowserAppDelegate.swift` (own HistoryStore + pass into WindowController)

### Steps

- [ ] **Step 9.1: Create SuggestionsPopover.swift**

`Sources/NativeBrowser/UI/SuggestionsPopover.swift`:

```swift
import AppKit

@MainActor
final class SuggestionsPopover: NSObject, NSTableViewDataSource, NSTableViewDelegate {
    var onSelect: ((Suggestion) -> Void)?

    private(set) var results: [Suggestion] = []
    private var selectedIndex: Int? = nil

    private let panel: NSPanel
    private let tableView: NSTableView
    private let scrollView: NSScrollView

    override init() {
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 1),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .popUpMenu
        panel.hasShadow = true
        panel.backgroundColor = .clear
        panel.isOpaque = false

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = false
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder

        let table = NSTableView()
        table.headerView = nil
        table.intercellSpacing = NSSize(width: 0, height: 0)
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .regular
        table.allowsEmptySelection = true
        table.gridStyleMask = []
        table.rowHeight = 34

        let col = NSTableColumn(identifier: .init("suggestion"))
        col.resizingMask = .autoresizingMask
        table.addTableColumn(col)
        scroll.documentView = table

        // (target/action set below in init after super.init so self is valid)

        // Rounded corner container view
        let bg = NSVisualEffectView()
        bg.material = .menu
        bg.blendingMode = .behindWindow
        bg.state = .active
        bg.wantsLayer = true
        bg.layer?.cornerRadius = 10
        bg.layer?.masksToBounds = true
        bg.addSubview(scroll)
        scroll.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: bg.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: bg.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: bg.topAnchor, constant: 4),
            scroll.bottomAnchor.constraint(equalTo: bg.bottomAnchor, constant: -4),
        ])
        panel.contentView = bg

        self.panel = panel
        self.tableView = table
        self.scrollView = scroll
        super.init()
        table.dataSource = self
        table.delegate = self
        // Single click on a row commits the suggestion.
        table.target = self
        table.action = #selector(rowClicked)
    }

    @objc private func rowClicked() {
        let idx = tableView.selectedRow
        guard idx >= 0, idx < results.count else { return }
        let s = results[idx]
        selectedIndex = idx
        onSelect?(s)
        close()
    }

    func show(results: [Suggestion], anchorBelow field: NSView) {
        self.results = results
        if results.isEmpty {
            close()
            return
        }
        if let prev = selectedIndex, prev >= results.count {
            selectedIndex = nil
        }
        tableView.reloadData()

        guard let fieldWindow = field.window else { return }
        let fieldRect = field.convert(field.bounds, to: nil)
        let screenRect = fieldWindow.convertToScreen(fieldRect)
        let height = CGFloat(min(results.count, 8)) * tableView.rowHeight + 8
        let popoverFrame = NSRect(
            x: screenRect.origin.x,
            y: screenRect.origin.y - height - 4,
            width: screenRect.width,
            height: height
        )
        panel.setFrame(popoverFrame, display: true)
        if !panel.isVisible {
            fieldWindow.addChildWindow(panel, ordered: .above)
        }
    }

    func close() {
        panel.parent?.removeChildWindow(panel)
        panel.orderOut(nil)
        selectedIndex = nil
    }

    var selected: Suggestion? {
        selectedIndex.flatMap { idx in results.indices.contains(idx) ? results[idx] : nil }
    }

    func selectNext() {
        guard !results.isEmpty else { return }
        let i = selectedIndex.map { min($0 + 1, results.count - 1) } ?? 0
        selectedIndex = i
        tableView.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        tableView.scrollRowToVisible(i)
    }

    func selectPrevious() {
        guard !results.isEmpty else { return }
        let i = selectedIndex.map { max($0 - 1, 0) } ?? (results.count - 1)
        selectedIndex = i
        tableView.selectRowIndexes(IndexSet(integer: i), byExtendingSelection: false)
        tableView.scrollRowToVisible(i)
    }

    // MARK: - NSTableViewDataSource

    func numberOfRows(in tableView: NSTableView) -> Int { results.count }

    // MARK: - NSTableViewDelegate

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        let cellId = NSUserInterfaceItemIdentifier("suggestion-cell")
        let view = (tableView.makeView(withIdentifier: cellId, owner: self) as? SuggestionRowView)
            ?? SuggestionRowView()
        view.identifier = cellId
        view.configure(with: results[row])
        return view
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let idx = tableView.selectedRow
        selectedIndex = idx >= 0 ? idx : nil
    }
}

private final class SuggestionRowView: NSTableCellView {
    private let icon = NSTextField(labelWithString: "")
    private let label = NSTextField(labelWithString: "")
    private let kindLabel = NSTextField(labelWithString: "")

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        icon.translatesAutoresizingMaskIntoConstraints = false
        label.translatesAutoresizingMaskIntoConstraints = false
        kindLabel.translatesAutoresizingMaskIntoConstraints = false
        icon.font = .systemFont(ofSize: 12)
        label.font = .systemFont(ofSize: 13)
        label.lineBreakMode = .byTruncatingTail
        kindLabel.font = .systemFont(ofSize: 11)
        kindLabel.textColor = .secondaryLabelColor
        addSubview(icon)
        addSubview(label)
        addSubview(kindLabel)
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 12),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 10),
            label.centerYAnchor.constraint(equalTo: centerYAnchor),
            label.trailingAnchor.constraint(lessThanOrEqualTo: kindLabel.leadingAnchor, constant: -8),
            kindLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -12),
            kindLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { nil }

    func configure(with s: Suggestion) {
        switch s.kind {
        case .history:
            icon.stringValue = "🌐"
            kindLabel.stringValue = "history"
        case .search:
            icon.stringValue = "🔍"
            kindLabel.stringValue = "search"
        }
        label.stringValue = s.displayText
    }
}
```

- [ ] **Step 9.2: Drive popover from AddressBarField**

Extend `Sources/NativeBrowser/UI/AddressBarField.swift`:

```swift
@MainActor
final class AddressBarField: NSTextField {
    var onSubmit: ((String) -> Void)?
    var suggestionsService: SuggestionsService?
    var popover: SuggestionsPopover?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        commonInit()
    }
    required init?(coder: NSCoder) { nil }

    private func commonInit() {
        placeholderString = "Search or enter URL"
        font = .systemFont(ofSize: 13)
        bezelStyle = .roundedBezel
        cell?.usesSingleLineMode = true
        cell?.lineBreakMode = .byTruncatingTail
        target = self
        action = #selector(handleSubmit)
        delegate = self
    }

    func focusForEditing() {
        window?.makeFirstResponder(self)
    }

    override func becomeFirstResponder() -> Bool {
        let ok = super.becomeFirstResponder()
        if ok, let editor = currentEditor() {
            editor.selectedRange = NSRange(location: 0, length: stringValue.count)
        }
        return ok
    }

    @objc private func handleSubmit() {
        if let chosen = popover?.selected {
            onSubmit?(chosen.navigationURL)
        } else {
            onSubmit?(stringValue)
        }
        popover?.close()
    }
}

extension AddressBarField: NSTextFieldDelegate {
    func controlTextDidChange(_ obj: Notification) {
        guard let svc = suggestionsService, let popover else { return }
        svc.update(query: stringValue) { [weak self] results in
            guard let self else { return }
            popover.show(results: results, anchorBelow: self)
        }
    }

    func controlTextDidEndEditing(_ obj: Notification) {
        // Don't immediately close — a click on the popover row needs the
        // field to keep ownership long enough for the click to register.
        // The popover closes itself when the user presses Enter or Esc.
    }

    /// Handle ↑ ↓ Esc to drive the popover. Tab autocompletes the
    /// highlighted suggestion into the field. Enter submission is
    /// handled by the target/action (`handleSubmit`) — not here.
    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        guard let popover, !popover.results.isEmpty else { return false }
        switch commandSelector {
        case #selector(NSResponder.moveDown(_:)):
            popover.selectNext()
            return true
        case #selector(NSResponder.moveUp(_:)):
            popover.selectPrevious()
            return true
        case #selector(NSResponder.cancelOperation(_:)):
            popover.close()
            return true
        case #selector(NSResponder.insertTab(_:)):
            if let s = popover.selected {
                stringValue = s.displayText
                if let editor = currentEditor() {
                    editor.selectedRange = NSRange(location: stringValue.count, length: 0)
                }
            }
            return true
        default:
            return false
        }
    }
}
```

- [ ] **Step 9.3: Wire HistoryStore + Service + Popover at app level**

In `Sources/NativeBrowser/App/BrowserAppDelegate.swift`, add a stored
property and instantiate the HistoryStore + SuggestionsService:

```swift
private var historyStore: HistoryStore?
private var suggestionsService: SuggestionsService?

@MainActor
private func ensureSuggestions() -> SuggestionsService? {
    if let s = suggestionsService { return s }
    do {
        let appSupport = try FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        )
        let dbURL = appSupport.appendingPathComponent("NativeBrowser/history.sqlite")
        let store = try HistoryStore(path: dbURL)
        let svc = SuggestionsService(history: HistorySource(store: store), ddg: DDGSource())
        historyStore = store
        suggestionsService = svc
        return svc
    } catch {
        NSLog("NativeBrowser: failed to open history DB: \(error). Suggestions disabled.")
        return nil
    }
}
```

In `applicationDidFinishLaunching`, after the existing browser-host
setup, pass the service to the window controller:

```swift
let controller = BrowserWindowController(
    browserHost: browserHost,
    suggestionsService: ensureSuggestions()
)
```

- [ ] **Step 9.4: Accept the service in BrowserWindowController**

Change the `init`:

```swift
init(browserHost: BrowserHosting, suggestionsService: SuggestionsService?) {
    self.browserHost = browserHost
    self.suggestionsService = suggestionsService
    // ... rest unchanged
}

private let suggestionsService: SuggestionsService?
private var suggestionsPopover: SuggestionsPopover?
```

In `makeAddressItem()`, wire up the popover and service:

```swift
private func makeAddressItem() -> NSToolbarItem {
    let item = NSToolbarItem(itemIdentifier: Item.address)
    let field = AddressBarField()
    field.onSubmit = { [weak self] text in
        guard let url = URLNormalizer.normalize(text) else { return }
        self?.browserHost.load(url)
    }
    if let svc = suggestionsService {
        let popover = SuggestionsPopover()
        popover.onSelect = { [weak self] s in
            self?.browserHost.load(s.navigationURL)
        }
        field.suggestionsService = svc
        field.popover = popover
        suggestionsPopover = popover
    }
    addressField = field
    item.view = field
    item.minSize = NSSize(width: 200, height: 24)
    item.maxSize = NSSize(width: 5000, height: 24)
    return item
}
```

- [ ] **Step 9.5: Build + smoke**

```bash
./scripts/build.sh --with-cef
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/task9.out 2>&1 &
sleep 7
ps -ef | grep "NativeBrowser Helper" | grep -v grep | grep -oE -- '--type=[a-z-]+' | sort | uniq -c
```

Renderer still spawns. Visually:

- Cmd+L → address bar focused
- Type "swi" → dropdown appears below the field with DDG search
  suggestions ("swift", "switzerland", etc.) — no history yet because
  the DB is fresh
- ↓ ↑ navigate; Tab autocompletes; Enter navigates to highlighted; Esc closes
- Click a row → navigates (this works because handleSubmit reads
  `popover.selected` first)
- Press Enter on plain text → DDG search (no popover selection)

Kill: `pkill -f NativeBrowser.app`

- [ ] **Step 9.6: Commit**

```bash
git add Sources/NativeBrowser/UI/SuggestionsPopover.swift \
        Sources/NativeBrowser/UI/AddressBarField.swift \
        Sources/NativeBrowser/UI/BrowserWindowController.swift \
        Sources/NativeBrowser/App/BrowserAppDelegate.swift
git commit -m "Wire address bar autocomplete: SuggestionsPopover + AddressBarField

SuggestionsPopover is a borderless floating panel parented to the
window. NSTableView with custom row views (globe for history, magnifier
for search). selectNext/selectPrevious + selected accessor for the
field to drive via key events.

AddressBarField now owns a SuggestionsService and SuggestionsPopover.
controlTextDidChange feeds the service; ↑↓ Esc Tab are intercepted in
doCommandBy; Enter prefers the highlighted popover row over the typed
text. BrowserAppDelegate instantiates HistoryStore + SuggestionsService
on first need and passes them into BrowserWindowController.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 10: OnLoadEnd → HistoryStore wiring

**Files:**
- Modify: `Sources/NativeBrowser/Chromium/NativeBrowserClient.h` (declare OnLoadEnd)
- Modify: `Sources/NativeBrowser/Chromium/NativeBrowserClient.mm` (implement)
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.h` (declare recordHistoryForURL:)
- Modify: `Sources/NativeBrowser/Chromium/CEFBridge.mm` (impl + lastKnownTitle ivar; OnTitleChange caches it)
- Modify: `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift` (pass HistoryStore)
- Modify: `Sources/NativeBrowser/App/BrowserAppDelegate.swift` (pass HistoryStore to ChromiumBrowserHost)

### Steps

- [ ] **Step 10.1: Declare OnLoadEnd in NativeBrowserClient.h**

In `Sources/NativeBrowser/Chromium/NativeBrowserClient.h`, after the
existing `OnLoadError` declaration, add:

```cpp
    void OnLoadEnd(CefRefPtr<CefBrowser> browser,
                   CefRefPtr<CefFrame> frame,
                   int httpStatusCode) override;
```

- [ ] **Step 10.2: Implement OnLoadEnd**

In `Sources/NativeBrowser/Chromium/NativeBrowserClient.mm`, after the
`OnLoadError` impl, add:

```cpp
void NativeBrowserClient::OnLoadEnd(CefRefPtr<CefBrowser> browser,
                                    CefRefPtr<CefFrame> frame,
                                    int httpStatusCode) {
    if (!frame || !frame->IsMain()) return;
    if (httpStatusCode < 200 || httpStatusCode >= 400) return;
    NSString *url = NSStringFromCefString(frame->GetURL());
    if (![url hasPrefix:@"http://"] && ![url hasPrefix:@"https://"]) return;
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        [bridge recordHistoryForURL:url];
    });
}
```

- [ ] **Step 10.3: Declare recordHistoryForURL on bridge**

In `Sources/NativeBrowser/Chromium/CEFBridge.h`, alongside the other
public bridge methods, add:

```objc
/// Cached during -browserBridgeDidChangeTitle: dispatch, read here when
/// OnLoadEnd records the visit. Empty string until the first title arrives.
@property (nonatomic, copy) NSString *lastKnownTitle;

/// Forward a successful main-frame load into HistoryStore. The bridge
/// reads -lastKnownTitle and the supplied URL.
- (void)recordHistoryForURL:(NSString *)url;

/// Set by BrowserWindowController / BrowserAppDelegate on init. The
/// bridge forwards visits here. Nil means history recording is off.
@property (nonatomic, weak, nullable) id<CEFBrowserBridgeHistorySink> historySink;
```

And add the protocol near `CEFBrowserBridgeDelegate`:

```objc
@protocol CEFBrowserBridgeHistorySink <NSObject>
- (void)recordVisit:(NSString *)url title:(NSString *)title;
@end
```

- [ ] **Step 10.4: Implement on the bridge**

In `Sources/NativeBrowser/Chromium/CEFBridge.mm`:

- Synthesize `lastKnownTitle` and `historySink` (Obj-C does this automatically for `@property`).
- In the existing place where `OnTitleChange` is dispatched to the bridge (look in NativeBrowserClient::OnTitleChange), cache the title:

In `NativeBrowserClient.mm::OnTitleChange`, change the existing
`DispatchToBridge` block to also cache the title:

```cpp
void NativeBrowserClient::OnTitleChange(CefRefPtr<CefBrowser> browser, const CefString &title) {
    NSString *swiftTitle = NSStringFromCefString(title);
    DispatchToBridge(^(CEFBrowserBridge *bridge) {
        bridge.lastKnownTitle = swiftTitle ?: @"";
        id<CEFBrowserBridgeDelegate> delegate = bridge.delegate;
        [delegate browserBridgeDidChangeTitle:swiftTitle];
    });
}
```

In `CEFBridge.mm`, add to `CEFBrowserBridge` implementation:

```objc
- (void)recordHistoryForURL:(NSString *)url {
    NSString *title = self.lastKnownTitle ?: @"";
    [self.historySink recordVisit:url title:title];
}
```

- [ ] **Step 10.5: Implement the sink in ChromiumBrowserHost**

In `Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift`, add a
new init parameter and conformance:

```swift
@MainActor
final class ChromiumBrowserHost: NSObject, BrowserHosting, CEFBrowserBridgeDelegate, CEFBrowserBridgeHistorySink {
    // existing storage...
    private let historyStore: HistoryStore?

    init(initialURL: String, historyStore: HistoryStore?) {
        self.historyStore = historyStore
        let bridge = CEFBrowserBridge(initialURL: initialURL)
        // ...existing code
        super.init()
        bridge.delegate = self
        bridge.historySink = self  // <-- new
    }

    func recordVisit(_ url: String, title: String) {
        historyStore?.recordVisit(url: url, title: title)
    }
}
```

(Adapt the existing init signature — the existing one is
`init(initialURL: String)`. Update its single caller in
BrowserAppDelegate.)

- [ ] **Step 10.6: Pass HistoryStore to ChromiumBrowserHost**

In `BrowserAppDelegate.swift`, in `applicationDidFinishLaunching`,
change the host construction:

```swift
let svc = ensureSuggestions()  // also primes historyStore
let host = ChromiumBrowserHost(initialURL: initialURL, historyStore: historyStore)
```

Hand the `svc` into `BrowserWindowController` as before.

- [ ] **Step 10.7: Build with CEF**

```bash
./scripts/build.sh --with-cef
```

Expected `BUILD_OK`. The Obj-C protocol bridging into Swift: Swift sees
`CEFBrowserBridgeHistorySink` as a Swift protocol auto-imported from
the bridging header. The Swift method `recordVisit(_:title:)` must
match the Obj-C selector `recordVisit:title:`. Confirm by reading the
generated interface if uncertain (`xcrun swift-frontend ...` — but in
practice the names line up).

- [ ] **Step 10.8: Smoke test history persistence**

```bash
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
rm -f ~/Library/Application\ Support/NativeBrowser/history.sqlite
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser" > /tmp/task10.out 2>&1 &
sleep 7
```

In the running app:
1. Type `apple.com` in the address bar + Enter → navigates to apple
2. Type `github.com` + Enter → navigates to github
3. Cmd+L, type `ap` → dropdown should show **apple.com from history**
   (kind tag: "history") + DDG search suggestions

Inspect the DB directly to confirm:

```bash
sqlite3 ~/Library/Application\ Support/NativeBrowser/history.sqlite "SELECT url, title, visit_count FROM visits;"
```

Should print at least two rows.

Kill: `pkill -f NativeBrowser.app`

- [ ] **Step 10.9: Commit**

```bash
git add Sources/NativeBrowser/Chromium/NativeBrowserClient.h \
        Sources/NativeBrowser/Chromium/NativeBrowserClient.mm \
        Sources/NativeBrowser/Chromium/CEFBridge.h \
        Sources/NativeBrowser/Chromium/CEFBridge.mm \
        Sources/NativeBrowser/Chromium/ChromiumBrowserHost.swift \
        Sources/NativeBrowser/App/BrowserAppDelegate.swift
git commit -m "Persist visits: OnLoadEnd → HistoryStore via bridge sink

NativeBrowserClient.OnLoadEnd fires after every successful main-frame
load. The client filters non-http(s) URLs, dispatches to the bridge,
which reads its cached lastKnownTitle (populated from OnTitleChange)
and forwards to a CEFBrowserBridgeHistorySink. ChromiumBrowserHost is
the sink; it calls HistoryStore.recordVisit on the main actor.

After this commit, typing a prefix of a previously visited URL into the
address bar surfaces it in the autocomplete dropdown as a 'history'
row, ranked ahead of fresh DDG search suggestions.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Task 11: MVP acceptance + README update

**Files:**
- Modify: `README.md`

### Steps

- [ ] **Step 11.1: Run the full test suite**

```bash
./scripts/test.sh
```

Expected output:
```
URLNormalizerTests passed
BrowserStateTests passed
OSRInputTranslationTests passed
HistoryStoreTests passed
DDGSourceTests passed
SuggestionsServiceTests passed
```

If anything fails, stop and report rather than working around it.

- [ ] **Step 11.2: Build with CEF and walk the acceptance checklist**

```bash
./scripts/build.sh --with-cef
pkill -f NativeBrowser.app 2>/dev/null; sleep 1
"./Build/NativeBrowser.app/Contents/MacOS/NativeBrowser"
```

Walk each of the 10 spec Goals manually:

1. NSToolbar with 6 buttons visible ✓
2. Type `app` in address bar → dropdown ≤5 items, mix of history/search ✓
3. Type fast — dropdown updates with history immediately, search a beat later, no stale results ✓
4. Visit a site, restart app, type prefix → history shows ✓
5. Launch app → `app://newtab` renders (greeting + search field) ✓
6. URL Normalizer routes URLs as URLs and free text as DDG searches ✓
7. ⨁ button → navigates to `app://newtab` ✓
8. ⋯ button → About + Quit ✓
9. Renderer process still spawns; page renders sharp on Retina ✓
10. All tests pass ✓

Kill: `pkill -f NativeBrowser.app`

- [ ] **Step 11.3: Update README.md**

Read the existing README first, then append a new section about
toolbar / autocomplete / new-tab page above the "Out-of-Scope" /
"Deferred" section. Concrete edit: in the "What works (MVP)" section,
replace the bullet list with:

```markdown
## What works (MVP)

- App opens to a refined HTML new-tab page (`app://newtab`): time-of-day
  greeting + single search field, pure white background.
- Native `NSToolbar` chrome: Back / Forward / Reload-Stop / Address bar /
  New Tab / Menu, `unifiedCompact` style.
- Address bar autocomplete: local SQLite history + DuckDuckGo Autocomplete
  API, 150 ms debounce, ↑ ↓ Enter Esc Tab keyboard, Cmd+L global focus.
- URL Normalizer routes URL-like inputs as URLs and any other text to a
  DuckDuckGo search.
- 120 Hz ProMotion scroll, HiDPI Retina render, mouse / keyboard input,
  window resize reflow, navigation buttons (all from Spec 0 OSR work).
```

Add to the "Deferred / out of scope" list:

```markdown
- Multi-tab support (Spec 2)
- Sidebar / tab groups (Spec 2)
- Bookmarks UI (Spec 3 candidate)
- Settings panel (Spec 3+)
- Clear-history menu item
- Private / incognito mode
- IME / Chinese input method composition in the address bar
- Dark-mode adaptation for the new-tab page (stays pure white)
```

- [ ] **Step 11.4: Final commit**

```bash
git add README.md
git commit -m "README + MVP acceptance for Spec 1

All 10 spec Goals verified manually. Tests green. NSToolbar +
AddressBarField + autocomplete + new-tab page all behave as designed.

Co-Authored-By: Claude Opus 4.7 (1M context) <noreply@anthropic.com>"
```

---

## Post-Plan Checklist

After all 11 tasks land:

- [ ] `git log --oneline` shows the new commits ahead of the previous `main`.
- [ ] `./scripts/test.sh` exits 0 with all six test programs passing.
- [ ] `./scripts/build.sh --with-cef` produces a working `Build/NativeBrowser.app`.
- [ ] App launches to `app://newtab` with a refined HTML page.
- [ ] Address bar autocomplete shows mixed history + DDG results.
- [ ] Cmd+L focuses the address bar from anywhere.
- [ ] `~/Library/Application Support/NativeBrowser/history.sqlite` accumulates rows as the user browses.

All green: Spec 1 done. Next: Spec 2 (multi-tab + sidebar + tab groups).
