import Foundation
import SQLite3

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A small SQLite wrapper for stores that are not the activity log (which keeps its own, older helpers).
/// Owner-only file (0600), WAL, `secure_delete` so deleted rows are overwritten rather than left in free pages.
/// Not thread-safe beyond SQLite's own serialized mode: callers use it from one place (the main actor).
final class SQLiteConnection {
    let url: URL
    private var db: OpaquePointer?

    init(url: URL) throws {
        self.url = url
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            // Create it owner-only first; SQLite gives the -wal and -shm files the same mode.
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        var handle: OpaquePointer?
        guard sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(handle)
            throw DBError.open(message)
        }
        db = handle
        sqlite3_busy_timeout(db, 3000)
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=NORMAL")
        try exec("PRAGMA secure_delete=ON")
        try exec("PRAGMA foreign_keys=ON")
    }

    deinit { sqlite3_close(db) }

    var userVersion: Int32 {
        (try? query("PRAGMA user_version") { sqlite3_column_int($0, 0) }.first) ?? 0
    }

    func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw DBError.sql("\(message) [\(sql.prefix(60))]")
        }
    }

    @discardableResult
    func run(_ sql: String, _ params: [SQLValue] = []) throws -> Int {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bind(stmt, params)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else { throw error(sql) }
        return Int(sqlite3_changes(db))
    }

    func query<T>(_ sql: String, _ params: [SQLValue] = [], _ map: (OpaquePointer) -> T) throws -> [T] {
        let stmt = try prepare(sql)
        defer { sqlite3_finalize(stmt) }
        bind(stmt, params)
        var rows: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { rows.append(map(stmt)); continue }
            if rc == SQLITE_DONE { break }
            throw error(sql)
        }
        return rows
    }

    var lastInsertID: Int64 { sqlite3_last_insert_rowid(db) }

    func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    // MARK: Column readers

    static func text(_ stmt: OpaquePointer, _ i: Int32) -> String? {
        sqlite3_column_type(stmt, i) == SQLITE_NULL ? nil : sqlite3_column_text(stmt, i).map { String(cString: $0) }
    }

    static func int(_ stmt: OpaquePointer, _ i: Int32) -> Int64 { sqlite3_column_int64(stmt, i) }
    static func real(_ stmt: OpaquePointer, _ i: Int32) -> Double { sqlite3_column_double(stmt, i) }

    // MARK: Private

    private func prepare(_ sql: String) throws -> OpaquePointer {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { throw error(sql) }
        return stmt
    }

    private func bind(_ stmt: OpaquePointer, _ params: [SQLValue]) {
        for (i, value) in params.enumerated() {
            let idx = Int32(i + 1)
            switch value {
            case .int(let v): sqlite3_bind_int64(stmt, idx, v)
            case .real(let v): sqlite3_bind_double(stmt, idx, v)
            case .text(let v): sqlite3_bind_text(stmt, idx, v, -1, sqliteTransient)
            case .null: sqlite3_bind_null(stmt, idx)
            }
        }
    }

    private func error(_ sql: String) -> DBError {
        DBError.sql("\(String(cString: sqlite3_errmsg(db))) [\(sql.prefix(60))]")
    }
}
