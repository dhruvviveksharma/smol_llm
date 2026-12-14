import AppKit
import Carbon.HIToolbox
import Foundation
import SQLite3

/// `Smol --selftest-memory`: offline checks for the recall layer. Needs no permissions,
/// no model and no GUI; it builds a throwaway DB in a temp folder and deletes it afterwards.
enum MemorySelfTest {
    @MainActor
    static func run() -> Int32 {
        var passed = 0
        var failed = 0
        func check(_ name: String, _ ok: Bool, _ detail: @autoclosure () -> String = "") {
            if ok { passed += 1; print("PASS  \(name)") } else {
                failed += 1
                print("FAIL  \(name)\(detail().isEmpty ? "" : "  -> \(detail())")")
            }
        }

        // MARK: Store
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("smol-memtest-\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("memory.sqlite")
        guard let db = try? ActivityDB(url: dbURL) else {
            print("FAIL  open database"); return 1
        }
        let mode = (try? FileManager.default.attributesOfItem(atPath: dbURL.path)[.posixPermissions] as? Int) ?? 0
        check("database file is owner-only (0600)", mode == 0o600, String(mode, radix: 8))

        let now = Date().timeIntervalSince1970
        let base = now - 7_200
        let prTitle = "Fix auth token refresh · Pull Request #482 · acme/api"
        for offset in [0.0, 600, 1200] {
            db.insert(ActivityEvent(ts: base + offset, kind: "browser_visit", app: "Google Chrome",
                                    title: prTitle, url: "github.com/acme/api/pull/482", source: "test"))
        }
        db.insert(ActivityEvent(ts: base + 300, kind: "browser_visit", app: "Google Chrome",
                                title: "Hacker News", url: "news.ycombinator.com"))
        db.insert(ActivityEvent(ts: base + 900, kind: "shell", app: "Ghostty", project: "api",
                                detail: "pytest tests/test_auth.py -x"))
        db.insert(ActivityEvent(ts: base + 1500, kind: "focus", app: "Xcode", title: "AppDelegate.swift — Smol"))
        db.insert(ActivityEvent(ts: base + 1600, kind: "focus", app: "Finder"))  // no text: not indexed

        let pr = db.search("what pull request was I reading", limit: 5)
        check("FTS finds the PR page by natural-language question",
              pr.first?.title == prTitle, pr.first?.title ?? "nil")
        check("repeat sightings collapse into one hit with a count and a span",
              pr.first?.count == 3 && pr.first?.firstTs == base && pr.first?.lastTs == base + 1200,
              "count=\(pr.first?.count ?? -1)")
        check("a hit for a different page does not outrank the right one", pr.first?.url == "github.com/acme/api/pull/482")
        check("shell commands are searchable", db.search("pytest").first?.kind == "shell")
        check("URL text is searchable (path segment 'pull')", db.search("pull").contains { $0.url?.contains("pull/482") == true })
        check("stemming + prefix: 'requests' finds 'Request'", db.search("requests").first?.title == prTitle)
        check("app filter excludes other apps", db.search("pull request", app: "ghostty").isEmpty)
        check("app filter matches case-insensitively by substring", db.search("pull request", app: "chrome").count == 1)
        check("time filter excludes later windows", db.search("pull request", from: base + 10_000).isEmpty)
        check("time filter is half-open [from,to)", db.search("pytest", from: base + 900, to: base + 901).count == 1
              && db.search("pytest", from: base + 901, to: base + 1000).isEmpty)
        check("stopword-only query returns nothing instead of failing", db.search("what was the I").isEmpty)
        let before = db.count("events")
        _ = db.search("\"; DROP TABLE events; --")
        _ = db.search("foo AND (bar OR NEAR( \" ' * ^")
        check("hostile FTS/SQL text in a query is harmless", db.count("events") == before && before == 7)
        check("short forms expand: 'PR' finds 'Pull Request'", db.search("PR").first?.title == prTitle)
        check("kind words are searchable: 'command' finds the shell command", db.search("command").first?.kind == "shell")
        // PR x3 + Hacker News + shell + Xcode + the bare Finder focus (the app name is searchable).
        check("every searchable event is indexed", db.count("events_fts") == 7, "fts rows=\(db.count("events_fts"))")
        check("an app with no window title is findable by name", db.search("finder").first?.app == "Finder")

        // Range edges: from inclusive, to exclusive. (Realistic timestamps: prune must not touch them.)
        let e0 = now - 100_000
        for offset in [0.0, 500, 1_000] { db.insert(ActivityEvent(ts: e0 + offset, kind: "edge")) }
        let edge = db.events(from: e0, to: e0 + 1_000, kinds: ["edge"]).map { $0.ts - e0 }
        check("events(from,to) is [from,to)", edge == [0, 500], "\(edge)")

        // Sessions
        let sb = now - 50_000
        let far0 = now - 10_000
        let s1 = ActivitySession(start: sb, end: sb + 600, app: "Xcode", label: "Smol")
        let s2 = ActivitySession(start: sb + 600, end: sb + 1_000, app: "Ghostty", label: "api")
        let far = ActivitySession(start: far0, end: far0 + 100, app: "Notes", label: "todo")
        db.replaceSessions(from: sb, to: sb + 1_000, with: [s1, s2])
        db.replaceSessions(from: far0, to: far0 + 1_000, with: [far])
        check("sessions round-trip", db.sessions(from: sb - 1_000, to: sb + 2_000).count == 2)
        db.replaceSessions(from: sb, to: sb + 1_000, with: [s1])
        check("replaceSessions only replaces its window",
              db.sessions(from: sb - 1_000, to: sb + 2_000).count == 1
                  && db.sessions(from: far0 - 1_000, to: far0 + 2_000).count == 1)
        check("session app filter", db.sessions(from: sb - 1_000, to: now, app: "note").first?.app == "Notes")

        // Summaries
        db.insertSummary(start: base, end: base + 3_600, text: "Debugged the auth token refresh bug in the api repo.", model: "test")
        check("summary is searchable", db.searchSummaries("token refresh").count == 1)
        db.insertSummary(start: base, end: base + 3_600, text: "Reviewed deployment dashboards.", model: "test")
        check("re-summarising a window replaces the old summary",
              db.count("summaries") == 1 && db.searchSummaries("token refresh").isEmpty
                  && db.searchSummaries("deployment").count == 1)

        // Meta
        db.setMeta("chrome.cursor", "41"); db.setMeta("chrome.cursor", "42")
        check("meta upsert", db.meta("chrome.cursor") == "42" && db.meta("missing") == nil)

        // Retention
        let day = 86_400.0
        db.insert(ActivityEvent(ts: now - 31 * day, kind: "focus", app: "Old", title: "ancient zebra"))
        db.insert(ActivityEvent(ts: now - 1 * day, kind: "focus", app: "New", title: "recent zebra"))
        db.replaceSessions(from: now - 401 * day, to: now - 399 * day,
                           with: [ActivitySession(start: now - 400 * day, end: now - 400 * day + 60, app: "Old")])
        db.replaceSessions(from: now - 11 * day, to: now - 9 * day,
                           with: [ActivitySession(start: now - 10 * day, end: now - 10 * day + 60, app: "New")])
        db.insertSummary(start: now - 400 * day, end: now - 400 * day + 60, text: "old summary zebra", model: nil)
        db.insertSummary(start: now - 10 * day, end: now - 10 * day + 60, text: "new summary zebra", model: nil)
        check("before prune both zebra events are found", db.search("zebra").count == 2)
        let removed = db.prune(now: now)
        check("prune removes raw events > 30 days, sessions/summaries > 1 year",
              removed.events == 1 && removed.sessions == 1 && removed.summaries == 1, "\(removed)")
        check("pruned events leave the search index too",
              db.search("zebra").map(\.title) == ["recent zebra"], "\(db.search("zebra").map { $0.title ?? "" })")
        check("pruned summaries leave the summary index",
              db.searchSummaries("zebra").map(\.text) == ["new summary zebra"])

        // Forget
        let t = now
        db.insert(ActivityEvent(ts: t - 300, kind: "focus", app: "Recent", title: "quokka alpha"))
        db.insert(ActivityEvent(ts: t - 1_200, kind: "focus", app: "Older", title: "quokka beta"))
        db.replaceSessions(from: t - 4_000, to: t, with: [ActivitySession(start: t - 3_000, end: t - 100, app: "Span")])
        db.insertSummary(start: t - 3_600, end: t - 60, text: "quokka summary", model: nil)
        db.forget(since: t - 900)
        check("forget removes events after the cutoff, keeps earlier ones",
              db.search("quokka").map(\.title) == ["quokka beta"], "\(db.search("quokka").map { $0.title ?? "" })")
        check("forget clips a session that straddles the cutoff",
              db.sessions(from: t - 4_000, to: t + 1).first?.end == t - 900)
        check("forget deletes summaries covering the forgotten window", db.searchSummaries("quokka").isEmpty)

        // MARK: Privacy
        let p = PrivacyFilter()
        check("password manager bundle excluded", p.verdict(bundle: "com.1password.1password", appName: nil, title: nil, url: nil) != .allow)
        check("bundle match is case-insensitive", p.verdict(bundle: "COM.BITWARDEN.DESKTOP", appName: nil, title: nil, url: nil) != .allow)
        check("app-name fallback excludes unbundled password managers", p.verdict(bundle: nil, appName: "1Password 7", title: nil, url: nil) != .allow)
        check("Smol itself is not recorded", p.verdict(bundle: "local.smol.assistant", appName: nil, title: nil, url: nil) != .allow)
        for title in ["Reddit - Google Chrome (Incognito)", "Start Page — Private Browsing — Safari", "New InPrivate tab", "Notes (Private)"] {
            check("private window excluded: \(title)", p.verdict(bundle: nil, appName: nil, title: title, url: nil) != .allow)
        }
        check("ordinary title containing 'Private' is allowed", p.verdict(bundle: nil, appName: nil, title: "Private repository settings", url: nil) == .allow)
        check("banking domain excluded (incl. subdomain)", p.verdict(bundle: nil, appName: nil, title: nil, url: "https://secure.bankofamerica.com/login") != .allow
              && p.verdict(bundle: nil, appName: nil, title: nil, url: "https://www.chase.com/personal") != .allow)
        check("look-alike domains are NOT excluded", p.verdict(bundle: nil, appName: nil, title: nil, url: "https://notchase.com/") == .allow
              && p.verdict(bundle: nil, appName: nil, title: nil, url: "https://chase.com.evil.example/") == .allow)
        check("normal site allowed", p.verdict(bundle: "com.google.Chrome", appName: "Google Chrome", title: "Home", url: "https://github.com/x") == .allow)

        check("URL keeps host+path only, drops query/fragment/credentials",
              p.sanitizeURL("https://user:pw@GitHub.com/acme/api/pull/482?token=abc&x=1#files") == "github.com/acme/api/pull/482")
        check("opaque path segments are blanked",
              p.sanitizeURL("https://example.com/reset/0a1b2c3d4e5f60718293a4b5c6d7e8f90a1b2c3d?x=1") == "example.com/reset/…")
        check("Google Docs ids are blanked, words kept",
              p.sanitizeURL("https://docs.google.com/document/d/1AbCdEfGhIjKlMnOpQrStUvWxYz0123456789abcdef/edit") == "docs.google.com/document/d/…/edit")
        check("localhost port preserved", p.sanitizeURL("http://localhost:3000/dash?x=1") == "localhost:3000/dash")
        check("non-http URLs dropped", p.sanitizeURL("file:///Users/x/secret.txt") == nil && p.sanitizeURL("chrome://settings") == nil)
        check("denylisted domain URL dropped", p.sanitizeURL("https://chase.com/x") == nil)

        let cmdCases: [(String, String, Bool)] = [
            ("curl -H 'Authorization: Bearer abc123def456' https://api.x.com", "abc123def456", true),
            ("deploy --token s3cr3tvalue --env prod", "s3cr3tvalue", true),
            ("mysql -u root --password hunter2", "hunter2", true),
            ("OPENAI_API_KEY=sk-abcdefghijklmnopqrstuvwxyz1234 python run.py", "sk-abcdefghij", true),
            ("git clone https://user:hunter3@github.com/a/b.git", "hunter3", true),
            ("echo ghp_abcdefghijklmnopqrstuvwxyz0123456789", "ghp_abcdefghij", true),
        ]
        for (cmd, secret, _) in cmdCases {
            let out = p.sanitizeCommand(cmd) ?? ""
            check("command secret redacted: \(cmd.prefix(34))…", !out.contains(secret) && out.contains("<redacted>"), out)
        }
        check("redaction keeps the rest of the command", p.sanitizeCommand("deploy --token s3cr3tvalue --env prod") == "deploy --token <redacted> --env prod")
        check("normal command untouched",
              p.sanitizeCommand("git commit -m 'fix auth refresh' && pytest -x tests/test_auth.py") == "git commit -m 'fix auth refresh' && pytest -x tests/test_auth.py")
        check("long path untouched",
              p.sanitizeCommand("ls ~/Downloads/Projects/smol_llm/app/Sources/Smol/Activity/ActivityDB.swift") == "ls ~/Downloads/Projects/smol_llm/app/Sources/Smol/Activity/ActivityDB.swift")
        check("leading-space command not recorded", p.sanitizeCommand(" ls") == nil)
        check("secret-handling commands not recorded", p.sanitizeCommand("export FOO=1") == nil && p.sanitizeCommand("pass show email") == nil && p.sanitizeCommand("   ") == nil)
        check("tokens in window titles are redacted",
              p.sanitizeTitle("Token: ghp_abcdefghijklmnopqrstuvwxyz0123456789 - Notes") == "Token: <redacted> - Notes")
        let home = NSHomeDirectory()
        check("home folder abbreviated", p.sanitizePath(home + "/Downloads/Projects/smol_llm") == "~/Downloads/Projects/smol_llm")
        check("credential paths dropped", p.sanitizePath(home + "/.ssh/id_ed25519") == nil && p.sanitizePath(home + "/.aws/credentials") == nil)

        var extra = PrivacyConfig()
        extra.extraExcludedBundles = ["com.acme.Bank"]
        extra.extraDomainDenylist = ["mybank.example"]
        extra.extraTitlePatterns = ["secret project"]
        let p2 = PrivacyFilter(config: extra)
        check("user additions apply", p2.verdict(bundle: "com.acme.bank", appName: nil, title: nil, url: nil) != .allow
              && p2.verdict(bundle: nil, appName: nil, title: nil, url: "https://app.mybank.example/") != .allow
              && p2.verdict(bundle: nil, appName: nil, title: "Notes: Secret Project plan", url: nil) != .allow)
        check("built-in defaults still apply alongside user additions",
              p2.verdict(bundle: "com.1password.1password", appName: nil, title: nil, url: nil) != .allow)
        let sparse = try? JSONDecoder().decode(PrivacyConfig.self, from: Data(#"{"watchedRoots":["~/x"],"unknown":1}"#.utf8))
        check("privacy.json with missing/unknown keys still loads", sparse?.extraDomainDenylist == [] && sparse?.watchedRoots == ["~/x"])

        // MARK: Sessionizer (pure)
        let t0 = 1_000_000.0
        var nextId: Int64 = 0
        func ev(_ dt: Double, _ kind: String, app: String? = nil, title: String? = nil, detail: String? = nil) -> ActivityEvent {
            nextId += 1
            return ActivityEvent(id: nextId, ts: t0 + dt, kind: kind, app: app, title: title, detail: detail)
        }
        let stream: [ActivityEvent] = [
            ev(0, "focus", app: "Xcode"),
            ev(600, "focus", app: "Chrome"),
            ev(700, "browser_visit", app: "Chrome", title: "PR #482"),
            ev(900, "focus", app: "Slack"),
            ev(903, "focus", app: "Chrome"),               // Slack was a 3 s flicker
            ev(1500, "away_start", detail: "idle"),
            ev(1600, "focus", app: "Finder"),               // happens while away: ignored
            ev(2000, "away_end"),
            ev(2000, "focus", app: "Terminal"),
            ev(2100, "shell", detail: "pytest"),
            ev(2300, "excluded"),
            ev(2400, "focus", app: "Terminal"),
        ]
        let ss = Sessionizer.derive(events: stream, now: t0 + 3000)
        check("sessionizer: five sessions from the sample day", ss.count == 5, ss.map { "\($0.app ?? "?")[\(Int($0.start - t0)),\(Int($0.end - t0))]" }.joined(separator: " "))
        if ss.count == 5 {
            check("sessionizer: flicker dropped and neighbours merged", ss[1].app == "Chrome" && ss[1].start == t0 + 600 && ss[1].end == t0 + 1500)
            check("sessionizer: browser page attached to the Chrome session", ss[1].ctx?.contains("PR #482") == true, ss[1].ctx ?? "nil")
            check("sessionizer: command attached to the Terminal session", ss[2].ctx?.contains("pytest") == true, ss[2].ctx ?? "nil")
            check("sessionizer: nothing recorded while away (Finder ignored)", !ss.contains { $0.app == "Finder" })
            check("sessionizer: excluded stretch becomes a bare '(not recorded)' session",
                  ss[3].app == Sessionizer.unrecordedLabel && ss[3].ctx == nil && ss[3].end - ss[3].start == 100)
            check("sessionizer: open session ends at 'now'", ss[4].end == t0 + 3000)
        }
        let lock = Sessionizer.derive(events: [ev(0, "focus", app: "A"), ev(100, "away_start", detail: "lock"), ev(130, "away_end"), ev(130, "focus", app: "A")], now: t0 + 400)
        check("sessionizer: never merges across a lock/idle gap even if short", lock.count == 2 && lock[0].end == t0 + 100 && lock[1].start == t0 + 130)
        let stillAway = Sessionizer.derive(events: [ev(0, "focus", app: "A"), ev(100, "away_start", detail: "sleep")], now: t0 + 9_000)
        check("sessionizer: still-away stream does not extend the last session to now", stillAway.count == 1 && stillAway[0].end == t0 + 100)
        let titles = Sessionizer.derive(events: [ev(0, "focus", app: "A", title: "x"), ev(100, "focus", app: "A", title: "y")], now: t0 + 300)
        check("sessionizer: different window titles are different sessions", titles.count == 2)

        // Incremental refresh against a real DB: earlier sessions are never rewritten.
        if let rdb = try? ActivityDB(url: dir.appendingPathComponent("refresh.sqlite")) {
            let b = now - 4_000
            rdb.insert(ActivityEvent(ts: b, kind: "focus", app: "X"))
            rdb.insert(ActivityEvent(ts: b + 1_000, kind: "focus", app: "Y"))
            Sessionizer.refresh(db: rdb, now: b + 1_500)
            let first = rdb.sessions(from: b - 10, to: b + 5_000)
            rdb.insert(ActivityEvent(ts: b + 2_000, kind: "focus", app: "Z"))
            Sessionizer.refresh(db: rdb, now: b + 2_500)
            let second = rdb.sessions(from: b - 10, to: b + 5_000)
            check("refresh: first pass sessions X, Y", first.map { $0.app } == ["X", "Y"], "\(first.map { $0.app ?? "" })")
            check("refresh: second pass adds Z and closes Y, leaving X untouched",
                  second.map { $0.app } == ["X", "Y", "Z"] && second[0].id == first[0].id
                      && second[1].end == b + 2_000 && second[2].end == b + 2_500,
                  "\(second.map { "\($0.app ?? "")#\($0.id)" })")
        } else { check("refresh: open scratch db", false) }

        // History-only stretches: browser visits that fall outside every tracked session.
        let hist: [ActivityEvent] = [
            ev(0, "browser_visit", app: "Google Chrome", title: "Alpha page"),
            ev(120, "browser_visit", app: "Google Chrome", title: "Bravo page"),
            ev(240, "browser_visit", app: "Google Chrome", title: "Charlie page"),
            ev(5_000, "browser_visit", app: "Google Chrome", title: "Delta page"),   // more than 15 min later: a new stretch
            ev(5_060, "browser_visit", app: "Brave Browser", title: "Echo page"),     // another browser: its own stretch
            ev(9_000, "focus", app: "Xcode"),
            ev(9_030, "browser_visit", app: "Google Chrome", title: "Foxtrot page"),  // inside a tracked session: belongs to it
            ev(9_400, "focus", app: "Slack"),
        ]
        let hs = Sessionizer.derive(events: hist, now: t0 + 10_000)
        let hOnly = hs.filter { $0.label == Sessionizer.historyLabel }
        check("sessionizer: untracked page visits become 'history only' stretches (Alpha-Charlie, Delta, Echo)",
              hOnly.count == 3 && hs.count == 5, hs.map { "\($0.app ?? "?")/\($0.label ?? "-")" }.joined(separator: " "))
        check("sessionizer: a stretch runs from its first visit to its last plus a minute",
              hOnly.first?.start == t0 && hOnly.first?.end == t0 + 240 + Sessionizer.historyTailSeconds)
        check("sessionizer: a stretch counts and lists its pages",
              hOnly.first?.ctx?.contains("3 page visits") == true && hOnly.first?.ctx?.contains("Alpha page; Bravo page; Charlie page") == true,
              hOnly.first?.ctx ?? "nil")
        check("sessionizer: a visit inside a tracked session stays with it and is not repeated as history",
              !hOnly.contains { $0.ctx?.contains("Foxtrot") == true } && hs.first { $0.app == "Xcode" }?.ctx?.contains("Foxtrot") == true)
        check("sessionizer: two browsers are two stretches, and sessions come back in time order",
              hOnly.map { $0.app ?? "" }.sorted() == ["Brave Browser", "Google Chrome", "Google Chrome"] && hs.map { $0.start } == hs.map { $0.start }.sorted())
        check("sessionizer: a lone visit still shows, as one minute", hOnly.contains { $0.app == "Brave Browser" && $0.end - $0.start == Sessionizer.historyTailSeconds && $0.ctx?.hasPrefix("1 page visit") == true })

        // Rebuild: refresh never touches old days, rebuild does (used once after the rules change, and after a history backfill).
        if let rb = try? ActivityDB(url: dir.appendingPathComponent("rebuild.sqlite")) {
            let old = now - 10 * 86_400
            rb.insert([ActivityEvent(ts: old, kind: "browser_visit", app: "Google Chrome", title: "Ten days ago"),
                       ActivityEvent(ts: old + 90, kind: "browser_visit", app: "Google Chrome", title: "Ten days ago again")])
            Sessionizer.refresh(db: rb, now: now)
            let viaRefresh = rb.sessions(from: 0, to: 1e12).count
            Sessionizer.rebuild(db: rb, now: now)
            let rebuilt = rb.sessions(from: 0, to: 1e12)
            Sessionizer.rebuild(db: rb, now: now)
            check("rebuild: re-derives an old day that refresh leaves alone", viaRefresh == 0 && rebuilt.count == 1 && rebuilt[0].label == Sessionizer.historyLabel,
                  "viaRefresh=\(viaRefresh) rebuilt=\(rebuilt.count)")
            check("rebuild: running it again changes nothing", rb.sessions(from: 0, to: 1e12).count == 1)
        } else { check("rebuild: open scratch db", false) }

        // MARK: Project resolver
        let tree = dir.resolvingSymlinksInPath().appendingPathComponent("tree")
        let fm = FileManager.default
        try? fm.createDirectory(at: tree.appendingPathComponent("Projects/alpha/src"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: tree.appendingPathComponent("other/repo/.git"), withIntermediateDirectories: true)
        try? fm.createDirectory(at: tree.appendingPathComponent("other/repo/lib"), withIntermediateDirectories: true)
        let resolver = ProjectResolver(roots: [tree.appendingPathComponent("Projects").path])
        check("project: first folder under a watched root", resolver.project(forPath: tree.path + "/Projects/alpha/src") == "alpha")
        check("project: the project folder itself", resolver.project(forPath: tree.path + "/Projects/alpha") == "alpha")
        check("project: the root itself is not a project", resolver.project(forPath: tree.path + "/Projects") == nil)
        check("project: falls back to the nearest .git folder", resolver.project(forPath: tree.path + "/other/repo/lib") == "repo")
        check("project: no project for / or home", resolver.project(forPath: "/") == nil && resolver.project(forPath: NSHomeDirectory()) == nil)
        check("project: protected folders outside watched roots are not probed",
              resolver.project(forPath: NSHomeDirectory() + "/Documents/SomethingPrivate/x") == nil
                  && ProjectResolver.isProtected(NSHomeDirectory() + "/Downloads/x") && !ProjectResolver.isProtected("/tmp/x"))

        // MARK: Tracker lifecycle (real queue, real pty child, injected clock/idle, isolated defaults)
        final class Box: @unchecked Sendable { var idle = 0.0 }
        let box = Box()
        let work = tree.appendingPathComponent("Projects/demo-project/sub")
        try? fm.createDirectory(at: work, withIntermediateDirectories: true)
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        helper.arguments = ["-I", "-c", "import os,pty,sys,time\npid,fd=pty.fork()\nif pid==0:\n    os.chdir(sys.argv[1]); os.execvp('sleep',['sleep','47'])\ntime.sleep(40)", work.path]
        helper.standardOutput = FileHandle.nullDevice
        helper.standardError = FileHandle.nullDevice
        let helperStarted = (try? helper.run()) != nil
        defer { if helper.isRunning { helper.terminate() } }   // only the process this test started
        Thread.sleep(forTimeInterval: 1.0)

        guard let tdb = try? ActivityDB(url: dir.appendingPathComponent("tracker.sqlite")) else {
            print("FAIL  open tracker db"); return 1
        }
        let suite = "smol.selftest.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        var cfg = PrivacyConfig()
        cfg.watchedRoots = [tree.appendingPathComponent("Projects").path]
        let tracker = ActivityTracker(db: tdb, privacy: PrivacyFilter(config: cfg), defaults: defaults, supportDir: dir.appendingPathComponent("support-main"))
        tracker.watchesFiles = false
        tracker.idleProvider = { box.idle }
        tracker.lockProvider = { false }   // the real session may be locked while this runs
        func allEvents() -> [ActivityEvent] { tdb.events(from: 0, to: 1e12) }
        func events(_ kind: String) -> [ActivityEvent] { allEvents().filter { $0.kind == kind } }

        tracker.start(); tracker.flush()
        check("tracker start: writes away_end and a first focus (or excluded) event",
              !events("away_end").isEmpty && (!events("focus").isEmpty || !events("excluded").isEmpty || NSWorkspace.shared.frontmostApplication == nil))

        // Pause: nothing is recorded, and the gap is marked.
        tracker.pause(for: 3_600); tracker.flush()
        check("pause: reported as paused, with a 'paused' gap marker", tracker.isPaused && events("away_start").contains { $0.detail == "paused" })
        let rowsPaused = tdb.count("events")
        tracker.sampleNow(now: Date().timeIntervalSince1970)
        tracker.focusNow(bundle: "com.apple.Safari", name: "Safari", ts: Date().timeIntervalSince1970)
        tracker.runTick(now: Date().timeIntervalSince1970)
        check("pause: no rows are written while paused (row count flat)", tdb.count("events") == rowsPaused, "\(rowsPaused) -> \(tdb.count("events"))")
        tracker.resume(); tracker.flush()
        check("resume: not paused, gap closed", !tracker.isPaused && events("away_end").count >= 2)

        // Process collection through the real kernel path.
        if helperStarted {
            let tNow = Date().timeIntervalSince1970
            tracker.sampleNow(now: tNow)
            // The machine may have real foreground commands too (e.g. the user's own `claude`): look only at ours.
            func ours() -> [ActivityEvent] { events("proc").filter { $0.title == "sleep 47" } }
            let procs = ours()
            check("process sampler: terminal command recorded once with project and folder",
                  procs.count == 1 && procs[0].title == "sleep 47" && procs[0].project == "demo-project"
                      && procs[0].path?.hasSuffix("demo-project/sub") == true,
                  procs.map { "\($0.title ?? "") project=\($0.project ?? "nil") path=\($0.path ?? "nil")" }.joined(separator: " ; "))
            tracker.sampleNow(now: tNow + 30)
            check("process sampler: an unchanged command is not re-recorded", ours().count == 1)
            check("process sampler: idle shells are never recorded", !allEvents().contains { ["zsh", "bash", "-zsh", "login"].contains($0.title ?? "") })
            helper.terminate(); helper.waitUntilExit()
            Thread.sleep(forTimeInterval: 0.4)
            tracker.sampleNow(now: tNow + 150)
            check("process sampler: end of a long-running command records how long it ran",
                  events("proc_end").contains { $0.title == "sleep 47" && ($0.detail ?? "").contains("min") })
            check("proc_end rows are not search-indexed (no duplicate hits)", tdb.search("sleep").count == 1, "\(tdb.search("sleep").count)")
        } else { check("process sampler: could not start the pty helper", false) }

        // Excluded apps leave a bare marker, not content.
        tracker.focusNow(bundle: "com.apple.Safari", name: "Safari", ts: Date().timeIntervalSince1970)  // known starting point, whatever is really in front
        let before1P = events("excluded").count
        tracker.focusNow(bundle: "com.1password.1password", name: "1Password", ts: Date().timeIntervalSince1970)
        tracker.focusNow(bundle: "com.bitwarden.desktop", name: "Bitwarden", ts: Date().timeIntervalSince1970)
        let excluded = events("excluded")
        check("excluded app: one bare marker, no app name or bundle stored",
              excluded.count == before1P + 1 && excluded.last?.app == nil && excluded.last?.bundle == nil)
        check("excluded app: its name never reaches the database",
              !allEvents().contains { ($0.app ?? "").lowercased().contains("password") || ($0.bundle ?? "").lowercased().contains("1password") })
        tracker.focusNow(bundle: "com.apple.Terminal", name: "Terminal", ts: Date().timeIntervalSince1970)
        check("normal app after an excluded one is recorded again", events("focus").last?.app == "Terminal")

        // Window titles and documents (Accessibility info is injected; the real API needs the app's permission).
        var clock = Date().timeIntervalSince1970
        func next() -> Double { clock += 0.01; return clock }
        func chrome(_ title: String) { tracker.focusNow(bundle: "com.google.Chrome", name: "Google Chrome", ts: next(), info: AXContext.Info(title: title)) }
        func titled(_ t: String) -> [ActivityEvent] { events("focus").filter { $0.title == t } }
        chrome("Inbox (3) - Gmail")
        let focusBefore = events("focus").count
        chrome("Inbox (4) - Gmail")
        check("title: an unread-count change is not a new segment", events("focus").count == focusBefore && titled("Inbox - Gmail").count == 1,
              "titles=\(events("focus").compactMap { $0.title })")
        chrome("Fix auth token refresh · Pull Request #482 · acme/api - Google Chrome")
        check("title: a new title in the same app is recorded", titled("Fix auth token refresh · Pull Request #482 · acme/api - Google Chrome").count == 1)
        chrome("Fix auth token refresh · Pull Request #482 · acme/api - Google Chrome")
        check("title: an unchanged title is not recorded twice", titled("Fix auth token refresh · Pull Request #482 · acme/api - Google Chrome").count == 1)
        let excludedBefore = events("excluded").count
        chrome("Quarterly layoffs plan - Google Chrome (Incognito)")
        check("title: a private window records only a bare excluded marker, never its title",
              events("excluded").count == excludedBefore + 1 && !allEvents().contains { ($0.title ?? "").contains("layoffs") })
        chrome("Docs - Google Chrome")
        check("title: recording resumes once the private window is gone", titled("Docs - Google Chrome").count == 1)
        let proj = tree.appendingPathComponent("Projects/demo-project")
        tracker.focusNow(bundle: "com.apple.dt.Xcode", name: "Xcode", ts: next(),
                         info: AXContext.Info(title: "main.swift — demo", documentPath: proj.appendingPathComponent("main.swift").path))
        let xcodeFocus = events("focus").first { $0.app == "Xcode" }
        check("document: path and project are recorded", xcodeFocus?.project == "demo-project" && xcodeFocus?.path?.hasSuffix("demo-project/main.swift") == true,
              "path=\(xcodeFocus?.path ?? "nil") project=\(xcodeFocus?.project ?? "nil")")
        let excludedBefore2 = events("excluded").count
        tracker.focusNow(bundle: "com.apple.TextEdit", name: "TextEdit", ts: next(),
                         info: AXContext.Info(title: "config", documentPath: NSHomeDirectory() + "/.ssh/config"))
        check("document: a credential file is not recorded, only a bare marker",
              events("excluded").count == excludedBefore2 + 1 && !allEvents().contains { ($0.path ?? "").contains(".ssh") || $0.app == "TextEdit" })
        tracker.focusNow(bundle: "com.apple.Terminal", name: "Terminal", ts: next())

        // Idle backdating.
        let idleNow = Date().timeIntervalSince1970
        box.idle = 600
        tracker.runTick(now: idleNow)
        let idleStart = events("away_start").first { $0.detail == "idle" }  // backdated, so not the latest by time
        check("idle: away_start is backdated to the last input", idleStart?.detail == "idle" && abs((idleStart?.ts ?? 0) - (idleNow - 600)) < 1)
        let rowsIdle = tdb.count("events")
        tracker.sampleNow(now: idleNow)
        tracker.focusNow(bundle: "com.apple.Safari", name: "Safari", ts: idleNow)
        check("idle: nothing is recorded while idle", tdb.count("events") == rowsIdle)
        box.idle = 2
        tracker.runTick(now: idleNow + 700)
        let idleEnd = events("away_end").last
        check("idle: returning closes the gap at the time of the first input",
              idleEnd?.detail == "idle" && abs((idleEnd?.ts ?? 0) - (idleNow + 698)) < 1, "\(idleEnd?.ts ?? 0) vs \(idleNow + 698)")

        // Forget.
        tracker.forget(minutes: 5); tracker.flush()
        check("forget: recent events are gone (including the process rows)", events("proc").isEmpty && events("proc_end").isEmpty)
        check("forget: the forgotten window is marked as a gap", events("away_start").contains { $0.detail == "forgotten" })
        check("forget: nothing from the window is searchable", tdb.search("sleep").isEmpty)

        // Clean stop, and recovery after a crash.
        tracker.stop()
        check("stop: writes a 'tracker-stopped' marker and a clean flag",
              events("away_start").last?.detail == "tracker-stopped" && tdb.meta("tracker.clean") == "1")
        let beat = now - 100
        tdb.setMeta("tracker.clean", "0"); tdb.setMeta("tracker.heartbeat", String(beat))
        let tracker2 = ActivityTracker(db: tdb, privacy: PrivacyFilter(config: cfg), defaults: defaults, supportDir: dir.appendingPathComponent("support-main"))
        tracker2.watchesFiles = false
        tracker2.idleProvider = { 0 }
        tracker2.lockProvider = { false }
        tracker2.start(); tracker2.flush()
        check("crash recovery: a hole is closed at the last heartbeat",
              events("away_start").contains { $0.detail == "tracker-not-running" && $0.ts == beat + 1 })
        tracker2.stop()

        // MARK: Browser history importer (fake Chromium profiles; never touches your real browser files)
        func chromiumTime(_ unix: Double) -> Int64 { Int64((unix + 11_644_473_600) * 1_000_000) }
        func sqlExec(_ file: URL, _ sql: String) {
            var h: OpaquePointer?
            if sqlite3_open(file.path, &h) == SQLITE_OK { sqlite3_exec(h, sql, nil, nil, nil) }
            sqlite3_close(h)
        }
        func q(_ s: String) -> String { "'" + s.replacingOccurrences(of: "'", with: "''") + "'" }
        func makeProfile(_ root: URL, _ name: String) -> URL {
            let dir = root.appendingPathComponent(name, isDirectory: true)
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("History")
            sqlExec(file, """
            CREATE TABLE urls(id INTEGER PRIMARY KEY AUTOINCREMENT, url LONGVARCHAR, title LONGVARCHAR, visit_count INTEGER DEFAULT 0 NOT NULL, typed_count INTEGER DEFAULT 0 NOT NULL, last_visit_time INTEGER NOT NULL, hidden INTEGER DEFAULT 0 NOT NULL);
            CREATE TABLE visits(id INTEGER PRIMARY KEY AUTOINCREMENT, url INTEGER NOT NULL, visit_time INTEGER NOT NULL, from_visit INTEGER, transition INTEGER DEFAULT 0 NOT NULL, segment_id INTEGER, visit_duration INTEGER DEFAULT 0 NOT NULL);
            """)
            return file
        }
        func addVisit(_ file: URL, url: String, title: String, at unix: Double, seconds: Double = 0, transition: Int = 0) {
            sqlExec(file, """
            INSERT INTO urls(url,title,visit_count,last_visit_time) VALUES(\(q(url)),\(q(title)),1,\(chromiumTime(unix)));
            INSERT INTO visits(url,visit_time,transition,visit_duration) VALUES(last_insert_rowid(),\(chromiumTime(unix)),\(transition),\(Int64(seconds * 1_000_000)));
            """)
        }
        let browserRoot = tree.appendingPathComponent("FakeChrome")
        let historyFile = makeProfile(browserRoot, "Default")
        let otherFile = makeProfile(browserRoot, "Profile 2")
        let nowT = Date().timeIntervalSince1970
        addVisit(historyFile, url: "https://github.com/acme/api/pull/482?token=SECRETVALUE&tab=files#diff", title: "Fix auth token refresh · Pull Request #482 · acme/api", at: nowT - 3_600, seconds: 120)
        addVisit(historyFile, url: "https://kubernetes.io/docs/concepts/workloads/", title: "Workloads | Kubernetes", at: nowT - 3_000, seconds: 2)
        addVisit(historyFile, url: "https://www.paypal.com/myaccount/summary", title: "PayPal Summary", at: nowT - 2_900)
        addVisit(historyFile, url: "https://ads.example.net/frame", title: "Ad frame", at: nowT - 2_800, transition: 3)
        addVisit(historyFile, url: "chrome://settings/passwords", title: "Passwords", at: nowT - 2_700)
        addVisit(historyFile, url: "https://old.example.org/page", title: "Older than the lookback", at: nowT - 30 * 86_400)
        addVisit(otherFile, url: "https://work.example.org/board", title: "Work board", at: nowT - 1_000)

        guard let bdb = try? ActivityDB(url: dir.appendingPathComponent("browser.sqlite")) else { print("FAIL  open browser db"); return 1 }
        let scratch = dir.appendingPathComponent("hist-scratch")
        let source = BrowserHistoryImporter.Source(app: "Google Chrome", bundle: "com.google.Chrome", root: browserRoot)
        let importer = BrowserHistoryImporter(db: bdb, privacy: PrivacyFilter(config: PrivacyConfig()), sources: [source],
                                              excludedProfiles: [], scratch: scratch)
        let r1 = importer.importNew(now: nowT)
        let visits = bdb.events(from: 0, to: 1e12, kinds: ["browser_visit"])
        check("history: both profiles are read", r1.profiles == 2, "profiles=\(r1.profiles)")
        check("history: real pages imported; subframe, chrome://, denylisted and too-old visits are not",
              r1.imported == 3 && visits.count == 3 && r1.skippedByPrivacy == 2, "imported=\(r1.imported) skipped=\(r1.skippedByPrivacy)")
        let prVisit = visits.first { ($0.title ?? "").contains("Pull Request #482") }
        check("history: URL is cut to host+path (query, token and fragment gone)",
              prVisit?.url == "github.com/acme/api/pull/482" && !visits.contains { ($0.url ?? "").contains("SECRET") || ($0.url ?? "").contains("?") })
        check("history: time is converted from the Chromium epoch", abs((prVisit?.ts ?? 0) - (nowT - 3_600)) < 1)
        check("history: dwell time kept only when meaningful", (prVisit?.detail ?? "").hasPrefix("stayed") && visits.first { ($0.url ?? "").contains("kubernetes") }?.detail == nil)
        check("history: the visit is searchable through the shared index", bdb.search("pull request 482").first?.kind == "browser_visit")
        check("history: PayPal never reaches the database", !bdb.events(from: 0, to: 1e12).contains { ($0.title ?? "").contains("PayPal") || ($0.url ?? "").contains("paypal") })
        check("history: the clone is removed after each import",
              ((try? fm.contentsOfDirectory(atPath: scratch.path)) ?? []).isEmpty)
        bdb.setMeta("hist.error", "\(Int(nowT))|cannot list Brave-Browser: you don't have permission")
        check("history: nothing changed, nothing re-imported", importer.importNew(now: nowT).imported == 0)
        check("history: unchanged profiles still count as read (so the menu doesn't cry wolf)", (bdb.meta("hist.status") ?? "").contains("|2 profile(s) read"), bdb.meta("hist.status") ?? "nil")
        check("history: a clean pass clears an old error", (bdb.meta("hist.error") ?? "x").isEmpty, bdb.meta("hist.error") ?? "nil")
        addVisit(historyFile, url: "https://docs.python.org/3/library/sqlite3.html", title: "sqlite3 — Python docs", at: nowT - 100)
        check("history: only the new visit is imported next time", importer.importNew(now: nowT).imported == 1)
        addVisit(historyFile, url: "https://example.org/while-paused", title: "Visited while tracking was away", at: nowT - 50)
        check("history: an 'away' pass moves forward without storing", importer.importNew(now: nowT, advanceOnly: true).imported == 0
              && importer.importNew(now: nowT).imported == 0
              && !bdb.events(from: 0, to: 1e12).contains { ($0.title ?? "").contains("while tracking was away") })

        // Rules that tighten later are re-applied to rows that are already stored.
        let oldPrivacy = PrivacyFilter(config: PrivacyConfig())
        check("privacy: base64-padded and key=value path segments are blanked",
              oldPrivacy.sanitizeURL("https://doc-0k.googleusercontent.com/viewer/secure/pdf/AbCdEfGhIjKl==/page")
                  == "doc-0k.googleusercontent.com/viewer/secure/pdf/…/page"
              && oldPrivacy.sanitizeURL("https://maps.google.com/maps/place/Cafe/data=!4m2!3m1!1s0x3063")
                  == "maps.google.com/maps/place/Cafe/…")
        check("privacy: Google sign-in on country domains is denied",
              oldPrivacy.sanitizeURL("https://accounts.google.com.sg/signin") == nil && oldPrivacy.sanitizeURL("https://accounts.google.co.uk/x") == nil
              && oldPrivacy.sanitizeURL("https://mail.google.com/mail/u/0/") == "mail.google.com/mail/u/0")
        if let sdb2 = try? ActivityDB(url: dir.appendingPathComponent("rescrub.sqlite")) {
            let t = Date().timeIntervalSince1970
            sdb2.insert(ActivityEvent(ts: t - 30, kind: "browser_visit", app: "Chrome", title: "Viewer", url: "doc-0k.googleusercontent.com/viewer/secure/pdf/AbCdEfGhIjKl==/page"))
            sdb2.insert(ActivityEvent(ts: t - 20, kind: "browser_visit", app: "Chrome", title: "Sign in", url: "accounts.google.com.sg/signin"))
            sdb2.insert(ActivityEvent(ts: t - 10, kind: "browser_visit", app: "Chrome", title: "Docs home", url: "docs.python.org/3/library"))
            let r = sdb2.rescrubURLs { oldPrivacy.sanitizeURL("https://" + $0) }
            let left = sdb2.events(from: 0, to: 1e12)
            check("rescrub: stored rows get the current rules (one cleaned, one removed, one untouched)",
                  r.changed == 1 && r.removed == 1 && left.count == 2
                  && left.contains { $0.url == "doc-0k.googleusercontent.com/viewer/secure/pdf/…/page" } && left.contains { $0.url == "docs.python.org/3/library" },
                  "changed=\(r.changed) removed=\(r.removed) left=\(left.compactMap { $0.url })")
            check("rescrub: the search index follows (old token gone, rows still findable)",
                  sdb2.search("AbCdEfGhIjKl").isEmpty && sdb2.search("signin").isEmpty && sdb2.search("viewer").first?.title == "Viewer")
            check("rescrub: running it again changes nothing", sdb2.rescrubURLs { oldPrivacy.sanitizeURL("https://" + $0) } == (0, 0))
        }

        guard let bdb2 = try? ActivityDB(url: dir.appendingPathComponent("browser2.sqlite")) else { print("FAIL  open browser db 2"); return 1 }
        let skipping = BrowserHistoryImporter(db: bdb2, privacy: PrivacyFilter(config: PrivacyConfig()), sources: [source],
                                              excludedProfiles: ["Profile 2"], scratch: scratch)
        skipping.importNew(now: nowT)
        check("history: an excluded profile is never read", !bdb2.events(from: 0, to: 1e12).contains { ($0.title ?? "") == "Work board" })

        // The tracker drives it: pause drops visits, forget drops visits that were already waiting.
        guard let bdb3 = try? ActivityDB(url: dir.appendingPathComponent("browser3.sqlite")) else { print("FAIL  open browser db 3"); return 1 }
        let suite3 = "smol.selftest.hist.\(UUID().uuidString)"
        let defaults3 = UserDefaults(suiteName: suite3)!
        defer { defaults3.removePersistentDomain(forName: suite3) }
        let imp3 = BrowserHistoryImporter(db: bdb3, privacy: PrivacyFilter(config: PrivacyConfig()), sources: [source],
                                          excludedProfiles: [], scratch: scratch)
        let t3 = ActivityTracker(db: bdb3, privacy: PrivacyFilter(config: PrivacyConfig()), defaults: defaults3, history: imp3, supportDir: dir.appendingPathComponent("support-hist"))
        t3.importHistoryNow(now: nowT)
        let baseline = bdb3.events(from: 0, to: 1e12, kinds: ["browser_visit"]).count
        check("tracker: first import brings in the recent visits", baseline >= 4, "visits=\(baseline)")
        check("tracker: a history backfill is folded into sessions straight away",
              bdb3.sessions(from: 0, to: 1e12).contains { $0.label == Sessionizer.historyLabel }, "sessions=\(bdb3.sessions(from: 0, to: 1e12).count)")
        t3.pause(for: 3_600); t3.flush()
        addVisit(historyFile, url: "https://example.org/during-pause", title: "Read during pause", at: nowT - 20)
        t3.importHistoryNow(now: nowT)
        t3.resume(); t3.flush()
        addVisit(historyFile, url: "https://example.org/after-resume", title: "Read after resume", at: nowT - 10)
        t3.importHistoryNow(now: nowT)
        let titlesNow = bdb3.events(from: 0, to: 1e12, kinds: ["browser_visit"]).compactMap { $0.title }
        check("tracker: visits made while paused are never stored", !titlesNow.contains("Read during pause"))
        check("tracker: visits after resuming are stored", titlesNow.contains("Read after resume"))
        addVisit(historyFile, url: "https://example.org/about-to-forget", title: "Read just before forgetting", at: nowT - 5)
        t3.forget(minutes: 15); t3.flush()
        t3.importHistoryNow(now: nowT)
        check("tracker: 'forget' also stops waiting visits from being imported afterwards",
              !bdb3.events(from: 0, to: 1e12, kinds: ["browser_visit"]).contains { $0.title == "Read just before forgetting" })

        // Menu notes about collectors that are not getting data
        let nowStamp = Int(Date().timeIntervalSince1970)
        bdb3.setMeta("hist.status", "\(nowStamp)|0 profile(s) read, 0 visit(s) stored, 0 dropped by privacy")
        bdb3.setMeta("hist.error", "\(nowStamp)|cannot list Brave-Browser: The file “Brave-Browser” couldn’t be opened because you don’t have permission to view it.")
        check("menu notes: a blocked browser folder is reported in plain words", t3.sourceProblems == ["Browser history: macOS is blocking access"], "\(t3.sourceProblems)")
        bdb3.setMeta("hist.status", "\(nowStamp)|6 profile(s) read, 20 visit(s) stored, 0 dropped by privacy")
        check("menu notes: nothing is reported once history is being read", t3.sourceProblems.isEmpty, "\(t3.sourceProblems)")
        bdb3.setMeta("hist.status", "\(nowStamp - 7_200)|0 profile(s) read, 0 visit(s) stored, 0 dropped by privacy")
        check("menu notes: a stale problem is not reported", t3.sourceProblems.isEmpty)

        // MARK: Shell hook, git commits, file changes (M4)
        check("files: ordinary project files are interesting",
              FileWatcher.isInteresting("/p/app/src/main.py") && FileWatcher.isInteresting("/p/app/README.md") && FileWatcher.isInteresting("/p/app/.gitignore"))
        let skippedPaths = ["/p/app/node_modules/x/index.js", "/p/app/.git/index", "/p/app/.build/release/Smol", "/p/app/.env",
                            "/p/app/.env.local", "/p/app/keys/server.pem", "/p/app/id_rsa", "/p/app/notes.swp", "/p/app/__pycache__/a.pyc"]
        check("files: dependency, build, editor and credential files are ignored", skippedPaths.allSatisfy { !FileWatcher.isInteresting($0) },
              "kept: \(skippedPaths.filter { FileWatcher.isInteresting($0) })")

        let parsed = ShellInbox.parse("1700000000.5\t1\t2300\t/p/app\tghostty\tpytest -x ⏎ tail\nnot a record\n1700000001\t0\t5\t\t\tgit status\n")
        check("shell inbox: parses well-formed lines and skips junk", parsed.count == 2 && parsed[0].exitCode == 1 && parsed[0].terminal == "ghostty"
              && parsed[1].cwd.isEmpty && parsed[1].command == "git status", "parsed=\(parsed)")
        check("shell inbox: trivial commands are noise, real ones are not",
              ShellInbox.isNoise("ls") && ShellInbox.isNoise("cd src") && !ShellInbox.isNoise("ls -la | grep foo") && !ShellInbox.isNoise("pytest -x"))

        // The real zsh hook, run in an interactive zsh with a throwaway $HOME.
        let hookPath = URL(fileURLWithPath: fm.currentDirectoryPath).appendingPathComponent("../memory/shell/smol-hook.zsh").standardized.path
        if fm.fileExists(atPath: hookPath), fm.isExecutableFile(atPath: "/bin/zsh") {
            let fakeHome = dir.appendingPathComponent("fakehome")
            let hookDir = fakeHome.appendingPathComponent("Library/Application Support/Smol")
            try? fm.createDirectory(at: hookDir, withIntermediateDirectories: true)
            func runZsh(_ script: String) {
                let z = Process()
                z.executableURL = URL(fileURLWithPath: "/bin/zsh")
                z.arguments = ["-f", "-i", "-c", script]
                z.environment = ["HOME": fakeHome.path, "PATH": "/usr/bin:/bin", "TERM_PROGRAM": "ghostty"]
                z.standardOutput = FileHandle.nullDevice
                z.standardError = FileHandle.nullDevice
                try? z.run()
                z.waitUntilExit()
            }
            let hookInbox = hookDir.appendingPathComponent("shell-inbox.tsv")
            let script = """
            source '\(hookPath)'
            cd /usr
            _smol_preexec 'pytest tests/test_auth.py -x'; (exit 3); _smol_precmd
            _smol_preexec ' echo leading space'; true; _smol_precmd
            _smol_preexec 'curl -H "Authorization: Bearer abc123" https://x.test'; true; _smol_precmd
            _smol_preexec 'export API_KEY=abc123'; true; _smol_precmd
            _smol_preexec 'make build'; true; _smol_precmd
            """
            // 1. flag file absent (Smol not running / paused): nothing is written at all
            runZsh(script)
            check("hook: writes nothing while Smol's flag file is absent", !fm.fileExists(atPath: hookInbox.path))
            // 2. flag present
            fm.createFile(atPath: hookDir.appendingPathComponent("shell-hook-enabled").path, contents: Data())
            runZsh(script)
            let raw = (try? String(contentsOf: hookInbox, encoding: .utf8)) ?? ""
            let hooked = ShellInbox.parse(raw)
            check("hook: records ordinary commands with exit status, folder and terminal",
                  hooked.count == 2 && hooked.first?.command == "pytest tests/test_auth.py -x" && hooked.first?.exitCode == 3
                  && hooked.first?.cwd == "/usr" && hooked.first?.terminal == "ghostty" && hooked.last?.command == "make build",
                  "raw=\(raw.debugDescription)")
            check("hook: leading-space and secret-looking commands never reach the file",
                  !raw.contains("leading space") && !raw.contains("abc123") && !raw.contains("Authorization"))
        } else {
            print("SKIP  hook tests (zsh or memory/shell/smol-hook.zsh not found from \(fm.currentDirectoryPath))")
        }

        // Ingest through a tracker (nothing is started: only the shell inbox is exercised)
        guard let sdb = try? ActivityDB(url: dir.appendingPathComponent("shell.sqlite")) else { print("FAIL  open shell db"); return 1 }
        let shellDir = dir.appendingPathComponent("support-shell")
        var scfg = PrivacyConfig()
        scfg.watchedRoots = [tree.appendingPathComponent("Projects").path]
        let st = ActivityTracker(db: sdb, privacy: PrivacyFilter(config: scfg), defaults: UserDefaults(suiteName: "smol.selftest.shell.\(UUID().uuidString)")!,
                                 supportDir: shellDir)
        st.idleProvider = { 0 }
        st.lockProvider = { false }
        st.watchesFiles = false
        let shellBox = ShellInbox(dir: shellDir)
        let tNow = Date().timeIntervalSince1970
        let demoDir = tree.appendingPathComponent("Projects/demo-project").path
        func tsv(_ ts: Double, _ rc: Int, _ cwd: String, _ term: String, _ cmd: String) -> String { "\(ts)\t\(rc)\t1200\t\(cwd)\t\(term)\t\(cmd)\n" }
        func writeInbox(_ text: String) {
            try? fm.createDirectory(at: shellDir, withIntermediateDirectories: true)
            try? text.write(to: shellBox.inbox, atomically: true, encoding: .utf8)
        }
        var batch = ""
        batch += tsv(tNow - 60, 1, demoDir, "ghostty", "pytest tests/test_auth.py -x")
        batch += tsv(tNow - 50, 0, demoDir, "ghostty", "ls")
        batch += tsv(tNow - 40, 0, demoDir, "Apple_Terminal", "curl -H \"Authorization: Bearer sk-live-ABCDEF123456\" https://api.test/v1")
        batch += tsv(tNow - 30, 0, demoDir, "ghostty", "export TOKEN=hunter2hunter2")
        batch += tsv(tNow - 20, 0, NSHomeDirectory() + "/.ssh", "ghostty", "vim config")
        batch += tsv(tNow + 600, 0, demoDir, "ghostty", "command from the future")
        batch += tsv(tNow - 7_200, 0, demoDir, "ghostty", "command from two hours ago")
        batch += tsv(tNow - 10, 0, demoDir, "vscode", "swift build -c release")
        writeInbox(batch)
        st.ingestShellNow(now: tNow)
        let shellRows = sdb.events(from: 0, to: 1e12, kinds: ["shell"])
        let cmds = shellRows.compactMap { $0.detail }
        check("shell ingest: real commands recorded, with app, folder, project and failure status",
              cmds.contains("pytest tests/test_auth.py -x") && cmds.contains("swift build -c release")
              && shellRows.first { $0.detail == "pytest tests/test_auth.py -x" }?.app == "Ghostty"
              && shellRows.first { $0.detail == "pytest tests/test_auth.py -x" }?.title == "failed (exit 1)"
              && shellRows.first { $0.detail == "pytest tests/test_auth.py -x" }?.project == "demo-project"
              && shellRows.first { $0.detail == "swift build -c release" }?.app == "VS Code",
              "cmds=\(cmds)")
        check("shell ingest: noise, exports, credential folders, future and stale commands are not stored",
              !cmds.contains("ls") && !cmds.contains { $0.contains("hunter2") || $0.contains("vim config") || $0.contains("future") || $0.contains("two hours") })
        check("shell ingest: a secret inside a command never reaches the database",
              !sdb.events(from: 0, to: 1e12).contains { ($0.detail ?? "").contains("sk-live") || ($0.title ?? "").contains("sk-live") })
        check("shell ingest: the failed command is findable as 'failed'", sdb.search("failed pytest").first?.detail == "pytest tests/test_auth.py -x")
        check("shell ingest: the inbox is deleted once read", !fm.fileExists(atPath: shellBox.inbox.path))

        st.pause(for: 3_600); st.flush()
        writeInbox(tsv(tNow - 5, 0, demoDir, "ghostty", "python while_paused.py"))
        st.ingestShellNow(now: tNow)
        check("shell ingest: nothing is recorded while paused, and the inbox is still emptied",
              !sdb.events(from: 0, to: 1e12, kinds: ["shell"]).contains { ($0.detail ?? "").contains("while_paused") } && !fm.fileExists(atPath: shellBox.inbox.path))
        check("shell flag: removed on pause", !fm.fileExists(atPath: shellBox.flag.path))
        st.resume(); st.flush()
        check("shell flag: back on resume, owner-only",
              fm.fileExists(atPath: shellBox.flag.path)
              && ((try? fm.attributesOfItem(atPath: shellBox.flag.path))?[.posixPermissions] as? NSNumber)?.intValue == 0o600)
        st.forget(minutes: 15); st.flush()
        writeInbox(tsv(tNow - 3, 0, demoDir, "ghostty", "python before_forget.py"))
        st.forget(minutes: 15); st.flush()
        check("shell: 'forget' also discards commands still waiting in the inbox", !fm.fileExists(atPath: shellBox.inbox.path))

        // Git commits in real (temporary) repositories
        let gitRoot = tree.appendingPathComponent("GitRoot")
        let repo = gitRoot.appendingPathComponent("gitdemo")
        let strangerRepo = tree.appendingPathComponent("Elsewhere/stranger")
        for r in [repo, strangerRepo] { try? fm.createDirectory(at: r, withIntermediateDirectories: true) }
        func git(_ at: URL, _ args: [String], date: Double? = nil) {
            let g = Process()
            g.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            g.arguments = ["-C", at.path] + args
            var env = ["PATH": "/usr/bin:/bin", "HOME": dir.path, "GIT_CONFIG_NOSYSTEM": "1", "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0"]
            if let date { env["GIT_AUTHOR_DATE"] = "\(Int(date)) +0000"; env["GIT_COMMITTER_DATE"] = "\(Int(date)) +0000" }
            g.environment = env
            g.standardOutput = FileHandle.nullDevice
            g.standardError = FileHandle.nullDevice
            try? g.run()
            g.waitUntilExit()
        }
        for r in [repo, strangerRepo] { git(r, ["init", "-q"]); git(r, ["config", "user.email", "me@example.com"]); git(r, ["config", "user.name", "Me"]) }
        git(repo, ["commit", "-q", "--allow-empty", "-m", "feat: add the widget"], date: tNow - 3_600)
        git(repo, ["commit", "-q", "--allow-empty", "-m", "chore: someone else's work", "--author=Other <other@example.com>"], date: tNow - 3_000)
        git(strangerRepo, ["commit", "-q", "--allow-empty", "-m", "commit in an unwatched folder"], date: tNow - 2_000)
        guard let gdb = try? ActivityDB(url: dir.appendingPathComponent("git.sqlite")) else { print("FAIL  open git db"); return 1 }
        var gcfg = PrivacyConfig()
        gcfg.watchedRoots = [gitRoot.path]
        let watcher = GitWatcher(db: gdb, privacy: PrivacyFilter(config: gcfg), roots: [gitRoot.path])
        check("git: repositories are found under the watched root only", watcher.repositories() == [repo.path], "repos=\(watcher.repositories())")
        let g1 = watcher.poll(now: tNow)
        let commits = gdb.events(from: 0, to: 1e12, kinds: ["git_commit"])
        check("git: only the user's own commit in a watched repo is recorded",
              g1.commits == 1 && commits.count == 1 && commits.first?.detail == "feat: add the widget", "commits=\(commits.compactMap { $0.detail })")
        check("git: commit time and project come from the repository",
              abs((commits.first?.ts ?? 0) - (tNow - 3_600)) < 2 && commits.first?.project == "gitdemo")
        check("git: the commit message is searchable", gdb.search("widget").first?.kind == "git_commit")
        check("git: nothing new, nothing re-imported", watcher.poll(now: tNow).commits == 0)
        git(repo, ["commit", "-q", "--allow-empty", "-m", "fix: second change"])
        check("git: a later commit is picked up exactly once", watcher.poll(now: Date().timeIntervalSince1970).commits == 1
              && watcher.poll(now: Date().timeIntervalSince1970).commits == 0)
        git(repo, ["commit", "-q", "--allow-empty", "-m", "wip: made while paused"])
        watcher.poll(now: Date().timeIntervalSince1970, advanceOnly: true)
        check("git: commits made while tracking was away are skipped, not stored later",
              watcher.poll(now: Date().timeIntervalSince1970 + 5).commits == 0
              && !gdb.events(from: 0, to: 1e12, kinds: ["git_commit"]).contains { ($0.detail ?? "").contains("paused") })

        // File changes: real FSEvents on a temp folder
        let watchRoot = tree.appendingPathComponent("Watched")
        let fproj = watchRoot.appendingPathComponent("proj")
        for sub in ["src", "node_modules/pkg", ".git"] { try? fm.createDirectory(at: fproj.appendingPathComponent(sub), withIntermediateDirectories: true) }
        guard let fdb = try? ActivityDB(url: dir.appendingPathComponent("files.sqlite")) else { print("FAIL  open files db"); return 1 }
        var fcfg = PrivacyConfig()
        fcfg.watchedRoots = [watchRoot.path]
        let ft = ActivityTracker(db: fdb, privacy: PrivacyFilter(config: fcfg), defaults: UserDefaults(suiteName: "smol.selftest.files.\(UUID().uuidString)")!,
                                 supportDir: dir.appendingPathComponent("support-files"))
        ft.idleProvider = { 0 }
        ft.lockProvider = { false }
        ft.fileWatchLatency = 0.3
        ft.start(); ft.flush()
        Thread.sleep(forTimeInterval: 0.8)
        func write(_ rel: String, _ text: String) { try? text.write(to: fproj.appendingPathComponent(rel), atomically: false, encoding: .utf8) }
        write("src/main.py", "print(1)")
        write("node_modules/pkg/index.js", "x")
        write(".git/HEAD", "ref")
        write(".env", "SECRET=1")
        write("server.pem", "key")
        Thread.sleep(forTimeInterval: 1.5)
        ft.flush()
        let changed = fdb.events(from: 0, to: 1e12, kinds: ["file_change"])
        let changedPaths = changed.compactMap { $0.path }
        check("fsevents: a project file edit is recorded with its project", changed.contains { ($0.path ?? "").hasSuffix("proj/src/main.py") && $0.project == "proj" },
              "paths=\(changedPaths)")
        check("fsevents: dependency, .git, .env and key files are never recorded",
              !changedPaths.contains { $0.contains("node_modules") || $0.contains(".git/") || $0.hasSuffix(".env") || $0.hasSuffix(".pem") }, "paths=\(changedPaths)")
        let beforeAgain = changed.count
        write("src/main.py", "print(2)")
        Thread.sleep(forTimeInterval: 1.0)
        ft.flush()
        check("fsevents: the same file within ten minutes is one row", fdb.events(from: 0, to: 1e12, kinds: ["file_change"]).count == beforeAgain)
        ft.pause(for: 3_600); ft.flush()
        write("src/other.py", "print(3)")
        Thread.sleep(forTimeInterval: 1.0)
        ft.flush()
        check("fsevents: nothing is recorded while paused", !fdb.events(from: 0, to: 1e12, kinds: ["file_change"]).contains { ($0.path ?? "").hasSuffix("other.py") })
        ft.stop()
        check("tracker: the shell flag is removed on a clean stop", !fm.fileExists(atPath: ShellInbox(dir: dir.appendingPathComponent("support-files")).flag.path))

        // MARK: Hotkey id filtering (synthetic Carbon events, no keyboard involved)
        _ = NSApplication.shared
        let allMods = UInt32(cmdKey | optionKey | controlKey | shiftKey)
        var firstCount = 0
        var secondCount = 0
        let k1 = HotKey(keyCode: 80, modifiers: allMods, id: 91) { firstCount += 1 }
        let k2 = HotKey(keyCode: 79, modifiers: allMods, id: 92) { secondCount += 1 }
        if k1 == nil || k2 == nil {
            check("two hotkeys can be registered", false, "k1=\(k1 != nil) k2=\(k2 != nil)")
        } else {
            func press(_ id: UInt32) {
                HotKey.simulatePress(id: id)
                RunLoop.main.run(until: Date().addingTimeInterval(0.25))
            }
            press(92)
            check("pressing hotkey 2 fires only hotkey 2", firstCount == 0 && secondCount == 1, "first=\(firstCount) second=\(secondCount)")
            press(91)
            check("pressing hotkey 1 fires only hotkey 1", firstCount == 1 && secondCount == 1, "first=\(firstCount) second=\(secondCount)")
            press(99)
            check("an unknown hotkey id fires nothing", firstCount == 1 && secondCount == 1)
        }
        _ = (k1, k2)

        print("\n\(passed) passed, \(failed) failed")
        return failed == 0 ? 0 : 1
    }
}
