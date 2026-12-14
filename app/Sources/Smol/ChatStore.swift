import Foundation
import SQLite3

/// Saved conversations for the chat window, kept until you delete them.
///
/// `~/Library/Application Support/Smol/chats.sqlite`: owner-only, WAL, `secure_delete` (deleted chats are
/// overwritten, not left in free pages). A separate file from the activity log, so the activity log's 30-day
/// prune never touches chats. Answers can contain file paths and text read from your files; everything stays
/// on this Mac. (The interaction log is separate and is not cleared by deleting a chat.)
final class ChatStore {
    struct Conversation: Identifiable, Equatable {
        let id: Int64
        var title: String
        var created: Double
        var updated: Double
    }

    struct Message: Equatable {
        enum Role: String { case user, assistant }
        var role: Role
        var text: String
        var stats: String?
        var note: String?
        var files: [FileRef] = []
        var ts: Double
    }

    static let schemaVersion: Int32 = 1
    static let titleLimit = 48

    private let db: SQLiteConnection

    init(url: URL) throws {
        db = try SQLiteConnection(url: url)
        try migrate()
    }

    /// The app's store, or nil if it cannot be opened (the chat window then works without saving).
    static func openDefault() -> ChatStore? {
        do { return try ChatStore(url: Config.chatsDBURL) } catch {
            NSLog("Smol: could not open the chats store: \(error)")
            return nil
        }
    }

    private func migrate() throws {
        guard db.userVersion < 1 else { return }
        try db.transaction {
            try db.exec("""
            CREATE TABLE IF NOT EXISTS conversations(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              title TEXT NOT NULL, created REAL NOT NULL, updated REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS conversations_updated ON conversations(updated);
            CREATE TABLE IF NOT EXISTS messages(
              id INTEGER PRIMARY KEY AUTOINCREMENT,
              conv INTEGER NOT NULL REFERENCES conversations(id) ON DELETE CASCADE,
              seq INTEGER NOT NULL, role TEXT NOT NULL, text TEXT NOT NULL,
              stats TEXT, note TEXT, files_json TEXT, ts REAL NOT NULL);
            CREATE INDEX IF NOT EXISTS messages_conv ON messages(conv, seq);
            CREATE VIRTUAL TABLE IF NOT EXISTS chats_fts USING fts5(
              text, conv UNINDEXED, kind UNINDEXED, tokenize='porter unicode61');
            """)
            try db.exec("PRAGMA user_version = \(Self.schemaVersion)")
        }
    }

    // MARK: Writing

    func create(title: String, now: Double) throws -> Conversation {
        let clean = Self.title(from: title)
        var conv: Conversation?
        try db.transaction {
            try db.run("INSERT INTO conversations(title, created, updated) VALUES(?, ?, ?)", [.text(clean), .real(now), .real(now)])
            let id = db.lastInsertID
            try db.run("INSERT INTO chats_fts(text, conv, kind) VALUES(?, ?, 'title')", [.text(clean), .int(id)])
            conv = Conversation(id: id, title: clean, created: now, updated: now)
        }
        guard let conv else { throw DBError.sql("create failed") }
        return conv
    }

    func append(_ message: Message, to conv: Int64) throws {
        let files = message.files.isEmpty ? nil : (try? JSONEncoder().encode(message.files)).flatMap { String(data: $0, encoding: .utf8) }
        try db.transaction {
            let seq = try db.query("SELECT COALESCE(MAX(seq), 0) + 1 FROM messages WHERE conv = ?", [.int(conv)]) { SQLiteConnection.int($0, 0) }.first ?? 1
            try db.run("INSERT INTO messages(conv, seq, role, text, stats, note, files_json, ts) VALUES(?, ?, ?, ?, ?, ?, ?, ?)",
                       [.int(conv), .int(seq), .text(message.role.rawValue), .text(message.text), .opt(message.stats), .opt(message.note),
                        .opt(files), .real(message.ts)])
            if !message.text.isEmpty {
                try db.run("INSERT INTO chats_fts(text, conv, kind) VALUES(?, ?, 'message')", [.text(message.text), .int(conv)])
            }
            try db.run("UPDATE conversations SET updated = MAX(updated, ?) WHERE id = ?", [.real(message.ts), .int(conv)])
        }
    }

    func rename(_ conv: Int64, to title: String) throws {
        let clean = Self.title(from: title)
        guard !clean.isEmpty else { return }
        try db.transaction {
            try db.run("UPDATE conversations SET title = ? WHERE id = ?", [.text(clean), .int(conv)])
            try db.run("DELETE FROM chats_fts WHERE conv = ? AND kind = 'title'", [.int(conv)])
            try db.run("INSERT INTO chats_fts(text, conv, kind) VALUES(?, ?, 'title')", [.text(clean), .int(conv)])
        }
    }

