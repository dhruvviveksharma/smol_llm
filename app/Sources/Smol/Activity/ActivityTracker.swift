import AppKit
import CoreGraphics
import Foundation

/// Always-on, permission-free activity tracking: frontmost app, app launch/quit, idle / lock /
/// sleep, and what is running in each terminal tab. It never looks at the screen, the keyboard
/// or the clipboard.
///
/// All state lives on one serial queue. While the user is "away" (idle, locked, asleep, paused,
/// or the tracker not running) NOTHING is recorded except the gap markers themselves, so the
/// timeline has honest holes instead of being stretched across them.
final class ActivityTracker: @unchecked Sendable {
    static let idleThreshold = 300.0   // 5 min without input = away (backdated to the last input)
    static let idleReturn = 20.0       // input within this many seconds = back
    static let tickSeconds = 15.0
    static let pausedKey = "activityPausedUntil"

    private struct Tracked { var since: Double; var title: String; var project: String?; var recorded: Bool }

    let db: ActivityDB
    let privacy: PrivacyFilter
    private let projects: ProjectResolver
    private let defaults: UserDefaults
    private let queue = DispatchQueue(label: "smol.activity-tracker")

    private var timer: DispatchSourceTimer?
    private var tokens: [(NotificationCenter, NSObjectProtocol)] = []
    private var away = Set<String>()
    private var lastFocusKey: String?
    private var tracked: [String: Tracked] = [:]
    private var baselineTaken = false
    private var ticks = 0
    private var lastPrune = 0.0
    private var running = false
    private let history: BrowserHistoryImporter?
    private let git: GitWatcher
    private let shell: ShellInbox
    /// Slow collectors run on their own queues so they never delay the tracker, or each other: listing a
    /// protected folder can block until the user answers a macOS permission prompt.
    private let historyQueue = DispatchQueue(label: "smol.activity-history", qos: .utility)
    private let gitQueue = DispatchQueue(label: "smol.activity-git", qos: .utility)
    private var historyBusy = false
    private var gitBusy = false
    private var fileWatcher: FileWatcher?
    private var recentFiles: [String: Double] = [:]
    private var fileWindowStart = 0.0
    private var fileWindowCount = 0
    static let fileEventsPerWindow = 150     // per 10 minutes: a build or a checkout can touch thousands of files
    static let fileDedupeSeconds = 600.0

    /// Watch project folders for file changes. Tests switch this off or shorten the latency.
    var watchesFiles = true
    var fileWatchLatency = 5.0

    /// Seconds since the last keyboard/mouse input. Overridable for tests.
    var idleProvider: @Sendable () -> Double = { ActivityTracker.systemIdle() }
    /// Whether the screen is locked right now. Overridable for tests (they must not depend on the real session).
    var lockProvider: @Sendable () -> Bool = { ActivityTracker.screenLocked() }
    /// Called (on the main queue) when paused/away state changes, so the menu icon can follow.
    var onChange: (@Sendable () -> Void)?

    /// `supportDir` is where the shell hook's inbox and flag file live (explicit, so tests never touch the real one).
    init(db: ActivityDB, privacy: PrivacyFilter, defaults: UserDefaults = .standard, history: BrowserHistoryImporter? = nil,
         supportDir: URL) {
        self.db = db
        self.privacy = privacy
        self.defaults = defaults
        self.history = history
        self.shell = ShellInbox(dir: supportDir)
        self.git = GitWatcher(db: db, privacy: privacy, roots: privacy.watchedRoots)
        self.projects = ProjectResolver(roots: privacy.watchedRoots)
    }

    // MARK: Public state

    var pausedUntil: Date? {
        let t = defaults.double(forKey: Self.pausedKey)
        return t > Date().timeIntervalSince1970 ? Date(timeIntervalSince1970: t) : nil
    }
    var isPaused: Bool { pausedUntil != nil }

