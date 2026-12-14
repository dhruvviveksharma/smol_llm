import Foundation
import SQLite3

// Local activity store: one SQLite file (WAL, owner-only) with FTS5 indexes.
// Everything here is plain data access; privacy filtering happens BEFORE rows reach it.

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// A single observed fact. `ts` is unix seconds (UTC). Free-text fields are already
/// sanitized by `PrivacyFilter` by the time they get here.
struct ActivityEvent {
    var id: Int64 = 0
    var ts: Double
    /// focus, app_launch, app_quit, away_start, away_end, excluded, proc, browser_visit,
    /// shell, git_commit, file_change, pause, resume
    var kind: String
    var app: String? = nil
    var bundle: String? = nil
    var title: String? = nil
    var url: String? = nil          // host + path only
    var path: String? = nil         // home abbreviated to ~
    var project: String? = nil
    var detail: String? = nil       // free text: command, commit subject, away reason, ...
    var source: String? = nil       // which collector wrote it
}

/// A coalesced stretch of continuous activity in one app/label.
struct ActivitySession {
    var id: Int64 = 0
    var start: Double
    var end: Double
    var app: String? = nil
    var bundle: String? = nil
    var label: String? = nil
    var url: String? = nil
    var project: String? = nil
    /// Compact digest of what happened inside the session (pages, commands, files, commits).
    var ctx: String? = nil
}

struct ActivitySummary {
    var id: Int64 = 0
    var start: Double
    var end: Double
    var text: String
    var model: String?
}

/// A search result, de-duplicated: the same page or command seen many times is one hit.
struct ActivityHit {
    var firstTs: Double
    var lastTs: Double
    var count: Int
    var kind: String
    var app: String?
    var title: String?
    var url: String?
    var project: String?
    var detail: String?
    var score: Double
}

enum DBError: Error, CustomStringConvertible {
    case open(String), sql(String)
    var description: String {
        switch self {
        case .open(let m): return "open failed: \(m)"
        case .sql(let m): return "sql failed: \(m)"
        }
    }
}

enum SQLValue {
    case int(Int64), real(Double), text(String), null
    static func opt(_ s: String?) -> SQLValue { s.map { .text($0) } ?? .null }
}

final class ActivityDB: @unchecked Sendable {
    static let schemaVersion: Int32 = 1
    /// Raw events are kept this long; sessions and summaries much longer.
    static let eventRetentionDays = 30.0
    static let sessionRetentionDays = 365.0

