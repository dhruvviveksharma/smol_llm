import Darwin
import Foundation
import SQLite3

/// Imports page visits (title, URL, when, how long) from Chromium browsers' history files.
/// No permission is needed for Chrome/Brave (Safari's history needs Full Disk Access and is not used).
///
/// The browser keeps its History database locked while running, so each import works on a
/// copy-on-write clone of the file (instant on APFS, and it brings the rollback journal along so
/// SQLite can recover a mid-write state). Everything goes through `PrivacyFilter` first: denylisted
/// sites are dropped, URLs are cut to host+path, opaque ids and tokens are blanked.
final class BrowserHistoryImporter: @unchecked Sendable {
    struct Source {
        var app: String
        var bundle: String
        var root: URL
    }

    static var defaultSources: [Source] {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return [
            Source(app: "Google Chrome", bundle: "com.google.Chrome", root: support.appendingPathComponent("Google/Chrome")),
            Source(app: "Brave Browser", bundle: "com.brave.Browser", root: support.appendingPathComponent("BraveSoftware/Brave-Browser")),
        ]
    }

    /// Chromium timestamps are microseconds since 1601-01-01 UTC.
    private static let epochOffset = 11_644_473_600.0

    let db: ActivityDB
    let privacy: PrivacyFilter
    let sources: [Source]
    let excludedProfiles: Set<String>
    private let scratch: URL
    private var problems = 0   // failures during the current pass (only touched from the importer's serial queue)

    init(db: ActivityDB, privacy: PrivacyFilter, sources: [Source] = BrowserHistoryImporter.defaultSources,
         excludedProfiles: [String] = [], scratch: URL? = nil) {
        self.db = db
        self.privacy = privacy
        self.sources = sources
        self.excludedProfiles = Set(excludedProfiles)
        self.scratch = scratch ?? FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Smol/history-clone", isDirectory: true)
    }

    /// Remembers the last problem and the last result in the store itself, so "why is browser history empty?"
    /// can be answered without a debugger. Folder names and error codes only, never titles or addresses.
    private func note(_ key: String, _ text: String) {
        NSLog("Smol: history: %@", text)
        db.setMeta(key, "\(Int(Date().timeIntervalSince1970))|\(text)")
    }

    struct Report {
        var profiles = 0
        var imported = 0
        var skippedByPrivacy = 0
        /// Time of the oldest visit stored in this pass (a first import reaches back days).
        var earliest: Double?
    }

    /// Imports visits newer than the stored cursor. On a profile's first import only the last
    /// `lookbackDays` are taken. With `advanceOnly`, cursors move to "now" and nothing is stored:
    /// used while tracking is paused/away, and after "forget", so those visits never enter the DB.
    @discardableResult
    func importNew(now: Double = Date().timeIntervalSince1970, lookbackDays: Double = 7, advanceOnly: Bool = false) -> Report {
        var report = Report()
        problems = 0
        for source in sources {
            for profile in profiles(in: source.root) where !excludedProfiles.contains(profile.lastPathComponent) {
                let key = "hist.\(source.bundle).\(profile.lastPathComponent)"
                let file = profile.appendingPathComponent("History")
                guard let stamp = modificationStamp(file) else {
                    problems += 1
                    note("hist.error", "cannot read \(source.app) / \(profile.lastPathComponent) (errno \(errno))")
                    continue
                }
                if !advanceOnly, db.meta(key + ".stamp") == stamp { report.profiles += 1; continue }  // unchanged since last import: readable, nothing new
                guard let clone = cloneHistory(of: file) else {
                    problems += 1
                    note("hist.error", "cannot copy \(source.app) / \(profile.lastPathComponent) (errno \(errno))")
                    continue
                }
                defer { try? FileManager.default.removeItem(at: clone.deletingLastPathComponent()) }

                let cursor = Int64(db.meta(key + ".cursor") ?? "") ?? 0
                let floor = (now - lookbackDays * 86_400 + Self.epochOffset) * 1_000_000
                guard let result = readVisits(clone, after: cursor, notBefore: floor, source: source, profile: profile.lastPathComponent,
                                              keepRows: !advanceOnly) else {
                    problems += 1
                    note("hist.error", "cannot open the copy of \(source.app) / \(profile.lastPathComponent)")
                    continue
                }
                if !advanceOnly {
                    db.insert(result.events)
                    report.imported += result.events.count
                    if let oldest = result.events.map(\.ts).min() { report.earliest = min(report.earliest ?? oldest, oldest) }
                }
                report.skippedByPrivacy += result.skipped
                report.profiles += 1
                if let last = result.lastID { db.setMeta(key + ".cursor", String(last)) }
                db.setMeta(key + ".stamp", stamp)
            }
        }
        if problems == 0 { db.setMeta("hist.error", "") }   // a clean pass clears the last problem
        note("hist.status", "\(report.profiles) profile(s) read, \(report.imported) visit(s) stored, \(report.skippedByPrivacy) dropped by privacy\(advanceOnly ? " (away: bookmarks only)" : "")")
        return report
    }