    /// Short, plain-language notes about collectors that are not getting data, for the menu. Empty = all fine.
    /// (Reads only the status the collectors keep in the store: folder names and error text, never content.)
    var sourceProblems: [String] {
        func recent(_ key: String, within seconds: Double = 1_800) -> String? {
            guard let raw = db.meta(key), let bar = raw.firstIndex(of: "|"), let ts = Double(raw[..<bar]),
                  Date().timeIntervalSince1970 - ts < seconds else { return nil }
            return String(raw[raw.index(after: bar)...])
        }
        var out: [String] = []
        if history != nil, let status = recent("hist.status"), status.hasPrefix("0 profile"), let err = recent("hist.error"),
           err.contains("permission") || err.contains("couldn’t be opened") || err.contains("couldn't be opened") {
            out.append("Browser history: macOS is blocking access")
        }
        if let err = recent("git.error"), err.contains("permission") || err.contains("couldn’t be opened") || err.contains("couldn't be opened") {
            out.append("Git commits: macOS is blocking a project folder")
        }
        return out
    }

    /// Human-readable state for the menu.
    var statusLine: String {
        if let until = pausedUntil {
            return until.timeIntervalSinceNow > 86_400 * 365
                ? "Activity tracking: paused"
                : "Activity tracking: paused until " + until.formatted(date: .omitted, time: .shortened)
        }
        let reasons = queue.sync { away }
        if reasons.contains("lock") || reasons.contains("sleep") { return "Activity tracking: screen locked / asleep" }
        if reasons.contains("idle") { return "Activity tracking: idle" }
        return "Activity tracking: on"
    }

    // MARK: Lifecycle

    func start() {
        queue.async { [self] in
            guard !running else { return }
            running = true
            let now = Date().timeIntervalSince1970

            // If the last run didn't stop cleanly, close the hole it left at its last heartbeat.
            if db.meta("tracker.clean") != "1", let beat = db.meta("tracker.heartbeat").flatMap(Double.init) {
                db.insert(ActivityEvent(ts: beat + 1, kind: "away_start", detail: "tracker-not-running", source: "tracker"))
            }
            db.setMeta("tracker.clean", "0")
            db.prune(now: now)
            lastPrune = now
            // Stored URLs are stored as host/path; give them the scheme back so the same rules can run on them again.
            db.rescrubURLs { [privacy] stored in privacy.sanitizeURL("https://" + stored) }
            // Session rules changed (history-only stretches): re-derive the old ones once.
            if db.meta("sessions.rev") != Sessionizer.rev {
                Sessionizer.rebuild(db: db, now: now)
                db.setMeta("sessions.rev", Sessionizer.rev)
            }

            registerObservers()

            if isPaused { enter("paused", ts: now) }
            if lockProvider() { enter("lock", ts: now) }
            if away.isEmpty {
                db.insert(ActivityEvent(ts: now, kind: "away_end", detail: "tracker-started", source: "tracker"))
                refocus(ts: now)
            }
            shell.setEnabled(!isPaused)
            startFileWatcher()
            scheduleHistoryImport(now: now)
            scheduleGitPoll(now: now)

            let t = DispatchSource.makeTimerSource(queue: queue)
            t.schedule(deadline: .now() + Self.tickSeconds, repeating: Self.tickSeconds, leeway: .seconds(5))
            t.setEventHandler { [weak self] in self?.tick(now: Date().timeIntervalSince1970) }
            t.resume()
            timer = t
        }
    }

    func stop() {
        queue.sync {
            guard running else { return }
            running = false
            timer?.cancel()
            timer = nil
            for (center, token) in tokens { center.removeObserver(token) }
            tokens.removeAll()
            fileWatcher?.stop()
            fileWatcher = nil
            let now = Date().timeIntervalSince1970
            ingestShell(now: now)
            shell.setEnabled(false)
            if away.isEmpty { db.insert(ActivityEvent(ts: now, kind: "away_start", detail: "tracker-stopped", source: "tracker")) }
            db.setMeta("tracker.clean", "1")
            Sessionizer.refresh(db: db, now: now)
        }
    }

    /// Blocks until everything queued so far has run (tests, and "refresh before answering").
    func flush() { queue.sync {} }

    // MARK: Pause / forget

