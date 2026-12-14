import Foundation

/// A tool call requested by the model.
struct ToolCall {
    var name: String
    var arguments: [String: Any]
}

/// The two recall tools the model can call: `get_activity` (what happened in a time range, or per day
/// over several days) and `search_activity` (keyword search). Read-only: they never change anything.
///
/// Everything returned is wrapped in <activity_data> tags and cleaned, because window titles,
/// page titles and commands are controlled by other people (any web page sets its own title).
final class ActivityTools: @unchecked Sendable {
    let db: ActivityDB
    let tracker: ActivityTracker?
    /// The "current time" tools resolve against. Overridable so tests can use a fixed day.
    var clock: @Sendable () -> Date = { Date() }

    /// The tools the app offers (set by the app delegate; nil = recall is off).
    nonisolated(unsafe) static var shared: ActivityTools?

    /// Ranges longer than this get one line per day instead of a detailed timeline.
    static let overviewAfterSeconds = 36 * 3_600.0
    /// Sessions closer than this are one "active period" in a per-day line.
    static let periodGapSeconds = 1_800.0
    static let maxOverviewDays = 21
    static let defaultAppDays = 14

    init(db: ActivityDB, tracker: ActivityTracker? = nil) {
        self.db = db
        self.tracker = tracker
    }

    // MARK: Definitions sent to the model

    static let definitions: [[String: Any]] = [getActivityDefinition, searchActivityDefinition]

    private static func property(_ description: String) -> [String: Any] {
        var p: [String: Any] = [:]
        p["type"] = "string"
        p["description"] = description
        return p
    }

    private static func tool(name: String, description: String, properties: [String: Any], required: [String]) -> [String: Any] {
        var parameters: [String: Any] = [:]
        parameters["type"] = "object"
        parameters["properties"] = properties
        parameters["required"] = required
        var function: [String: Any] = [:]
        function["name"] = name
        function["description"] = description
        function["parameters"] = parameters
        var wrapper: [String: Any] = [:]
        wrapper["type"] = "function"
        wrapper["function"] = function
        return wrapper
    }

    private static let timeFormats =
        "LOCAL time. ISO like 2026-12-14T15:00, or '3pm', 'yesterday', 'yesterday 3pm', '2 hours ago', 'this morning', 'this week', 'last 7 days'."

    private static var getActivityDefinition: [String: Any] {
        var props: [String: Any] = [:]
        props["start"] = property(
            "Start, in " + timeFormats + " A time alone means about an hour around it; a date or day part means that whole span.")
        props["end"] = property("Optional end, same formats. Omit for the default span.")
        props["app"] = property("Optional: only this app, e.g. 'Chrome'. Use it for 'when was I using Chrome' or 'how long was I in Xcode'.")
        return tool(
            name: "get_activity",
            description:
                "What the user did on this computer in a time range: apps used with durations, pages visited, "
                + "commands run, commits, projects. Use for 'what was I doing at 3pm', 'what did I work on this morning', "
                + "'when was I using Chrome' (pass app and a range like 'last 7 days'). "
                + "For a range of more than a day it returns one line per day: active periods, time per app, projects, commits.",
            properties: props, required: ["start"])
    }

    private static var searchActivityDefinition: [String: Any] {
        var props: [String: Any] = [:]
        props["query"] = property("Keywords from the page, file, command or topic, e.g. 'pull request auth'. Not an app name: for apps use get_activity.")
        props["start"] = property("Optional range start, in " + timeFormats)
        props["end"] = property("Optional range end, same formats.")
        props["app"] = property("Optional: only this app.")
        return tool(
            name: "search_activity",
            description:
                "Search the user's recorded activity (window and page titles, URLs, terminal commands, git commits, project and file names) for keywords. "
                + "Use for 'that PR I was reading', 'when did I run pytest', 'the page about X'. "
                + "Returns when and where it was seen, one line per day. Searches the last 30 days unless a range is given.",
            properties: props, required: ["query"])
    }

    static func statusText(for tool: String) -> String {
        tool == "search_activity" ? "Searching your activity…" : "Looking through your activity…"
    }

    // MARK: Execution

    func execute(_ call: ToolCall) -> String {
        let now = clock()
        switch call.name {
        case "get_activity": return getActivity(call.arguments, now: now)
        case "search_activity": return searchActivity(call.arguments, now: now)
        default: return wrap("Error: unknown tool '\(call.name)'. Available: get_activity, search_activity.")
        }
    }

