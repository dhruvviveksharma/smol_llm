import Foundation

/// Turns the raw event stream into "sessions": continuous stretches in one app/label.
///
/// Rules: a `focus` event starts a segment, which ends at the next focus, at an `away_start`
/// (idle, lock, sleep, paused, tracker stopped), or at "now" if still open. Segments under 5 s
/// are flicker and are dropped; neighbours in the same app/label closer than 2 min are merged,
/// but never across an away gap. `excluded` events (password manager, private window, bank)
/// become a bare "(not recorded)" segment so the timeline stays honest without storing anything.
///
/// Browser visits that fall outside every tracked stretch (focus tracking was not running: before
/// Smol was installed, or while it was quit) are grouped per browser into "history only" sessions,
/// so those hours still show up instead of looking like a hole.
enum Sessionizer {
    /// Bump when the derivation rules change: the tracker then rebuilds old sessions once.
    static let rev = "2"
    static let flickerSeconds = 5.0
    static let mergeGapSeconds = 120.0
    static let historyGapSeconds = 900.0     // page visits closer than this are one browsing stretch
    static let historyTailSeconds = 60.0     // history only knows when a page was opened: give the last one a minute
    static let coverSlackSeconds = 60.0      // a visit this close to a tracked session belongs to it
    static let unrecordedLabel = "(not recorded)"
    static let historyLabel = "browser history only"
    static let ctxKinds = ["browser_visit", "shell", "proc", "git_commit", "file_change"]

    private struct Segment {
        var start: Double
        var end: Double
        var app: String?
        var bundle: String?
        var label: String?
        var url: String?
        var project: String?
        var unrecorded = false
        var afterBreak = false  // started right after an away gap: never merge into the previous one
    }

    static func derive(events: [ActivityEvent], now: Double) -> [ActivitySession] {
        let ordered = events.sorted { ($0.ts, $0.id) < ($1.ts, $1.id) }

        var segments: [Segment] = []
        var current: Segment?
        var away = false
        var breakPending = false
        func close(at t: Double) {
            guard var c = current else { return }
            c.end = max(t, c.start)
            segments.append(c)
            current = nil
        }
        for e in ordered {
            switch e.kind {
            case "focus":
                if away { continue }
                close(at: e.ts)
                current = Segment(start: e.ts, end: e.ts, app: e.app, bundle: e.bundle, label: e.title,
                                  url: e.url, project: e.project, afterBreak: breakPending)
                breakPending = false
            case "excluded":
                if away { continue }
                close(at: e.ts)
                current = Segment(start: e.ts, end: e.ts, app: unrecordedLabel, unrecorded: true, afterBreak: breakPending)
                breakPending = false
            case "away_start":
                close(at: e.ts)
                away = true
                breakPending = true
            case "away_end":
                away = false
            default:
                break
            }
        }
        if !away { close(at: now) } else { current = nil }

        // Drop flicker, then merge neighbours.
        let kept = segments.filter { $0.end - $0.start >= flickerSeconds }
        var merged: [Segment] = []
        for s in kept {
            if var last = merged.last, !s.afterBreak,
               last.app == s.app, last.label == s.label, last.unrecorded == s.unrecorded,
               s.start - last.end <= mergeGapSeconds {
                last.end = max(last.end, s.end)
                if last.project == nil { last.project = s.project }
                merged[merged.count - 1] = last
            } else {
                merged.append(s)
            }
        }

        let context = ordered.filter { ctxKinds.contains($0.kind) }
        var sessions = merged.map { s in
            ActivitySession(
                start: s.start, end: s.end, app: s.app, bundle: s.bundle, label: s.label, url: s.url,
                project: s.project, ctx: s.unrecorded ? nil : digest(context.filter { $0.ts >= s.start && $0.ts < s.end }))
        }
        sessions += historySessions(visits: ordered.filter { $0.kind == "browser_visit" }, tracked: merged, context: context)
        return sessions.sorted { ($0.start, $0.end) < ($1.start, $1.end) }
    }