    func pause(for seconds: TimeInterval?) {
        let until = seconds.map { Date().timeIntervalSince1970 + $0 } ?? 4_000_000_000
        defaults.set(until, forKey: Self.pausedKey)
        shell.setEnabled(false)
        queue.async { [self] in
            enter("paused", ts: Date().timeIntervalSince1970)
            notify()
        }
    }

    func resume() {
        defaults.removeObject(forKey: Self.pausedKey)
        queue.async { [self] in
            leave("paused", ts: Date().timeIntervalSince1970)
            notify()
        }
    }

    func togglePause() { isPaused ? resume() : pause(for: nil) }

    /// Deletes the last `minutes` of recorded activity and marks the window as a gap.
    func forget(minutes: Double) {
        queue.async { [self] in
            let now = Date().timeIntervalSince1970
            let since = now - minutes * 60
            historyQueue.sync {}  // let imports already in flight finish, so they can't write into the window we delete
            gitQueue.sync {}
            db.forget(since: since)
            shell.discard()
            historyQueue.async { [history] in history?.skipToLatest() }   // visits and commits in that window must not come back
            gitQueue.async { [git] in git.poll(advanceOnly: true) }
            db.insert(ActivityEvent(ts: since, kind: "away_start", detail: "forgotten", source: "tracker"))
            tracked.removeAll()
            baselineTaken = false
            if away.isEmpty {
                db.insert(ActivityEvent(ts: now, kind: "away_end", detail: "forget-finished", source: "tracker"))
                refocus(ts: now)
            }
            Sessionizer.refresh(db: db, now: now)
        }
    }

    /// Re-derive recent sessions now (used before answering a recall question).
    func refreshSessions() {
        queue.sync { Sessionizer.refresh(db: db, now: Date().timeIntervalSince1970) }
    }

    // MARK: Away bookkeeping (queue only)

    private func enter(_ reason: String, ts: Double) {
        if reason == "paused" { shell.setEnabled(false) }
        if away.isEmpty {
            db.insert(ActivityEvent(ts: ts, kind: "away_start", detail: reason, source: "tracker"))
        }
        away.insert(reason)
    }

    private func leave(_ reason: String, ts: Double) {
        guard away.remove(reason) != nil else { return }
        if reason == "paused" { shell.setEnabled(true) }
        if away.isEmpty {
            db.insert(ActivityEvent(ts: ts, kind: "away_end", detail: reason, source: "tracker"))
            refocus(ts: ts)
        }
    }

    private func notify() {
        guard let onChange else { return }
        DispatchQueue.main.async { onChange() }
    }

    // MARK: Recording (queue only)

    private func refocus(ts: Double) {
        lastFocusKey = nil
        if let app = NSWorkspace.shared.frontmostApplication {
            focusChanged(bundle: app.bundleIdentifier, name: app.localizedName, ts: ts, pid: app.processIdentifier)
        }
    }

    /// Records what is in front: the app, plus (when Accessibility is granted) the focused window's
    /// title and document. Called on every app switch and again each tick; it only writes when the
    /// app or the (normalized) title actually changed, so a tab switch in a browser starts a new
    /// segment without a flood of events.
    private func focusChanged(bundle: String?, name: String?, ts: Double, pid: pid_t? = nil, info injected: AXContext.Info? = nil) {
        guard away.isEmpty else { return }
        if let bundle, bundle == Bundle.main.bundleIdentifier { return }  // Smol's own UI is not activity

        // 1. App-level exclusion comes first, so a password manager's window is never even queried.
        if privacy.verdict(bundle: bundle, appName: name, title: nil, url: nil) != .allow {
            markExcluded(ts)
            return
        }

        // 2. Window-level detail. A private window or a credential file means "record nothing".
        let info = injected ?? pid.flatMap { AXContext.windowInfo(pid: $0) }
        let rawTitle = info?.title.flatMap { $0.isEmpty ? nil : $0 }
        if let rawTitle, privacy.verdict(bundle: bundle, appName: name, title: rawTitle, url: nil) != .allow {
            markExcluded(ts)
            return
        }
        var path: String?
        var project: String?
        if let doc = info?.documentPath {
            guard let safe = privacy.sanitizePath(doc) else { markExcluded(ts); return }
            path = safe
            project = projects.project(forPath: doc)
        }
        let title = rawTitle.flatMap { privacy.sanitizeTitle(AXContext.normalize($0)) }

        let key = (bundle ?? name ?? "?") + "|" + (title ?? "")
        if key == lastFocusKey { return }
        lastFocusKey = key
        db.insert(ActivityEvent(ts: ts, kind: "focus", app: name, bundle: bundle, title: title, path: path,
                                project: project, source: "focus"))
    }