    private func arg(_ args: [String: Any], _ key: String) -> String? {
        let v = args[key]
        if let s = v as? String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t }
        if let n = v as? NSNumber { return n.stringValue }
        return nil
    }

    // MARK: get_activity

    private func getActivity(_ args: [String: Any], now: Date) -> String {
        let range: TimeParser.Span
        do {
            range = try TimeParser.resolve(start: arg(args, "start"), end: arg(args, "end"), now: now)
        } catch let e as TimeParser.ParseError {
            return wrap("Error: " + e.message)
        } catch { return wrap("Error: \(error)") }
        let (app, appNote) = resolveApp(arg(args, "app"))
        var lines = body(from: range.from, to: range.to, at: range.at, app: app, now: now)
        if let appNote { lines.insert(appNote, at: min(1, lines.count)) }
        return wrap(lines.joined(separator: "\n"))
    }

    /// A small model sometimes invents an app filter ("git" for commits). If no recorded app matches it,
    /// drop the filter and say so, instead of answering "nothing" for a day that was full of activity.
    private func resolveApp(_ app: String?) -> (app: String?, note: String?) {
        guard let app, !app.isEmpty else { return (nil, nil) }
        let known = db.appNames()
        if known.contains(where: { $0.range(of: app, options: .caseInsensitive) != nil }) { return (app, nil) }
        let seen = known.prefix(8).map { Fmt.clean($0, 30) }.joined(separator: ", ")
        return (nil, "Note: no recorded app matches \"\(Fmt.clean(app, 40))\", so this shows all apps instead."
                + (seen.isEmpty ? "" : " Apps seen: \(seen)."))
    }

    /// One line per day for long ranges, a detailed timeline otherwise. Also the fallback when a keyword search misses.
    private func body(from: Date, to: Date, at: Date?, app: String?, now: Date) -> [String] {
        to.timeIntervalSince(from) > Self.overviewAfterSeconds
            ? overview(from: from, to: to, app: app, now: now)
            : timeline(from: from, to: to, at: at, app: app, now: now)
    }

    /// What is and isn't recorded for this range, so a gap isn't mistaken for "you did nothing".
    private func recordNotes(from f: Double, to t: Double, now: Date) -> [String] {
        guard let span = db.span() else { return ["Note: no activity has been recorded yet."] }
        if t <= span.first {
            return ["Note: nothing is recorded that far back (records start \(Fmt.when(Date(timeIntervalSince1970: span.first), now: now)))."]
        }
        guard let focus = db.firstTs(kind: "focus") else {
            return ["Note: app and window tracking has not recorded anything yet; only browser history, git commits and terminal commands exist."]
        }
        if f < focus - 60 {
            return ["Note: app and window tracking only exists since \(Fmt.when(Date(timeIntervalSince1970: focus), now: now)); "
                    + "before that only browser history (page visits), git commits and terminal commands were recorded, so earlier times have no per-app usage."]
        }
        return []
    }

    /// The timeline body for a range of up to a day and a half.
    private func timeline(from: Date, to: Date, at: Date? = nil, app: String?, now: Date) -> [String] {
        tracker?.refreshSessions()
        let f = from.timeIntervalSince1970
        let t = to.timeIntervalSince1970
        let sessions = db.sessions(from: f, to: t, app: app).map { s -> ActivitySession in
            var c = s
            c.start = max(s.start, f)
            c.end = min(s.end, t)
            return c
        }.filter { $0.end > $0.start }

        var out = ["Range: \(Fmt.range(from, to, now: now)) (local time)."]
        if let at {
            // The question was about one moment: state what was happening exactly then.
            let a = at.timeIntervalSince1970
            if let hit = sessions.first(where: { $0.start <= a && a < $0.end }) {
                out.append(hit.app == Sessionizer.unrecordedLabel
                    ? "At \(Fmt.hm(at)) exactly: something that is deliberately not recorded (private)."
                    : "At \(Fmt.hm(at)) exactly: \(sessionLine(hit))")
            } else {
                out.append("At \(Fmt.hm(at)) exactly: NO activity was recorded (you were idle or away, the computer was locked or asleep, tracking was paused, or it was private).")
            }
            out.append("Surrounding activity in the range:")
        }
        out += recordNotes(from: f, to: t, now: now)

        let loose = app == nil ? unsessioned(sessions: sessions, from: f, to: t) : []
        if sessions.isEmpty && loose.isEmpty {
            out.append("No activity was recorded in this range (you may have been away, the computer locked or asleep, tracking paused, or it was private).")
        }
        if !sessions.isEmpty {
            var perApp: [String: Double] = [:]
            for s in sessions where s.app != Sessionizer.unrecordedLabel { perApp[s.app ?? "Unknown", default: 0] += s.end - s.start }
            if !perApp.isEmpty {
                let top = perApp.sorted { $0.value > $1.value }.prefix(6).map { "\($0.key) \(Fmt.duration($0.value))" }
                out.append("Time by app: " + top.joined(separator: ", ") + ".")
            }

            // Keep the answer compact: if there are many sessions, show the longest ones in time order.
            var shown = sessions
            var omitted = 0
            let maxLines = 28
            if shown.count > maxLines {
                let keep = Set(shown.enumerated().sorted { ($0.element.end - $0.element.start) > ($1.element.end - $1.element.start) }
                    .prefix(maxLines).map { $0.offset })
                omitted = shown.count - maxLines
                shown = shown.enumerated().filter { keep.contains($0.offset) }.map { $0.element }
            }

            var cursor = f
            var previous: ActivitySession?
            for s in shown {
                if s.start - cursor > 120 { out.append(gapLine(from: cursor, to: s.start, before: previous, after: s)) }
                out.append(sessionLine(s))
                cursor = max(cursor, s.end)
                previous = s
            }
            if t - cursor > 120 { out.append(gapLine(from: cursor, to: t, before: previous, after: nil)) }
            if omitted > 0 { out.append("(\(omitted) shorter sessions omitted)") }
        }
        if !loose.isEmpty {
            out.append("Also recorded in this range, outside any app session:")
            out += loose
        }

        let summaries = db.summaries(from: f, to: t, limit: 6)
        if !summaries.isEmpty {
            out.append("Summaries:")
            for s in summaries {
                out.append("- \(Fmt.clock(Date(timeIntervalSince1970: s.start), Date(timeIntervalSince1970: s.end))): \(Fmt.clean(s.text, 300))")
            }
        }
        return out
    }

    /// A stretch with no session. Next to page-visit-only sessions it can just be reading, so say that.
    private func gapLine(from a: Double, to b: Double, before: ActivitySession?, after: ActivitySession?) -> String {
        let historyOnly = before?.label == Sessionizer.historyLabel || after?.label == Sessionizer.historyLabel
        let why = historyOnly ? "no page visits; could be reading, idle or away" : "idle, locked, paused or private"
        return "— no activity recorded \(Fmt.clock(Date(timeIntervalSince1970: a), Date(timeIntervalSince1970: b))) (\(why)) —"
    }

    /// Commits and commands that happened when no app session was being tracked.
    private func unsessioned(sessions: [ActivitySession], from f: Double, to t: Double) -> [String] {
        let slack = Sessionizer.coverSlackSeconds
        let loose = db.events(from: f, to: t, kinds: ["git_commit", "shell"], limit: 400).filter { e in
            !sessions.contains { e.ts >= $0.start - slack && e.ts <= $0.end + slack }
        }
        var lines = loose.prefix(10).map { e -> String in
            var line = "\(Fmt.hm(e.ts)) \(Fmt.kindLabel(e.kind) ?? e.kind)"
            if let p = e.project, !p.isEmpty { line += " [\(Fmt.clean(p, 40))]" }
            if let d = e.detail, !d.isEmpty { line += " \"\(Fmt.clean(d, 120))\"" }
            return line
        }
        if loose.count > 10 { lines.append("(\(loose.count - 10) more)") }
        return lines
    }

    private func sessionLine(_ s: ActivitySession) -> String {
        let a = Date(timeIntervalSince1970: s.start)
        let b = Date(timeIntervalSince1970: s.end)
        var line = "\(Fmt.clock(a, b)) (\(Fmt.duration(s.end - s.start))) \(Fmt.clean(s.app ?? "Unknown", 60))"
        if let p = s.project, !p.isEmpty { line += " [\(Fmt.clean(p, 40))]" }
        if let l = s.label, !l.isEmpty { line += " — \"\(Fmt.clean(l, 100))\"" }
        if let u = s.url, !u.isEmpty { line += " \(Fmt.clean(u, 100))" }
        if let c = s.ctx, !c.isEmpty { line += " | " + Fmt.clean(c, 260) }
        return line
    }

    // MARK: Per-day overview (ranges of more than a day)

    private func overview(from: Date, to: Date, app: String?, now: Date) -> [String] {
        tracker?.refreshSessions()
        let f = from.timeIntervalSince1970
        let t = to.timeIntervalSince1970
        let cal = Calendar.current

        var out = ["Range: \(Fmt.range(from, to, now: now)) (local time). One line per day."]
        if let app { out.append("Only apps matching \"\(Fmt.clean(app, 40))\".") }
        out += recordNotes(from: f, to: t, now: now)

        // Cut sessions at midnight so each piece belongs to exactly one day.
        var byDay: [Date: [ActivitySession]] = [:]
        for s in db.sessions(from: f, to: t, app: app, limit: 20_000) where s.app != Sessionizer.unrecordedLabel {
            var cursor = max(s.start, f)
            let end = min(s.end, t)
            while cursor < end {
                let day = cal.startOfDay(for: Date(timeIntervalSince1970: cursor))
                let midnight = cal.date(byAdding: .day, value: 1, to: day)?.timeIntervalSince1970 ?? end
                var piece = s
                piece.start = cursor
                piece.end = min(end, midnight)
                byDay[day, default: []].append(piece)
                cursor = max(piece.end, cursor + 1)
            }
        }
        var commitsByDay: [Date: [ActivityEvent]] = [:]
        if app == nil {
            for e in db.events(from: f, to: t, kinds: ["git_commit"], limit: 3_000) {
                commitsByDay[cal.startOfDay(for: Date(timeIntervalSince1970: e.ts)), default: []].append(e)
            }
        }

        let days = Set(byDay.keys).union(commitsByDay.keys).sorted()
        if days.isEmpty {
            out.append("No activity was recorded in this range\(app == nil ? "" : " for that app").")
            return out
        }
        let shown = days.suffix(Self.maxOverviewDays)
        if days.count > shown.count { out.append("(\(days.count - shown.count) older days not shown)") }
        for day in shown {
            out.append(dayLine(day, sessions: byDay[day] ?? [], commits: commitsByDay[day] ?? [], showApps: app == nil, now: now))
        }
        return out
    }

    private func dayLine(_ day: Date, sessions: [ActivitySession], commits: [ActivityEvent], showApps: Bool, now: Date) -> String {
        let label = Fmt.dayLabel(day, now: now)
        let ss = sessions.sorted { $0.start < $1.start }
        var parts: [String] = []

        if !ss.isEmpty {
            let active = Self.union(ss, gap: 0).reduce(0.0) { $0 + ($1.end - $1.start) }
            parts.append("\(Fmt.duration(active)) active")
            let periods = Self.union(ss, gap: Self.periodGapSeconds)
            var text = "at " + periods.prefix(5).map { Fmt.clock(Date(timeIntervalSince1970: $0.start), Date(timeIntervalSince1970: $0.end)) }.joined(separator: ", ")
            if periods.count > 5 { text += ", +\(periods.count - 5) more" }
            parts.append(text)
            if showApps {
                var perApp: [String: Double] = [:]
                for s in ss { perApp[s.app ?? "Unknown", default: 0] += s.end - s.start }
                parts.append("apps: " + perApp.sorted { $0.value > $1.value }.prefix(4).map { "\(Fmt.clean($0.key, 30)) \(Fmt.duration($0.value))" }.joined(separator: ", "))
            }
            var perProject: [String: Double] = [:]
            for s in ss { if let p = s.project, !p.isEmpty { perProject[p, default: 0] += s.end - s.start } }
            if !perProject.isEmpty {
                parts.append("projects: " + perProject.sorted { $0.value > $1.value }.prefix(3).map { Fmt.clean($0.key, 30) }.joined(separator: ", "))
            }
            if ss.allSatisfy({ $0.label == Sessionizer.historyLabel }) {
                parts.append("(browser history only: page visits, no app tracking that day)")
            }
        }
        if !commits.isEmpty {
            parts.append("\(commits.count) commit\(commits.count == 1 ? "" : "s")")
        }
        return "\(label): " + parts.joined(separator: " · ")
    }

    /// Sessions merged into periods: overlapping or closer than `gap` seconds are one.
    private static func union(_ sessions: [ActivitySession], gap: Double) -> [(start: Double, end: Double)] {
        var periods: [(start: Double, end: Double)] = []
        for s in sessions.sorted(by: { $0.start < $1.start }) {
            if let last = periods.last, s.start - last.end <= gap {
                periods[periods.count - 1].end = max(last.end, s.end)
            } else {
                periods.append((s.start, s.end))
            }
        }
        return periods
    }

    // MARK: search_activity

    /// Words that say "this is about an app" rather than naming it.
    private static let appFiller: Set<String> = ["using", "use", "used", "usage", "open", "opened", "time", "times", "app", "application", "apps", "long", "much"]

    /// The recorded app a query is only about ("chrome", "google chrome usage"), if any.
    /// Searching page text for an app's name would return arbitrary pages, so these are answered as app usage instead.
    private func matchApp(_ query: String) -> String? {
        let tokens = query.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).map(String.init)
            .filter { !ActivityDB.stopwords.contains($0) && !Self.appFiller.contains($0) }
        guard !tokens.isEmpty else { return nil }
        return db.appNames().first { name in
            let n = name.lowercased()
            return tokens.allSatisfy { n.contains($0) }
        }
    }

    private func searchActivity(_ args: [String: Any], now: Date) -> String {
        guard let query = arg(args, "query") else { return wrap("Error: query is required.") }

        var from: Double? = now.timeIntervalSince1970 - ActivityDB.eventRetentionDays * 86_400
        var to: Double? = nil
        var givenRange: TimeParser.Span?
        if arg(args, "start") != nil || arg(args, "end") != nil {
            do {
                let r = try TimeParser.resolve(start: arg(args, "start") ?? "today", end: arg(args, "end"), now: now)
                from = r.from.timeIntervalSince1970
                to = r.to.timeIntervalSince1970
                givenRange = r
            } catch let e as TimeParser.ParseError {
                return wrap("Error: " + e.message)
            } catch { return wrap("Error: \(error)") }
        }

        let (appFilter, appNote) = resolveApp(arg(args, "app"))
        if appFilter == nil, let appName = matchApp(query) {
            let cal = Calendar.current
            let r = givenRange ?? TimeParser.Span(
                from: cal.startOfDay(for: now.addingTimeInterval(-Double(Self.defaultAppDays) * 86_400)), to: now, at: nil)
            var out = ["\"\(Fmt.clean(query, 80))\" is an app (\(Fmt.clean(appName, 40))), not text on a page, so here is when it was used:"]
            out += body(from: r.from, to: r.to, at: r.at, app: appName, now: now)
            return wrap(out.joined(separator: "\n"))
        }

        let hits = db.search(query, from: from, to: to, app: appFilter, limit: 8)
        let summaryHits = db.searchSummaries(query, from: from, to: to, limit: 3)
        let scope = to == nil ? "last \(Int(ActivityDB.eventRetentionDays)) days" : Fmt.range(Date(timeIntervalSince1970: from ?? 0), Date(timeIntervalSince1970: to ?? 0), now: now)
        var out = ["Search \"\(Fmt.clean(query, 80))\" (\(scope), local time). Each line is one page, file or command on one day."]
        if let appNote { out.append(appNote) }

        if hits.isEmpty && summaryHits.isEmpty {
            out.append("No keyword matches.")
            if let r = givenRange {
                // A small model often searches with the wrong words but the right time: show what was there.
                out.append("Here is everything recorded in that time range instead:")
                out += body(from: r.from, to: r.to, at: r.at, app: appFilter, now: now)
            } else if let span = db.span() {
                out.append("Recorded activity spans \(Fmt.when(Date(timeIntervalSince1970: span.first), now: now)) to \(Fmt.when(Date(timeIntervalSince1970: span.last), now: now)); the item may not have been recorded (private, away, or too old).")
            } else {
                out.append("No activity has been recorded yet.")
            }
        }
        for (i, h) in hits.enumerated() {
            let first = Date(timeIntervalSince1970: h.firstTs)
            let last = Date(timeIntervalSince1970: h.lastTs)
            var line = "\(i + 1). \(Fmt.span(first, last, now: now))"
            if h.count > 1 { line += " (seen \(h.count)×)" }
            if let label = Fmt.kindLabel(h.kind) { line += " \(label)" }
            if let app = h.app { line += " [\(Fmt.clean(app, 40))]" }
            if let title = h.title, !title.isEmpty { line += " \"\(Fmt.clean(title, 120))\"" }
            if let url = h.url, !url.isEmpty { line += " \(Fmt.clean(url, 120))" }
            if let d = h.detail, !d.isEmpty { line += " — \(Fmt.clean(d, 140))" }
            if let p = h.project, !p.isEmpty { line += " [\(Fmt.clean(p, 40))]" }
            out.append(line)
        }
        for s in summaryHits {
            out.append("Summary \(Fmt.when(Date(timeIntervalSince1970: s.start), now: now)): \(Fmt.clean(s.text, 300))")
        }
        return wrap(out.joined(separator: "\n"))
    }

    // MARK: Output hygiene

    private func wrap(_ body: String) -> String { "<activity_data>\n\(body)\n</activity_data>" }
}

