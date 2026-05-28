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

    nonisolated(unsafe) private var db: OpaquePointer?

    init(path: URL) throws {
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

        // Refresh the JSON snapshot consumed by app://newtab/history.json.
        writeRecentSnapshot()
    }

    /// Re-serialize the most recent visits to a JSON file the AppSchemeHandler
    /// can read off the IO thread without touching the SQLite handle. Failures
    /// here are non-fatal — the start page just shows an empty list.
    private func writeRecentSnapshot() {
        let rows = recentVisits(limit: 12)
        // Compact JSON: [{ "url": ..., "title": ..., "lastVisited": <ms> }, …]
        struct Entry: Encodable { let url, title: String; let lastVisited: Int64 }
        let payload = rows.map {
            Entry(url: $0.url,
                  title: $0.title,
                  lastVisited: Int64($0.lastVisited.timeIntervalSince1970 * 1000))
        }
        guard let data = try? JSONEncoder().encode(payload),
              let path = HistoryStore.snapshotPath() else { return }
        try? data.write(to: path, options: .atomic)
    }

    /// Recent visits ordered by `last_visited DESC`. Plain recency — distinct
    /// from `query()` which mixes in visit count for relevance ranking.
    func recentVisits(limit: Int) -> [Row] {
        guard let db else { return [] }
        let sql = """
        SELECT url, title, visit_count, last_visited
        FROM visits
        ORDER BY last_visited DESC
        LIMIT ?;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        sqlite3_bind_int(stmt, 1, Int32(limit))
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

    /// Path of the JSON snapshot file. Sits next to history.sqlite so both
    /// Swift (writer) and AppSchemeHandler (reader) compute it the same way.
    nonisolated static func snapshotPath() -> URL? {
        guard let appSupport = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ) else { return nil }
        return appSupport
            .appendingPathComponent("NativeBrowser", isDirectory: true)
            .appendingPathComponent("newtab-recent.json")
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