    /// Store nothing about it, only that something unrecorded was in front.
    private func markExcluded(_ ts: Double) {
        if lastFocusKey != "!excluded" { db.insert(ActivityEvent(ts: ts, kind: "excluded", source: "focus")) }
        lastFocusKey = "!excluded"
    }

    /// Re-reads the frontmost window's title (cheap: one Accessibility call).
    private func pollFocusedWindow(now: Double) {
        guard away.isEmpty, let app = NSWorkspace.shared.frontmostApplication else { return }
        focusChanged(bundle: app.bundleIdentifier, name: app.localizedName, ts: now, pid: app.processIdentifier)
    }

    // MARK: Browser history (runs off the tracker queue)

    private func scheduleHistoryImport(now: Double) {
        guard let history, !historyBusy else { return }
        historyBusy = true
        // While away or paused the import only moves its bookmarks forward: those visits are never stored.
        let advanceOnly = !away.isEmpty
        historyQueue.async { [weak self] in
            let report = history.importNew(now: now, advanceOnly: advanceOnly)
            self?.queue.async {
                guard let self else { return }
                self.historyBusy = false
                // A backfill reaches further back than `refresh` re-derives: fold it into the old sessions.
                if let oldest = report.earliest, oldest < now - 900 { Sessionizer.rebuild(db: self.db, from: oldest) }
            }
        }
    }

    private func scheduleGitPoll(now: Double) {
        guard !gitBusy else { return }
        gitBusy = true
        let advanceOnly = !away.isEmpty
        gitQueue.async { [weak self] in
            guard let self else { return }
            self.git.poll(now: now, advanceOnly: advanceOnly)
            self.queue.async { self.gitBusy = false }
        }
    }

    // MARK: Shell hook and file changes (queue only)

    /// Reads what the opt-in zsh hook has written. Dropped entirely while away or paused.
    private func ingestShell(now: Double) {
        guard let text = shell.take(), away.isEmpty else { return }
        for e in ShellInbox.parse(text) {
            guard e.ts > now - 3_600, e.ts <= now + 60 else { continue }
            guard let command = privacy.sanitizeCommand(e.command), !ShellInbox.isNoise(command) else { continue }
            let hasFolder = !e.cwd.isEmpty
            if hasFolder, privacy.sanitizePath(e.cwd) == nil { continue }        // credential folders: record nothing
            let app = e.terminal.isEmpty ? nil : (ShellInbox.terminalNames[e.terminal] ?? privacy.sanitizeTitle(String(e.terminal.prefix(30))))
            db.insert(ActivityEvent(
                ts: e.ts, kind: "shell", app: app, title: e.exitCode == 0 ? nil : "failed (exit \(e.exitCode))",
                path: hasFolder ? privacy.sanitizePath(e.cwd) : nil, project: hasFolder ? projects.project(forPath: e.cwd) : nil,
                detail: command, source: "shell"))
        }
    }

    private func startFileWatcher() {
        guard watchesFiles, fileWatcher == nil else { return }
        let roots = privacy.watchedRoots.filter { FileManager.default.fileExists(atPath: $0) }
        guard !roots.isEmpty else { return }
        let w = FileWatcher(roots: roots, latency: fileWatchLatency, queue: queue) { [weak self] changes in
            self?.recordFileChanges(changes, now: Date().timeIntervalSince1970)
        }
        if w.start() { fileWatcher = w }
    }