/// Compact local-time formatting for tool output.
enum Fmt {
    static func hm(_ d: Date) -> String { format(d, "HH:mm") }
    static func hm(_ ts: Double) -> String { hm(Date(timeIntervalSince1970: ts)) }

    static func duration(_ seconds: Double) -> String {
        let m = Int((seconds / 60).rounded())
        if m < 1 { return "<1m" }
        if m < 60 { return "\(m)m" }
        return m % 60 == 0 ? "\(m / 60)h" : "\(m / 60)h\(m % 60)m"
    }

    /// "today 15:02", "yesterday 10:14", "Mon Dec 8 09:30".
    static func when(_ d: Date, now: Date) -> String {
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return "today " + hm(d) }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return "yesterday " + hm(d) }
        return format(d, "EEE MMM d HH:mm")
    }

    /// "today", "yesterday", "Mon Dec 8".
    static func dayLabel(_ d: Date, now: Date) -> String {
        let cal = Calendar.current
        if cal.isDate(d, inSameDayAs: now) { return "today" }
        if let y = cal.date(byAdding: .day, value: -1, to: now), cal.isDate(d, inSameDayAs: y) { return "yesterday" }
        return format(d, "EEE MMM d")
    }

    /// One moment or one stretch: "today 09:12", "today 09:12–09:48", and across days "Mon Dec 7 23:50 to Tue Dec 8 00:10"
    /// (never a bare clock range that runs backwards).
    static func span(_ a: Date, _ b: Date, now: Date) -> String {
        let cal = Calendar.current
        if b.timeIntervalSince(a) < 60 { return when(a, now: now) }
        if cal.isDate(a, inSameDayAs: b) { return "\(when(a, now: now))–\(hm(b))" }
        return "\(when(a, now: now)) to \(when(b, now: now))"
    }

    /// "09:10–09:41". Across midnight it never runs backwards: an end at exactly midnight reads "24:00",
    /// anything later reads "23:50–00:10 (next day)".
    static func clock(_ a: Date, _ b: Date) -> String {
        let cal = Calendar.current
        if cal.isDate(a, inSameDayAs: b) { return "\(hm(a))–\(hm(b))" }
        if hm(b) == "00:00", cal.isDate(a, inSameDayAs: b.addingTimeInterval(-1)) { return "\(hm(a))–24:00" }
        return "\(hm(a))–\(hm(b)) (next day)"
    }

    static func range(_ a: Date, _ b: Date, now: Date) -> String {
        let cal = Calendar.current
        if cal.isDate(a, inSameDayAs: b) || (b.timeIntervalSince(a) <= 86_400 && cal.isDate(b.addingTimeInterval(-1), inSameDayAs: a)) {
            return "\(format(a, "EEE MMM d")) \(clock(a, b))"
        }
        return "\(format(a, "EEE MMM d HH:mm")) to \(format(b, "EEE MMM d HH:mm"))"
    }

    private static func format(_ d: Date, _ pattern: String) -> String {
        let f = DateFormatter()
        f.dateFormat = pattern
        return f.string(from: d)
    }

    static func kindLabel(_ kind: String) -> String? {
        ["git_commit": "commit", "shell": "command", "proc": "running", "browser_visit": "page",
         "file_change": "file", "focus": "window"][kind]
    }

    /// One line, no angle-bracket tags (so a title can't close or fake our wrapper), bounded length.
    static func clean(_ s: String, _ max: Int) -> String {
        var t = s.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        t = t.replacingOccurrences(of: "<", with: "‹").replacingOccurrences(of: ">", with: "›")
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return t.count > max ? String(t.prefix(max)) + "…" : t
    }
}
