import Foundation

/// Notices the user's own commits in the repositories under the watched project folders.
///
/// It reads commit metadata only (time + subject line), never file contents or diffs, runs plain
/// `git log` with optional locks off so it can't interfere with the user's own git commands, and
/// skips a repo whose reflog hasn't moved since the last look.
final class GitWatcher: @unchecked Sendable {
    let db: ActivityDB
    let privacy: PrivacyFilter
    let roots: [String]
    private let projects: ProjectResolver
    private let gitPath: String

    static let maxRepos = 200
    static let firstLookbackDays = 7.0
    static let timeoutSeconds = 6.0

    init(db: ActivityDB, privacy: PrivacyFilter, roots: [String], gitPath: String = "/usr/bin/git") {
        self.db = db
        self.privacy = privacy
        self.roots = roots
        self.projects = ProjectResolver(roots: roots)
        self.gitPath = gitPath
    }

    struct Report {
        var repos = 0
        var checked = 0
        var commits = 0
    }

    /// Finds repositories one or two levels below each watched root (`root/repo`, `root/org/repo`).
    /// Only these folders are listed, so protected folders outside the watched roots are never touched.
    func repositories() -> [String] {
        let fm = FileManager.default
        var found: [String] = []
        func isRepo(_ path: String) -> Bool { fm.fileExists(atPath: path + "/.git") }
        for root in roots {
            let level1: [String]
            do { level1 = try fm.contentsOfDirectory(atPath: root) } catch {
                // A missing folder is normal; a refused one is something the user can fix.
                if (error as NSError).code != NSFileReadNoSuchFileError {
                    db.setMeta("git.error", "\(Int(Date().timeIntervalSince1970))|cannot list \(URL(fileURLWithPath: root).lastPathComponent): \((error as NSError).localizedDescription)")
                }
                continue
            }
            if isRepo(root) { found.append(root) }
            for name in level1.sorted() where !name.hasPrefix(".") {
                let p = root + "/" + name
                var isDir: ObjCBool = false
                guard fm.fileExists(atPath: p, isDirectory: &isDir), isDir.boolValue else { continue }
                if isRepo(p) { found.append(p); continue }
                for sub in ((try? fm.contentsOfDirectory(atPath: p)) ?? []).sorted() where !sub.hasPrefix(".") {
                    let q = p + "/" + sub
                    if isRepo(q) { found.append(q) }
                    if found.count >= Self.maxRepos { return found }
                }
            }
        }
        return found
    }

    /// Imports commits newer than each repo's bookmark. With `advanceOnly` the bookmarks just move
    /// to "now" (used while tracking is paused or the user is away, and after "forget").
    @discardableResult
    func poll(now: Double = Date().timeIntervalSince1970, advanceOnly: Bool = false) -> Report {
        var report = Report()
        defer { db.setMeta("git.status", "\(Int(Date().timeIntervalSince1970))|\(report.repos) repo(s), \(report.commits) commit(s) stored") }
        for repo in repositories() {
            report.repos += 1
            guard privacy.sanitizePath(repo) != nil else { continue }       // never look inside credential folders
            let key = "git.\(repo)"
            let cursor = db.meta(key).flatMap(Double.init)

            // Cheap skip: the reflog only changes when something happened in the repo.
            if let cursor, let m = reflogTime(repo), m <= cursor, !advanceOnly { continue }
            if advanceOnly { db.setMeta(key, String(Int(now))); continue }

            report.checked += 1
            guard let email = run(["-C", repo, "config", "user.email"])?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !email.isEmpty else { db.setMeta(key, String(Int(now))); continue }
            let since = cursor.map { $0 + 1 } ?? (now - Self.firstLookbackDays * 86_400)
            guard let out = run(["-C", repo, "log", "--branches", "--no-merges", "--since=\(Int(since))",
                                 "--author=\(email)", "--fixed-strings", "-n", "100",
                                 "--format=%ct%x1f%s"]) else { continue }   // transient failure: try again next time

            var newest = cursor ?? 0
            let project = projects.project(forPath: repo) ?? URL(fileURLWithPath: repo).lastPathComponent
            for line in out.split(separator: "\n") {
                let f = line.split(separator: "\u{1f}", maxSplits: 1, omittingEmptySubsequences: false)
                guard f.count == 2, let ct = Double(f[0]), ct >= since else { continue }
                newest = max(newest, ct)
                guard let subject = privacy.sanitizeTitle(String(f[1])) else { continue }
                db.insert(ActivityEvent(ts: ct, kind: "git_commit", path: privacy.sanitizePath(repo), project: project,
                                        detail: subject, source: "git"))
                report.commits += 1
            }
            db.setMeta(key, String(Int(max(newest, cursor ?? 0, now - 1))))
        }
        return report
    }

    // MARK: Helpers

    private func reflogTime(_ repo: String) -> Double? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: repo + "/.git/logs/HEAD")
        return (attrs?[.modificationDate] as? Date)?.timeIntervalSince1970
    }

    /// Runs git with a hard timeout. nil on failure or timeout.
    private func run(_ arguments: [String]) -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: gitPath)
        p.arguments = arguments
        p.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory(), "LC_ALL": "C",
                         "GIT_TERMINAL_PROMPT": "0", "GIT_OPTIONAL_LOCKS": "0"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in done.signal() }
        do { try p.run() } catch { return nil }
        var data = Data()
        let reader = DispatchQueue(label: "smol.git-read")
        let readDone = DispatchSemaphore(value: 0)
        reader.async { data = pipe.fileHandleForReading.readDataToEndOfFile(); readDone.signal() }
        if done.wait(timeout: .now() + Self.timeoutSeconds) == .timedOut {
            p.terminate()
            _ = done.wait(timeout: .now() + 1)
            _ = readDone.wait(timeout: .now() + 1)
            return nil
        }
        readDone.wait()
        return p.terminationStatus == 0 ? String(decoding: data, as: UTF8.self) : nil
    }
}