    /// One row per file per ten minutes, and a cap per window, so a build or a branch switch can't flood the log.
    private func recordFileChanges(_ changes: [FileWatcher.Change], now: Double) {
        guard away.isEmpty else { return }
        if now - fileWindowStart > Self.fileDedupeSeconds { fileWindowStart = now; fileWindowCount = 0 }
        for c in changes {
            guard fileWindowCount < Self.fileEventsPerWindow else { break }
            if let last = recentFiles[c.path], now - last < Self.fileDedupeSeconds { continue }
            guard let safe = privacy.sanitizePath(c.path) else { continue }
            recentFiles[c.path] = now
            fileWindowCount += 1
            db.insert(ActivityEvent(ts: now, kind: "file_change", path: safe, project: projects.project(forPath: c.path),
                                    detail: c.kind, source: "fsevents"))
        }
        if recentFiles.count > 5_000 { recentFiles = recentFiles.filter { now - $0.value < Self.fileDedupeSeconds } }
    }

    private func appLifecycle(_ kind: String, _ app: NSRunningApplication?, ts: Double) {
        guard away.isEmpty, let app, app.activationPolicy == .regular else { return }
        if let b = app.bundleIdentifier, b == Bundle.main.bundleIdentifier { return }
        guard privacy.verdict(bundle: app.bundleIdentifier, appName: app.localizedName, title: nil, url: nil) == .allow else { return }
        db.insert(ActivityEvent(ts: ts, kind: kind, app: app.localizedName, bundle: app.bundleIdentifier, source: "workspace"))
    }

    // MARK: Periodic work (queue only)

    /// One timer tick. `internal` so tests can drive it with a fake clock and idle value.
    func tick(now: Double) {
        ticks += 1

        if away.contains("paused"), !isPaused { leave("paused", ts: now); notify() }

        let locked = lockProvider()
        if locked, !away.contains("lock") { enter("lock", ts: now) }
        if !locked, away.contains("lock") { leave("lock", ts: now) }

        let idle = idleProvider()
        if idle >= Self.idleThreshold {
            if !away.contains("idle") { enter("idle", ts: now - idle); notify() }
        } else if away.contains("idle"), idle < Self.idleReturn {
            leave("idle", ts: now - idle)
            notify()
        }

        pollFocusedWindow(now: now)
        ingestShell(now: now)
        if ticks % 2 == 0 { sampleProcesses(now: now) }
        if ticks % 20 == 0 { scheduleGitPoll(now: now) }     // every 5 minutes
        if ticks % 4 == 0 {
            scheduleHistoryImport(now: now)
            db.setMeta("tracker.heartbeat", String(now))
            Sessionizer.refresh(db: db, now: now)
        }
        if now - lastPrune > 86_400 {
            db.prune(now: now)
            lastPrune = now
        }
    }

    /// Records long-running foreground commands in terminal tabs: a `proc` event when one appears,
    /// a `proc_end` (with how long it ran) when it goes away. Short commands between samples are
    /// invisible here; the opt-in shell hook (later milestone) covers those.
    func sampleProcesses(now: Double) {
        guard away.isEmpty else { return }
        let current = ProcessSampler.foregroundCommands()
        var seen = Set<String>()
        for cmd in current {
            let key = "\(cmd.tty):\(cmd.pid)"
            seen.insert(key)
            if tracked[key] != nil { continue }

            let title = privacy.sanitizeCommand(cmd.commandLine)
            let path = cmd.cwd.flatMap { privacy.sanitizePath($0) }
            if title == nil || (cmd.cwd != nil && path == nil) {
                tracked[key] = Tracked(since: now, title: "", project: nil, recorded: false)  // remember: never record this one
                continue
            }
            let project = cmd.cwd.flatMap { projects.project(forPath: $0) }
            tracked[key] = Tracked(since: now, title: title!, project: project, recorded: true)
            db.insert(ActivityEvent(
                ts: now, kind: "proc", title: title, path: path, project: project,
                detail: baselineTaken ? "started in \(cmd.tty)" : "already running in \(cmd.tty) when tracking began",
                source: "proc"))
        }
        for (key, t) in tracked where !seen.contains(key) {
            tracked.removeValue(forKey: key)
            guard t.recorded, now - t.since >= 60 else { continue }
            db.insert(ActivityEvent(
                ts: now, kind: "proc_end", title: t.title, project: t.project,
                detail: "ran about \(Self.duration(now - t.since))", source: "proc"))
        }
        baselineTaken = true
    }