    func delete(_ conv: Int64) throws {
        try db.transaction {
            try db.run("DELETE FROM messages WHERE conv = ?", [.int(conv)])
            try db.run("DELETE FROM chats_fts WHERE conv = ?", [.int(conv)])
            try db.run("DELETE FROM conversations WHERE id = ?", [.int(conv)])
        }
    }

    func deleteAll() throws {
        try db.transaction {
            try db.run("DELETE FROM messages")
            try db.run("DELETE FROM chats_fts")
            try db.run("DELETE FROM conversations")
        }
        try? db.exec("PRAGMA wal_checkpoint(TRUNCATE)")
        try? db.exec("VACUUM")
    }

    // MARK: Reading

    func list(limit: Int = 1_000) throws -> [Conversation] {
        try db.query("SELECT id, title, created, updated FROM conversations ORDER BY updated DESC, id DESC LIMIT ?", [.int(Int64(limit))], Self.conversation)
    }

    func conversation(_ id: Int64) throws -> Conversation? {
        try db.query("SELECT id, title, created, updated FROM conversations WHERE id = ?", [.int(id)], Self.conversation).first
    }

    func messages(_ conv: Int64) throws -> [Message] {
        try db.query("SELECT role, text, stats, note, files_json, ts FROM messages WHERE conv = ? ORDER BY seq", [.int(conv)]) { s in
            let files = SQLiteConnection.text(s, 4).flatMap { try? JSONDecoder().decode([FileRef].self, from: Data($0.utf8)) } ?? []
            return Message(role: Message.Role(rawValue: SQLiteConnection.text(s, 0) ?? "") ?? .assistant, text: SQLiteConnection.text(s, 1) ?? "",
                           stats: SQLiteConnection.text(s, 2), note: SQLiteConnection.text(s, 3), files: files, ts: SQLiteConnection.real(s, 5))
        }
    }

    /// Chats whose title or messages contain every word typed (prefix match), newest first.
    func search(_ text: String) throws -> [Conversation] {
        guard let match = Self.ftsQuery(text) else { return try list() }
        return try db.query("""
            SELECT c.id, c.title, c.created, c.updated FROM conversations c
            WHERE c.id IN (SELECT conv FROM chats_fts WHERE chats_fts MATCH ?)
            ORDER BY c.updated DESC, c.id DESC LIMIT 500
            """, [.text(match)], Self.conversation)
    }

    private static func conversation(_ s: OpaquePointer) -> Conversation {
        Conversation(id: SQLiteConnection.int(s, 0), title: SQLiteConnection.text(s, 1) ?? "", created: SQLiteConnection.real(s, 2), updated: SQLiteConnection.real(s, 3))
    }

    // MARK: Pure helpers (tested)

    /// Each word quoted and prefix-matched, ANDed. Only letters and digits survive, so nothing typed can
    /// break the FTS query syntax.
    static func ftsQuery(_ raw: String) -> String? {
        let words = raw.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).prefix(8)
        return words.isEmpty ? nil : words.map { "\"\($0)\"*" }.joined(separator: " ")
    }

    /// The first question, on one line, cut at a word near `titleLimit` characters.
    static func title(from text: String) -> String {
        let one = text.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression).trimmingCharacters(in: .whitespaces)
        guard one.count > titleLimit else { return one }
        let cut = one.prefix(titleLimit)
        if let space = cut.lastIndex(of: " "), cut.distance(from: cut.startIndex, to: space) >= titleLimit / 2 {
            return String(cut[..<space]) + "…"
        }
        return String(cut) + "…"
    }

    struct Group: Identifiable, Equatable {
        var label: String
        var items: [Conversation]
        var id: String { label }
    }

    /// Today / Yesterday / Previous 7 Days / Previous 30 Days / Older, by last activity.
    static func groups(_ conversations: [Conversation], now: Date, calendar: Calendar = .current) -> [Group] {
        let today = calendar.startOfDay(for: now)
        func daysAgo(_ c: Conversation) -> Int {
            let day = calendar.startOfDay(for: Date(timeIntervalSince1970: c.updated))
            return calendar.dateComponents([.day], from: day, to: today).day ?? 0
        }
        let order = ["Today", "Yesterday", "Previous 7 Days", "Previous 30 Days", "Older"]
        var buckets: [String: [Conversation]] = [:]
        for c in conversations {
            let d = daysAgo(c)
            let label = d <= 0 ? "Today" : d == 1 ? "Yesterday" : d <= 7 ? "Previous 7 Days" : d <= 30 ? "Previous 30 Days" : "Older"
            buckets[label, default: []].append(c)
        }
        return order.compactMap { label in buckets[label].map { Group(label: label, items: $0) } }
    }
}
