import Foundation
import SQLite3

/// SQLite-backed bookmarks store. Mirrors HistoryStore's shape:
/// schema migration on open, idempotent upserts, JSON snapshot for the
/// newtab page to consume via app://newtab/bookmarks.json.
@MainActor
final class BookmarksStore {
    struct Row: Equatable {
        let url: String
        let title: String
        let faviconURL: String   // URL where the page declared its favicon
        let addedAt: Date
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
        if let db { sqlite3_close(db) }
    }

    func close() {
        if let db { sqlite3_close(db); self.db = nil }
    }

    private func migrate() throws {
        guard let db else { return }
        var version: Int32 = 0
        var stmt: OpaquePointer?
        if sqlite3_prepare_v2(db, "PRAGMA user_version;", -1, &stmt, nil) == SQLITE_OK {
            if sqlite3_step(stmt) == SQLITE_ROW { version = sqlite3_column_int(stmt, 0) }
        }
        sqlite3_finalize(stmt)

        if version < 1 {
            let sql = """
            CREATE TABLE IF NOT EXISTS bookmarks (
              url TEXT PRIMARY KEY,
              title TEXT NOT NULL DEFAULT '',
              added_at INTEGER NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_bookmarks_added ON bookmarks(added_at DESC);
            PRAGMA user_version = 1;
            """
            try exec(sql)
        }
        if version < 2 {
            // v2: persist the page's own favicon URL so the newtab page can
            // render private/corporate icons that Google's s2 proxy can't see.
            try exec("""
                ALTER TABLE bookmarks ADD COLUMN favicon_url TEXT NOT NULL DEFAULT '';
                PRAGMA user_version = 2;
            """)
        }
    }

    private func exec(_ sql: String) throws {
        guard let db else { return }
        var errmsg: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &errmsg) != SQLITE_OK {
            let message = errmsg.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(errmsg)
            throw Error.migrationFailed(message)
        }
    }

    /// Insert; if the URL already exists, refresh title + timestamp +
    /// favicon URL (in case the page's favicon changed since last visit).
    func add(url: String, title: String, faviconURL: String = "",
             at date: Date = Date()) {
        guard let db else { return }
        let sql = """
        INSERT INTO bookmarks(url, title, added_at, favicon_url)
        VALUES (?, ?, ?, ?)
        ON CONFLICT(url) DO UPDATE SET
          title = excluded.title,
          added_at = excluded.added_at,
          favicon_url = CASE WHEN excluded.favicon_url = '' THEN favicon_url
                             ELSE excluded.favicon_url END;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, url, -1, transient)
        sqlite3_bind_text(stmt, 2, title, -1, transient)
        sqlite3_bind_int64(stmt, 3, Int64(date.timeIntervalSince1970))
        sqlite3_bind_text(stmt, 4, faviconURL, -1, transient)
        sqlite3_step(stmt)
        writeSnapshot()
    }

    func remove(url: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM bookmarks WHERE url = ?;", -1, &stmt, nil) == SQLITE_OK
        else { return }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, url, -1, transient)
        sqlite3_step(stmt)
        writeSnapshot()
    }

    func contains(url: String) -> Bool {
        guard let db else { return false }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "SELECT 1 FROM bookmarks WHERE url = ? LIMIT 1;", -1, &stmt, nil) == SQLITE_OK
        else { return false }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, url, -1, transient)
        return sqlite3_step(stmt) == SQLITE_ROW
    }

    /// All bookmarks, newest first.
    func all() -> [Row] {
        guard let db else { return [] }
        let sql = "SELECT url, title, added_at, favicon_url FROM bookmarks ORDER BY added_at DESC;"
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let url = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            let when = Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(stmt, 2)))
            let fav = String(cString: sqlite3_column_text(stmt, 3))
            rows.append(Row(url: url, title: title, faviconURL: fav, addedAt: when))
        }
        return rows
    }

    private func writeSnapshot() {
        struct Entry: Encodable {
            let url, title, faviconURL: String
            let addedAt: Int64
        }
        let payload = all().map {
            Entry(url: $0.url,
                  title: $0.title,
                  faviconURL: $0.faviconURL,
                  addedAt: Int64($0.addedAt.timeIntervalSince1970 * 1000))
        }
        guard let data = try? JSONEncoder().encode(payload),
              let path = BookmarksStore.snapshotPath() else { return }
        try? data.write(to: path, options: .atomic)
    }

    nonisolated static func snapshotPath() -> URL? {
        guard let appSupport = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ) else { return nil }
        return appSupport
            .appendingPathComponent("NativeBrowser", isDirectory: true)
            .appendingPathComponent("bookmarks.json")
    }
}