    let url: URL
    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "smol.activity-db")

    init(url: URL) throws {
        self.url = url
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            // Create it owner-only first; SQLite gives the -wal/-shm files the same mode.
            fm.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(url.path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "unknown"
            sqlite3_close(handle)
            throw DBError.open(message)
        }
        db = handle
        sqlite3_busy_timeout(db, 3000)
        try migrate()
    }

    deinit { sqlite3_close(db) }

    // MARK: - Schema

    private func migrate() throws {
        try exec("PRAGMA journal_mode=WAL")
        try exec("PRAGMA synchronous=NORMAL")
        // Deleted rows (forget / prune) are overwritten, not left in free pages.
        try exec("PRAGMA secure_delete=ON")
        let version = try query("PRAGMA user_version") { sqlite3_column_int($0, 0) }.first ?? 0
        if version < 1 {
            try transaction {
                try exec("""
                CREATE TABLE events(
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  ts REAL NOT NULL, kind TEXT NOT NULL,
                  app TEXT, bundle TEXT, title TEXT, url TEXT, path TEXT,
                  project TEXT, detail TEXT, source TEXT);
                CREATE INDEX events_ts ON events(ts);
                CREATE INDEX events_kind_ts ON events(kind, ts);
                CREATE VIRTUAL TABLE events_fts USING fts5(
                  title, url, path, project, detail, app, kind, tokenize='porter unicode61');
                CREATE TABLE sessions(
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  t_start REAL NOT NULL, t_end REAL NOT NULL,
                  app TEXT, bundle TEXT, label TEXT, url TEXT, project TEXT, ctx TEXT);
                CREATE INDEX sessions_start ON sessions(t_start);
                CREATE TABLE summaries(
                  id INTEGER PRIMARY KEY AUTOINCREMENT,
                  t_start REAL NOT NULL, t_end REAL NOT NULL,
                  text TEXT NOT NULL, model TEXT, created REAL NOT NULL);
                CREATE INDEX summaries_start ON summaries(t_start);
                CREATE VIRTUAL TABLE summaries_fts USING fts5(text, tokenize='porter unicode61');
                CREATE TABLE meta(key TEXT PRIMARY KEY, value TEXT);
                """)
                try exec("PRAGMA user_version = \(Self.schemaVersion)")
            }
        }
    }

    // MARK: - Low-level helpers (callers hold the queue)

    private func exec(_ sql: String) throws {
        var err: UnsafeMutablePointer<CChar>?
        if sqlite3_exec(db, sql, nil, nil, &err) != SQLITE_OK {
            let message = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw DBError.sql("\(message) [\(sql.prefix(60))]")
        }
    }

    private func bind(_ stmt: OpaquePointer?, _ params: [SQLValue]) {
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

    @discardableResult
    private func run(_ sql: String, _ params: [SQLValue] = []) throws -> Int {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw DBError.sql("\(String(cString: sqlite3_errmsg(db))) [\(sql.prefix(60))]")
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, params)
        let rc = sqlite3_step(stmt)
        guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
            throw DBError.sql("\(String(cString: sqlite3_errmsg(db))) [\(sql.prefix(60))]")
        }
        return Int(sqlite3_changes(db))
    }

    private func query<T>(_ sql: String, _ params: [SQLValue] = [], _ map: (OpaquePointer) -> T) throws -> [T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw DBError.sql("\(String(cString: sqlite3_errmsg(db))) [\(sql.prefix(60))]")
        }
        defer { sqlite3_finalize(stmt) }
        bind(stmt, params)
        var rows: [T] = []
        while true {
            let rc = sqlite3_step(stmt)
            if rc == SQLITE_ROW { rows.append(map(stmt)); continue }
            if rc == SQLITE_DONE { break }
            throw DBError.sql("\(String(cString: sqlite3_errmsg(db))) [\(sql.prefix(60))]")
        }
        return rows
    }

    private func transaction(_ body: () throws -> Void) throws {
        try exec("BEGIN IMMEDIATE")
        do {
            try body()
            try exec("COMMIT")
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    private static func text(_ s: OpaquePointer, _ i: Int32) -> String? {
        guard let c = sqlite3_column_text(s, i) else { return nil }
        return String(cString: c)
    }

    // MARK: - Events

    @discardableResult
    func insert(_ event: ActivityEvent) -> Int64 {
        queue.sync { (try? insertLocked(event)) ?? 0 }
    }

    func insert(_ events: [ActivityEvent]) {
        guard !events.isEmpty else { return }
        queue.sync { try? transaction { for e in events { _ = try insertLocked(e) } } }
    }

    private func insertLocked(_ e: ActivityEvent) throws -> Int64 {
        try run(
            "INSERT INTO events(ts,kind,app,bundle,title,url,path,project,detail,source) VALUES(?,?,?,?,?,?,?,?,?,?)",
            [.real(e.ts), .text(e.kind), .opt(e.app), .opt(e.bundle), .opt(e.title), .opt(e.url),
             .opt(e.path), .opt(e.project), .opt(e.detail), .opt(e.source)])
        let id = sqlite3_last_insert_rowid(db)
        // `proc_end` only records a duration for an already-indexed `proc` row; indexing it
        // too would make every long command show up twice in search.
        let words = Self.kindWords[e.kind]
        let hasText = [e.title, e.url, e.path, e.project, e.detail].contains(where: { $0 != nil })
        if e.kind != "proc_end", hasText || words != nil {
            try run(
                "INSERT INTO events_fts(rowid,title,url,path,project,detail,app,kind) VALUES(?,?,?,?,?,?,?,?)",
                [.int(id), .opt(e.title), .opt(e.url), .opt(e.path), .opt(e.project), .opt(e.detail), .opt(e.app), .opt(words)])
        }
        return id
    }

    /// Plain words for each kind of event, indexed alongside the text so that "what did I commit"
    /// or "which command" can match records whose own text never says "commit" or "command".
    static let kindWords: [String: String] = [
        "git_commit": "git commit", "shell": "terminal command shell", "proc": "terminal running command process",
        "browser_visit": "browser page website", "file_change": "file edited changed", "focus": "window app",
        "app_launch": "launched opened app", "app_quit": "quit closed app",
    ]

    /// Events with `from <= ts < to`, oldest first.
    func events(from: Double, to: Double, kinds: [String]? = nil, limit: Int = 5000) -> [ActivityEvent] {
        queue.sync {
            var sql = "SELECT id,ts,kind,app,bundle,title,url,path,project,detail,source FROM events WHERE ts >= ? AND ts < ?"
            var params: [SQLValue] = [.real(from), .real(to)]
            if let kinds, !kinds.isEmpty {
                sql += " AND kind IN (" + kinds.map { _ in "?" }.joined(separator: ",") + ")"
                params += kinds.map { .text($0) }
            }
            sql += " ORDER BY ts, id LIMIT ?"
            params.append(.int(Int64(limit)))
            return (try? query(sql, params) { s in
                ActivityEvent(
                    id: sqlite3_column_int64(s, 0), ts: sqlite3_column_double(s, 1),
                    kind: Self.text(s, 2) ?? "", app: Self.text(s, 3), bundle: Self.text(s, 4),
                    title: Self.text(s, 5), url: Self.text(s, 6), path: Self.text(s, 7),
                    project: Self.text(s, 8), detail: Self.text(s, 9), source: Self.text(s, 10))
            }) ?? []
        }
    }

    // MARK: - Search

    static let stopwords: Set<String> = [
        "the", "an", "of", "to", "in", "on", "at", "was", "were", "is", "are", "be", "been", "did",
        "do", "does", "my", "me", "it", "its", "that", "this", "those", "these", "what", "which",
        "who", "when", "where", "how", "and", "or", "for", "with", "about", "from", "into", "up",
        "there", "then", "than", "have", "has", "had", "i", "you", "we", "he", "she", "they",
        "ago", "today", "yesterday", "morning", "afternoon", "evening", "earlier", "last", "some",
    ]

    /// Short forms a person (or a small model) uses that don't appear verbatim in titles.
    private static let synonyms: [String: [String]] = [
        "pr": ["pull", "request"], "prs": ["pull", "request"], "mr": ["merge", "request"],
        "email": ["mail", "gmail", "inbox"], "emails": ["mail", "gmail", "inbox"],
        "doc": ["doc", "docs", "document"], "docs": ["doc", "docs", "document"], "document": ["doc", "docs", "document"],
        "repo": ["repo", "repository", "github"], "slides": ["slides", "presentation", "keynote"],
        "spreadsheet": ["spreadsheet", "sheet", "sheets", "excel", "numbers"],
    ]

    /// Turns free text (possibly from a small model) into a safe FTS5 expression:
    /// quoted terms joined with OR, long terms as prefixes. Returns nil if nothing searchable is left.
    static func ftsQuery(_ raw: String) -> String? {
        var seen = Set<String>()
        var terms: [String] = []
        let tokens = raw.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
        for word in tokens where word.count >= 2 && !stopwords.contains(word) {
            for token in synonyms[word] ?? [word] {
                if !seen.insert(token).inserted { continue }
                terms.append(token.count >= 4 ? "\"\(token)\"*" : "\"\(token)\"")
            }
            if terms.count >= 14 { break }
        }
        return terms.isEmpty ? nil : terms.joined(separator: " OR ")
    }

    private static func likePattern(_ s: String) -> String {
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%").replacingOccurrences(of: "_", with: "\\_")
        return "%" + escaped + "%"
    }

    /// BM25 search over event text, repeated sightings of the same thing collapsed into one hit.
    func search(_ raw: String, from: Double? = nil, to: Double? = nil, app: String? = nil, limit: Int = 8) -> [ActivityHit] {
        guard let match = Self.ftsQuery(raw) else { return [] }
        return queue.sync {
            var sql = """
            SELECT e.ts, e.kind, e.app, e.title, e.url, e.project, e.detail,
                   bm25(events_fts, 4.0, 2.0, 2.0, 3.0, 3.0, 1.0, 0.5) AS score
            FROM events_fts JOIN events e ON e.id = events_fts.rowid
            WHERE events_fts MATCH ?
            """
            var params: [SQLValue] = [.text(match)]
            if let from { sql += " AND e.ts >= ?"; params.append(.real(from)) }
            if let to { sql += " AND e.ts < ?"; params.append(.real(to)) }
            if let app, !app.isEmpty {
                sql += " AND e.app LIKE ? ESCAPE '\\'"
                params.append(.text(Self.likePattern(app)))
            }
            sql += " ORDER BY score LIMIT ?"
            params.append(.int(Int64(max(limit, 1) * 8)))

            struct Row { var ts: Double; var kind: String; var app, title, url, project, detail: String?; var score: Double }
            let rows = (try? query(sql, params) { s in
                Row(ts: sqlite3_column_double(s, 0), kind: Self.text(s, 1) ?? "", app: Self.text(s, 2),
                    title: Self.text(s, 3), url: Self.text(s, 4), project: Self.text(s, 5),
                    detail: Self.text(s, 6), score: sqlite3_column_double(s, 7))
            }) ?? []

            var order: [String] = []
            var merged: [String: ActivityHit] = [:]
            let cal = Calendar.current
            for r in rows {   // rows arrive best-score first
                let day = String(Int(cal.startOfDay(for: Date(timeIntervalSince1970: r.ts)).timeIntervalSince1970))
                let key = [day, r.app ?? "", r.title ?? "", r.url ?? "", r.detail ?? ""].joined(separator: "\u{1F}")
                if var hit = merged[key] {
                    hit.firstTs = min(hit.firstTs, r.ts)
                    hit.lastTs = max(hit.lastTs, r.ts)
                    hit.count += 1
                    merged[key] = hit
                } else {
                    order.append(key)
                    merged[key] = ActivityHit(
                        firstTs: r.ts, lastTs: r.ts, count: 1, kind: r.kind, app: r.app, title: r.title,
                        url: r.url, project: r.project, detail: r.detail, score: r.score)
                }
            }
            return order.prefix(limit).compactMap { merged[$0] }
        }
    }

    // MARK: - Sessions

    /// Replaces every session overlapping [from, to) with `new` (used when re-deriving sessions).
    func replaceSessions(from: Double, to: Double, with new: [ActivitySession]) {
        queue.sync {
            try? transaction {
                try run("DELETE FROM sessions WHERE t_end > ? AND t_start < ?", [.real(from), .real(to)])
                for s in new {
                    try run(
                        "INSERT INTO sessions(t_start,t_end,app,bundle,label,url,project,ctx) VALUES(?,?,?,?,?,?,?,?)",
                        [.real(s.start), .real(s.end), .opt(s.app), .opt(s.bundle), .opt(s.label),
                         .opt(s.url), .opt(s.project), .opt(s.ctx)])
                }
            }
        }
    }

    /// Sessions overlapping [from, to), oldest first.
    func sessions(from: Double, to: Double, app: String? = nil, limit: Int = 500) -> [ActivitySession] {
        queue.sync {
            var sql = "SELECT id,t_start,t_end,app,bundle,label,url,project,ctx FROM sessions WHERE t_end > ? AND t_start < ?"
            var params: [SQLValue] = [.real(from), .real(to)]
            if let app, !app.isEmpty {
                sql += " AND app LIKE ? ESCAPE '\\'"
                params.append(.text(Self.likePattern(app)))
            }
            sql += " ORDER BY t_start LIMIT ?"
            params.append(.int(Int64(limit)))
            return (try? query(sql, params) { s in
                ActivitySession(
                    id: sqlite3_column_int64(s, 0), start: sqlite3_column_double(s, 1),
                    end: sqlite3_column_double(s, 2), app: Self.text(s, 3), bundle: Self.text(s, 4),
                    label: Self.text(s, 5), url: Self.text(s, 6), project: Self.text(s, 7), ctx: Self.text(s, 8))
            }) ?? []
        }
    }

    // MARK: - Summaries

    func insertSummary(start: Double, end: Double, text: String, model: String?) {
        queue.sync {
            try? transaction {
                // One summary per exact window: re-summarising replaces it.
                try run("DELETE FROM summaries_fts WHERE rowid IN (SELECT id FROM summaries WHERE t_start = ? AND t_end = ?)",
                        [.real(start), .real(end)])
                try run("DELETE FROM summaries WHERE t_start = ? AND t_end = ?", [.real(start), .real(end)])
                try run("INSERT INTO summaries(t_start,t_end,text,model,created) VALUES(?,?,?,?,?)",
                        [.real(start), .real(end), .text(text), .opt(model), .real(Date().timeIntervalSince1970)])
                let id = sqlite3_last_insert_rowid(db)
                try run("INSERT INTO summaries_fts(rowid,text) VALUES(?,?)", [.int(id), .text(text)])
            }
        }
    }

    /// Summaries overlapping [from, to), oldest first.
    func summaries(from: Double, to: Double, limit: Int = 200) -> [ActivitySummary] {
        queue.sync {
            (try? query(
                "SELECT id,t_start,t_end,text,model FROM summaries WHERE t_end > ? AND t_start < ? ORDER BY t_start LIMIT ?",
                [.real(from), .real(to), .int(Int64(limit))]
            ) { s in
                ActivitySummary(
                    id: sqlite3_column_int64(s, 0), start: sqlite3_column_double(s, 1),
                    end: sqlite3_column_double(s, 2), text: Self.text(s, 3) ?? "", model: Self.text(s, 4))
            }) ?? []
        }
    }

    func searchSummaries(_ raw: String, from: Double? = nil, to: Double? = nil, limit: Int = 4) -> [ActivitySummary] {
        guard let match = Self.ftsQuery(raw) else { return [] }
        return queue.sync {
            var sql = """
            SELECT s.id, s.t_start, s.t_end, s.text, s.model
            FROM summaries_fts JOIN summaries s ON s.id = summaries_fts.rowid
            WHERE summaries_fts MATCH ?
            """
            var params: [SQLValue] = [.text(match)]
            if let from { sql += " AND s.t_end > ?"; params.append(.real(from)) }
            if let to { sql += " AND s.t_start < ?"; params.append(.real(to)) }
            sql += " ORDER BY bm25(summaries_fts) LIMIT ?"
            params.append(.int(Int64(limit)))
            return (try? query(sql, params) { s in
                ActivitySummary(
                    id: sqlite3_column_int64(s, 0), start: sqlite3_column_double(s, 1),
                    end: sqlite3_column_double(s, 2), text: Self.text(s, 3) ?? "", model: Self.text(s, 4))
            }) ?? []
        }
    }

    // MARK: - Meta (importer cursors etc.)

    func meta(_ key: String) -> String? {
        queue.sync { (try? query("SELECT value FROM meta WHERE key = ?", [.text(key)]) { Self.text($0, 0) })?.first ?? nil }
    }

    func setMeta(_ key: String, _ value: String) {
        queue.sync { _ = try? run("INSERT INTO meta(key,value) VALUES(?,?) ON CONFLICT(key) DO UPDATE SET value=excluded.value", [.text(key), .text(value)]) }
    }

    // MARK: - Privacy maintenance

    /// Deletes everything recorded at or after `since` (the "forget the last N minutes" action).
    func forget(since: Double) {
        queue.sync {
            try? transaction {
                try run("DELETE FROM events_fts WHERE rowid IN (SELECT id FROM events WHERE ts >= ?)", [.real(since)])
                try run("DELETE FROM events WHERE ts >= ?", [.real(since)])
                try run("DELETE FROM sessions WHERE t_start >= ?", [.real(since)])
                try run("UPDATE sessions SET t_end = ? WHERE t_start < ? AND t_end > ?", [.real(since), .real(since), .real(since)])
                try run("DELETE FROM summaries_fts WHERE rowid IN (SELECT id FROM summaries WHERE t_end > ?)", [.real(since)])
                try run("DELETE FROM summaries WHERE t_end > ?", [.real(since)])
            }
            try? exec("PRAGMA wal_checkpoint(TRUNCATE)")
        }
    }

    /// Re-applies the CURRENT URL rules to rows already stored, because rules get stricter over time.
    /// `transform` returns the cleaned URL (the same string if it is fine) or nil to delete the row.
    @discardableResult
    func rescrubURLs(_ transform: (String) -> String?) -> (changed: Int, removed: Int) {
        var result = (changed: 0, removed: 0)
        queue.sync { result = rescrubLocked(transform) }
        return result
    }

    private struct URLRow {
        var id: Int64
        var url: String
        var kind: String
        var title: String?
        var path: String?
        var project: String?
        var detail: String?
        var app: String?
    }

    /// Body of `rescrubURLs`; runs on the DB queue.
    private func rescrubLocked(_ transform: (String) -> String?) -> (changed: Int, removed: Int) {
        var changed = 0
        var removed = 0
        let sql = "SELECT id,url,kind,title,path,project,detail,app FROM events WHERE url IS NOT NULL"
        let rows: [URLRow] = (try? query(sql) { s -> URLRow in
            URLRow(id: sqlite3_column_int64(s, 0), url: Self.text(s, 1) ?? "", kind: Self.text(s, 2) ?? "",
                   title: Self.text(s, 3), path: Self.text(s, 4), project: Self.text(s, 5),
                   detail: Self.text(s, 6), app: Self.text(s, 7))
        }) ?? []
        try? transaction {
            for r in rows {
                let cleaned = transform(r.url)
                if cleaned == r.url { continue }
                _ = try run("DELETE FROM events_fts WHERE rowid = ?", [.int(r.id)])
                guard let cleaned else {
                    _ = try run("DELETE FROM events WHERE id = ?", [.int(r.id)])
                    removed += 1
                    continue
                }
                _ = try run("UPDATE events SET url = ? WHERE id = ?", [.text(cleaned), .int(r.id)])
                let ftsSQL = "INSERT INTO events_fts(rowid,title,url,path,project,detail,app,kind) VALUES(?,?,?,?,?,?,?,?)"
                let ftsParams: [SQLValue] = [.int(r.id), SQLValue.opt(r.title), .text(cleaned), SQLValue.opt(r.path), SQLValue.opt(r.project),
                                             SQLValue.opt(r.detail), SQLValue.opt(r.app), SQLValue.opt(Self.kindWords[r.kind])]
                _ = try run(ftsSQL, ftsParams)
                changed += 1
            }
        }
        return (changed, removed)
    }

    /// Retention: raw events 30 days, sessions and summaries 1 year. Returns rows removed.
    @discardableResult
    func prune(now: Double = Date().timeIntervalSince1970) -> (events: Int, sessions: Int, summaries: Int) {
        queue.sync {
            let eventCut = now - Self.eventRetentionDays * 86_400
            let sessionCut = now - Self.sessionRetentionDays * 86_400
            var removed = (events: 0, sessions: 0, summaries: 0)
            try? transaction {
                try run("DELETE FROM events_fts WHERE rowid IN (SELECT id FROM events WHERE ts < ?)", [.real(eventCut)])
                removed.events = try run("DELETE FROM events WHERE ts < ?", [.real(eventCut)])
                removed.sessions = try run("DELETE FROM sessions WHERE t_end < ?", [.real(sessionCut)])
                try run("DELETE FROM summaries_fts WHERE rowid IN (SELECT id FROM summaries WHERE t_end < ?)", [.real(sessionCut)])
                removed.summaries = try run("DELETE FROM summaries WHERE t_end < ?", [.real(sessionCut)])
            }
            try? exec("PRAGMA wal_checkpoint(TRUNCATE)")
            return removed
        }
    }

    /// Time of the oldest event of one kind (e.g. when app-focus tracking began).
    func firstTs(kind: String) -> Double? {
        queue.sync {
            let rows = try? query("SELECT min(ts) FROM events WHERE kind = ?", [.text(kind)]) { s -> Double? in
                sqlite3_column_type(s, 0) == SQLITE_NULL ? nil : sqlite3_column_double(s, 0)
            }
            return rows?.first ?? nil
        }
    }

    /// Every app that has a session, most recently used first.
    func appNames() -> [String] {
        queue.sync {
            (try? query("SELECT app FROM sessions WHERE app IS NOT NULL AND app != ? GROUP BY app ORDER BY max(t_end) DESC",
                        [.text(Sessionizer.unrecordedLabel)]) { Self.text($0, 0) ?? "" })?.filter { !$0.isEmpty } ?? []
        }
    }

    /// Earliest and latest recorded event time, if any.
    func span() -> (first: Double, last: Double)? {
        queue.sync {
            let rows = try? query("SELECT min(ts), max(ts) FROM events") { s -> (Double, Double)? in
                sqlite3_column_type(s, 0) == SQLITE_NULL ? nil : (sqlite3_column_double(s, 0), sqlite3_column_double(s, 1))
            }
            guard let row = rows?.first, let r = row else { return nil }
            return (r.0, r.1)
        }
    }

    /// Row count of one of our tables (diagnostics and tests).
    func count(_ table: String) -> Int {
        guard ["events", "sessions", "summaries", "events_fts", "summaries_fts"].contains(table) else { return -1 }
        return queue.sync { Int((try? query("SELECT count(*) FROM \(table)") { sqlite3_column_int64($0, 0) })?.first ?? -1) }
    }
}