    private static func duration(_ seconds: Double) -> String {
        let m = Int((seconds / 60).rounded())
        return m < 60 ? "\(max(m, 1)) min" : String(format: "%.1f h", Double(m) / 60)
    }

    // MARK: Observers

    private func observe(_ center: NotificationCenter, _ name: Notification.Name, _ handler: @escaping @Sendable (Notification, Double) -> Void) {
        let token = center.addObserver(forName: name, object: nil, queue: nil) { [weak self] note in
            guard let self else { return }
            let ts = Date().timeIntervalSince1970
            self.queue.async { handler(note, ts) }
        }
        tokens.append((center, token))
    }

    private func registerObservers() {
        let ws = NSWorkspace.shared.notificationCenter
        observe(ws, NSWorkspace.didActivateApplicationNotification) { [weak self] note, ts in
            let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
            self?.focusChanged(bundle: app?.bundleIdentifier, name: app?.localizedName, ts: ts, pid: app?.processIdentifier)
        }
        observe(ws, NSWorkspace.didLaunchApplicationNotification) { [weak self] note, ts in
            self?.appLifecycle("app_launch", note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, ts: ts)
        }
        observe(ws, NSWorkspace.didTerminateApplicationNotification) { [weak self] note, ts in
            self?.appLifecycle("app_quit", note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication, ts: ts)
        }
        observe(ws, NSWorkspace.willSleepNotification) { [weak self] _, ts in self?.enter("sleep", ts: ts); self?.notify() }
        observe(ws, NSWorkspace.didWakeNotification) { [weak self] _, ts in self?.leave("sleep", ts: ts); self?.notify() }
        observe(ws, NSWorkspace.screensDidSleepNotification) { [weak self] _, ts in self?.enter("screen-off", ts: ts) }
        observe(ws, NSWorkspace.screensDidWakeNotification) { [weak self] _, ts in self?.leave("screen-off", ts: ts) }
        observe(ws, NSWorkspace.sessionDidResignActiveNotification) { [weak self] _, ts in self?.enter("user-switched", ts: ts) }
        observe(ws, NSWorkspace.sessionDidBecomeActiveNotification) { [weak self] _, ts in self?.leave("user-switched", ts: ts) }

        let dist = DistributedNotificationCenter.default()
        observe(dist, Notification.Name("com.apple.screenIsLocked")) { [weak self] _, ts in self?.enter("lock", ts: ts); self?.notify() }
        observe(dist, Notification.Name("com.apple.screenIsUnlocked")) { [weak self] _, ts in self?.leave("lock", ts: ts); self?.notify() }
    }

    // MARK: Test hooks (run the real logic on the tracker's queue with an injected clock)

    func runTick(now: Double) { queue.sync { tick(now: now) } }
    func sampleNow(now: Double) { queue.sync { sampleProcesses(now: now) } }
    func focusNow(bundle: String?, name: String?, ts: Double, info: AXContext.Info? = nil) {
        queue.sync { focusChanged(bundle: bundle, name: name, ts: ts, info: info) }
    }
    /// Runs one browser-history import now and waits for it, as the periodic job would.
    func importHistoryNow(now: Double = Date().timeIntervalSince1970) {
        queue.sync { scheduleHistoryImport(now: now) }
        historyQueue.sync {}
        queue.sync {}
    }
    func gitPollNow(now: Double = Date().timeIntervalSince1970) {
        queue.sync { scheduleGitPoll(now: now) }
        gitQueue.sync {}
        queue.sync {}
    }
    func ingestShellNow(now: Double = Date().timeIntervalSince1970) { queue.sync { ingestShell(now: now) } }

    // MARK: System signals (no permission needed)

    static func systemIdle() -> Double {
        CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: CGEventType(rawValue: ~0)!)
    }

    static func screenLocked() -> Bool {
        guard let dict = CGSessionCopyCurrentDictionary() as? [String: Any] else { return false }
        return (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
    }
}
