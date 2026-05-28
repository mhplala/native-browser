import Foundation
import SQLite3

/// SQLite-backed read-later queue. Items can be marked read/unread; the
/// newtab page reads a JSON snapshot via app://newtab/readlater.json.
@MainActor
final class ReadLaterStore {
    struct Row: Equatable {
        let url: String
        let title: String
        let faviconURL: String
        let addedAt: Date
        let isRead: Bool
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
            // `is_read` column carries 0/1; `added_at` is a unix epoch second.
            try exec("""
                CREATE TABLE IF NOT EXISTS read_later (
                  url TEXT PRIMARY KEY,
                  title TEXT NOT NULL DEFAULT '',
                  added_at INTEGER NOT NULL,
                  is_read INTEGER NOT NULL DEFAULT 0
                );
                CREATE INDEX IF NOT EXISTS idx_readlater_added ON read_later(added_at DESC);
                PRAGMA user_version = 1;
            """)
        }
        if version < 2 {
            try exec("""
                ALTER TABLE read_later ADD COLUMN favicon_url TEXT NOT NULL DEFAULT '';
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

    /// Insert OR refresh title + bring back to "unread" (re-saving an already
    /// read article means the user wants it surfaced again).
    func add(url: String, title: String, faviconURL: String = "",
             at date: Date = Date()) {
        guard let db else { return }
        let sql = """
        INSERT INTO read_later(url, title, added_at, is_read, favicon_url)
        VALUES (?, ?, ?, 0, ?)
        ON CONFLICT(url) DO UPDATE SET
          title = excluded.title,
          added_at = excluded.added_at,
          is_read = 0,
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

    func setRead(url: String, _ read: Bool) {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "UPDATE read_later SET is_read = ? WHERE url = ?;", -1, &stmt, nil) == SQLITE_OK
        else { return }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_int(stmt, 1, read ? 1 : 0)
        sqlite3_bind_text(stmt, 2, url, -1, transient)
        sqlite3_step(stmt)
        writeSnapshot()
    }

    func remove(url: String) {
        guard let db else { return }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, "DELETE FROM read_later WHERE url = ?;", -1, &stmt, nil) == SQLITE_OK
        else { return }
        defer { sqlite3_finalize(stmt) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, 1, url, -1, transient)
        sqlite3_step(stmt)
        writeSnapshot()
    }

    /// All items, newest first.
    func all() -> [Row] {
        guard let db else { return [] }
        let sql = """
        SELECT url, title, added_at, is_read, favicon_url
        FROM read_later ORDER BY added_at DESC;
        """
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(stmt) }
        var rows: [Row] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let url = String(cString: sqlite3_column_text(stmt, 0))
            let title = String(cString: sqlite3_column_text(stmt, 1))
            let when = Date(timeIntervalSince1970: TimeInterval(sqlite3_column_int64(stmt, 2)))
            let isRead = sqlite3_column_int(stmt, 3) != 0
            let fav = String(cString: sqlite3_column_text(stmt, 4))
            rows.append(Row(url: url, title: title, faviconURL: fav,
                            addedAt: when, isRead: isRead))
        }
        return rows
    }

    private func writeSnapshot() {
        struct Entry: Encodable {
            let url, title, faviconURL: String
            let addedAt: Int64
            let isRead: Bool
        }
        let payload = all().map {
            Entry(url: $0.url,
                  title: $0.title,
                  faviconURL: $0.faviconURL,
                  addedAt: Int64($0.addedAt.timeIntervalSince1970 * 1000),
                  isRead: $0.isRead)
        }
        guard let data = try? JSONEncoder().encode(payload),
              let path = ReadLaterStore.snapshotPath() else { return }
        try? data.write(to: path, options: .atomic)
    }

    nonisolated static func snapshotPath() -> URL? {
        guard let appSupport = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask,
            appropriateFor: nil, create: true
        ) else { return nil }
        return appSupport
            .appendingPathComponent("NativeBrowser", isDirectory: true)
            .appendingPathComponent("readlater.json")
    }
}