    /// Moves every profile's cursor to the newest visit without storing anything.
    func skipToLatest() { importNew(advanceOnly: true) }

    // MARK: Files

    private func profiles(in root: URL) -> [URL] {
        let names: [String]
        do { names = try FileManager.default.contentsOfDirectory(atPath: root.path) } catch {
            // Not installed is normal; a permission problem is worth knowing about. Folder name only, no contents.
            if (error as NSError).code != NSFileReadNoSuchFileError {
                problems += 1
                note("hist.error", "cannot list \(root.lastPathComponent): \((error as NSError).localizedDescription)")
            }
            return []
        }
        return names.filter { $0 == "Default" || $0.range(of: #"^Profile \d+$"#, options: .regularExpression) != nil }
            .sorted().map { root.appendingPathComponent($0, isDirectory: true) }
    }

    private func modificationStamp(_ file: URL) -> String? {
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: file.path),
              let m = attrs[.modificationDate] as? Date else { return nil }
        var latest = m.timeIntervalSince1970
        let journal = file.deletingLastPathComponent().appendingPathComponent("History-journal")
        if let j = (try? FileManager.default.attributesOfItem(atPath: journal.path))?[.modificationDate] as? Date {
            latest = max(latest, j.timeIntervalSince1970)
        }
        return String(format: "%.3f", latest)
    }

    /// Clones History (+ its journal) into a private scratch folder. Returns the clone's path.
    private func cloneHistory(of file: URL) -> URL? {
        let dir = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard (try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])) != nil else { return nil }
        let target = dir.appendingPathComponent("History")
        guard copyfile(file.path, target.path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE)) == 0 else {
            try? FileManager.default.removeItem(at: dir)
            return nil
        }
        let journal = file.deletingLastPathComponent().appendingPathComponent("History-journal")
        if FileManager.default.fileExists(atPath: journal.path) {
            _ = copyfile(journal.path, dir.appendingPathComponent("History-journal").path, nil, copyfile_flags_t(COPYFILE_ALL | COPYFILE_CLONE))
        }
        return target
    }

    // MARK: Reading

    private struct ReadResult {
        var events: [ActivityEvent] = []
        var skipped = 0
        var lastID: Int64?
    }

    private func readVisits(_ file: URL, after cursor: Int64, notBefore floor: Double, source: Source,
                            profile: String, keepRows: Bool) -> ReadResult? {
        var handle: OpaquePointer?
        // Read-write on our private clone so SQLite can roll back a hot journal.
        guard sqlite3_open_v2(file.path, &handle, SQLITE_OPEN_READWRITE, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            return nil
        }
        defer { sqlite3_close(handle) }

        let sql = """
        SELECT v.id, v.visit_time, v.visit_duration, v.transition, u.url, u.title
        FROM visits v JOIN urls u ON u.id = v.url
        WHERE v.id > ?1 AND v.visit_time >= ?2
        ORDER BY v.id LIMIT 2000
        """
        var out = ReadResult()
        var after = cursor
        while true {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return nil }
            sqlite3_bind_int64(stmt, 1, after)
            sqlite3_bind_double(stmt, 2, floor)
            var rows = 0
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows += 1
                let id = sqlite3_column_int64(stmt, 0)
                after = id
                out.lastID = id
                guard keepRows else { continue }
                let transition = Int(sqlite3_column_int64(stmt, 3)) & 0xFF
                if transition == 3 || transition == 4 { continue }  // embedded frames, not pages the user visited
                guard let rawURL = sqlite3_column_text(stmt, 4).map({ String(cString: $0) }),
                      let url = privacy.sanitizeURL(rawURL) else { out.skipped += 1; continue }
                let micros = sqlite3_column_double(stmt, 1)
                let title = sqlite3_column_text(stmt, 5).map { String(cString: $0) }.flatMap { privacy.sanitizeTitle($0) }
                let seconds = sqlite3_column_double(stmt, 2) / 1_000_000
                out.events.append(ActivityEvent(
                    ts: micros / 1_000_000 - Self.epochOffset, kind: "browser_visit", app: source.app, bundle: source.bundle,
                    title: title, url: url, detail: seconds >= 5 ? "stayed \(Fmt.duration(seconds))" : nil,
                    source: "history:\(profile)"))
            }
            sqlite3_finalize(stmt)
            if rows < 2000 { break }
        }
        return out
    }
}