    /// Browser visits outside every tracked segment, grouped per browser into stretches.
    private static func historySessions(visits: [ActivityEvent], tracked: [Segment], context: [ActivityEvent]) -> [ActivitySession] {
        struct Burst {
            var app: String?
            var bundle: String?
            var first: Double
            var last: Double
            var visits: [ActivityEvent]
        }
        func isTracked(_ t: Double) -> Bool {
            tracked.contains { t >= $0.start - coverSlackSeconds && t <= $0.end + coverSlackSeconds }
        }
        var open: [String: Burst] = [:]
        var finished: [Burst] = []
        for v in visits where !isTracked(v.ts) {
            let key = v.app ?? ""
            if var b = open[key], v.ts - b.last <= historyGapSeconds {
                b.last = v.ts
                b.visits.append(v)
                open[key] = b
            } else {
                if let b = open[key] { finished.append(b) }
                open[key] = Burst(app: v.app, bundle: v.bundle, first: v.ts, last: v.ts, visits: [v])
            }
        }
        finished += open.values
        return finished.map { b in
            // Pages plus any commits or commands that happened during the stretch (and not inside a tracked session).
            let inside = context.filter { $0.ts >= b.first && $0.ts < b.last + historyTailSeconds && !isTracked($0.ts) }
            let pages = digest(inside.isEmpty ? b.visits : inside) ?? ""
            let count = b.visits.count == 1 ? "1 page visit" : "\(b.visits.count) page visits"
            return ActivitySession(
                start: b.first, end: b.last + historyTailSeconds, app: b.app, bundle: b.bundle,
                label: historyLabel, url: nil, project: nil, ctx: pages.isEmpty ? count : "\(count) | \(pages)")
        }
    }

    /// "pages: A; B | commands: x | running: y | commits: z" for what happened inside a session.
    private static func digest(_ events: [ActivityEvent]) -> String? {
        let parts: [(String, String, (ActivityEvent) -> String?)] = [
            ("browser_visit", "pages", { $0.title ?? $0.url }),
            ("shell", "commands", { $0.detail }),
            ("proc", "running", { $0.title }),
            ("git_commit", "commits", { $0.detail }),
            ("file_change", "files", { $0.path ?? $0.title }),
        ]
        var lines: [String] = []
        for (kind, label, pick) in parts {
            var seen = Set<String>()
            var items: [String] = []
            for e in events where e.kind == kind {
                guard let v = pick(e), !v.isEmpty, seen.insert(v).inserted else { continue }
                items.append(String(v.prefix(80)))
                if items.count == 4 { break }
            }
            if !items.isEmpty { lines.append("\(label): " + items.joined(separator: "; ")) }
        }
        return lines.isEmpty ? nil : String(lines.joined(separator: " | ").prefix(500))
    }

    /// Re-derives recent sessions. Starts from the earliest session touching the last 15 minutes
    /// (so late-arriving context such as browser history is folded in) or, failing that, from the
    /// last session; older sessions are never rewritten.
    static func refresh(db: ActivityDB, now: Double = Date().timeIntervalSince1970) {
        let recent = db.sessions(from: now - 900, to: now + 1)
        let from: Double
        if let first = recent.first {
            from = first.start
        } else if let last = db.sessions(from: now - 7 * 86_400, to: now + 1).last {
            from = last.start
        } else {
            from = now - 7 * 86_400
        }
        let events = db.events(from: from, to: now + 1, limit: 200_000)
        db.replaceSessions(from: from, to: now + 1, with: derive(events: events, now: now))
    }

    /// Re-derives sessions from the stored events, from `from` (default: the oldest event) to now.
    /// Used once after the rules change (`rev`) and after a browser-history backfill, because
    /// `refresh` never rewrites old sessions. Sessions that ended before the first event are kept.
    static func rebuild(db: ActivityDB, from: Double? = nil, now: Double = Date().timeIntervalSince1970) {
        guard var start = from ?? db.span()?.first else { return }
        if let straddling = db.sessions(from: start, to: start + 1).first { start = min(start, straddling.start) }
        let events = db.events(from: start, to: now + 1, limit: 500_000)
        db.replaceSessions(from: start, to: now + 1, with: derive(events: events, now: now))
    }
}
