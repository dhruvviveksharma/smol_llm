import Foundation

/// Turns the time expressions a small model is likely to produce into a concrete local-time range.
/// Deliberately forgiving: ISO strings (a stray trailing "Z" is read as local time, because the
/// model doesn't know the user's UTC offset), bare times ("3pm", "15:00"), "yesterday 3pm",
/// weekdays, "2 hours ago", and day parts ("this morning"). Anything else produces an error
/// message the model can read and retry with.
enum TimeParser {
    struct ParseError: Error { var message: String }

    struct Point {
        var date: Date
        var dateOnly: Bool
    }

    /// A resolved span. `at` is set when the question was about one moment ("at 3pm"), so a tool
    /// can say exactly what was happening then instead of leaving the model to read a window.
    struct Span {
        var from: Date
        var to: Date
        var at: Date?
    }

    static let formatHelp =
        "Use LOCAL time as ISO like 2026-12-14T15:00, or phrases like '3pm', '15:00', 'today', 'yesterday', "
        + "'yesterday 3pm', 'monday', '2 hours ago', 'this morning', 'this week', 'last 7 days'."

    // MARK: Range

    /// `start` is required. With no `end`: a date means that whole day, a time means about an hour
    /// around it (±30 min), and a day part ("this morning") means that part of the day.
    static func resolve(start: String?, end: String?, now: Date, calendar cal: Calendar = .current) throws -> Span {
        guard let s = normalize(start) else { throw ParseError(message: "start is required. " + formatHelp) }
        let e = normalize(end)

        var from: Date
        var to: Date
        var at: Date?
        if e == nil, let part = dayPart(s, now: now, cal: cal) ?? namedRange(s, now: now, cal: cal) {
            (from, to) = part
        } else {
            guard let p = point(s, now: now, cal: cal) else {
                throw ParseError(message: "Couldn't understand start '\(s)'. " + formatHelp)
            }
            from = p.date
            if let e {
                guard let q = point(e, now: now, cal: cal) else {
                    throw ParseError(message: "Couldn't understand end '\(e)'. " + formatHelp)
                }
                to = q.dateOnly ? (cal.date(byAdding: .day, value: 1, to: q.date) ?? q.date) : q.date
                if to <= from, !q.dateOnly { to = cal.date(byAdding: .day, value: 1, to: to) ?? to }  // "23:00" to "01:00"
            } else if p.dateOnly {
                to = cal.date(byAdding: .day, value: 1, to: from) ?? from.addingTimeInterval(86_400)
            } else {
                from = p.date.addingTimeInterval(-1_800)
                to = p.date.addingTimeInterval(1_800)
                at = p.date
            }
        }
        if to > now { to = now }
        guard from < to else { throw ParseError(message: "That time range is in the future (the current time is \(stamp(now, cal)).") }
        return Span(from: from, to: to, at: at)
    }

    // MARK: Points

    static func point(_ raw: String, now: Date, cal: Calendar) -> Point? {
        var s = raw
        if s == "now" { return Point(date: now, dateOnly: false) }

        // "90 minutes ago", "2h ago", "3 days ago"
        if let m = match(#"^(\d+(?:\.\d+)?)\s*(m|min|mins|minute|minutes|h|hr|hrs|hour|hours|d|day|days)\s+ago$"#, s) {
            guard let n = Double(m[1]) else { return nil }
            let unit = m[2]
            let seconds = unit.hasPrefix("d") ? 86_400.0 : (unit.hasPrefix("h") ? 3_600.0 : 60.0)
            return Point(date: now.addingTimeInterval(-n * seconds), dateOnly: false)
        }

        // today / yesterday [at <time>]
        if let m = match(#"^(today|yesterday)(?:\s+(?:at\s+)?(.+))?$"#, s) {
            let day = cal.startOfDay(for: m[1] == "today" ? now : (cal.date(byAdding: .day, value: -1, to: now) ?? now))
            return combine(day: day, time: m[2], cal: cal)
        }

        // <time> today / <time> yesterday   ("12:30 today", "3pm yesterday")
        if let m = match(#"^(.+?)\s+(today|yesterday)$"#, s), timeOfDay(m[1]) != nil {
            let day = cal.startOfDay(for: m[2] == "today" ? now : (cal.date(byAdding: .day, value: -1, to: now) ?? now))
            return combine(day: day, time: m[1], cal: cal)
        }

        // "Dec 12", "december 12 9am", "Sat Dec 12 09:00", "12 Dec"
        if let (day, time) = monthDay(s, now: now, cal: cal) { return combine(day: day, time: time, cal: cal) }

        // [last] <weekday> [at <time>]
        if let m = match(#"^(last\s+)?(monday|tuesday|wednesday|thursday|friday|saturday|sunday)(?:\s+(?:at\s+)?(.+))?$"#, s),
           let idx = ["sunday", "monday", "tuesday", "wednesday", "thursday", "friday", "saturday"].firstIndex(of: m[2]) {
            let today = cal.startOfDay(for: now)
            var back = (cal.component(.weekday, from: today) - 1 - idx + 7) % 7   // 0 = today
            if back == 0, !m[1].isEmpty { back = 7 }
            let day = cal.date(byAdding: .day, value: -back, to: today) ?? today
            return combine(day: day, time: m[3], cal: cal)
        }

        // ISO-ish: 2026-12-14, 2026-12-14T15:00, 2026-12-14 15:00:30, with optional Z / offset / fraction
        s = s.replacingOccurrences(of: #"(?:z|[+-]\d{2}:?\d{2})$"#, with: "", options: .regularExpression)
        s = s.replacingOccurrences(of: #"\.\d+$"#, with: "", options: .regularExpression)
        if let m = match(#"^(\d{4})-(\d{1,2})-(\d{1,2})(?:[t\s]+(\d{1,2}):(\d{2})(?::(\d{2}))?)?$"#, s),
           let y = Int(m[1]), let mo = Int(m[2]), let d = Int(m[3]) {
            var c = DateComponents(year: y, month: mo, day: d)
            let hasTime = !m[4].isEmpty
            c.hour = Int(m[4]) ?? 0
            c.minute = Int(m[5]) ?? 0
            c.second = Int(m[6]) ?? 0
            guard let date = cal.date(from: c) else { return nil }
            return Point(date: date, dateOnly: !hasTime)
        }

        if let m = match(#"^(\d{4})-(\d{1,2})-(\d{1,2})[t\s]+(.+)$"#, s), let y = Int(m[1]), let mo = Int(m[2]), let d = Int(m[3]),
           let day = cal.date(from: DateComponents(year: y, month: mo, day: d)) {
            return combine(day: day, time: m[4], cal: cal)
        }

        // bare time of day: today, or yesterday if that would be in the future ("at 3pm" said at 2pm)
        if let (h, mi) = timeOfDay(s) {
            let day = cal.startOfDay(for: now)
            guard var date = cal.date(bySettingHour: h, minute: mi, second: 0, of: day) else { return nil }
            if date > now.addingTimeInterval(300) { date = cal.date(byAdding: .day, value: -1, to: date) ?? date }
            return Point(date: date, dateOnly: false)
        }
        return nil
    }

    private static let monthAbbreviations = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]

    /// "dec 12 [time]" or "12 dec [time]", with an optional leading weekday. No year: the latest such date that isn't in the future.
    private static func monthDay(_ raw: String, now: Date, cal: Calendar) -> (Date, String)? {
        let s = raw.replacingOccurrences(of: #"^(?:mon|tue|wed|thu|fri|sat|sun)[a-z]*\.?\s+"#, with: "", options: .regularExpression)
        var month = 0
        var day = 0
        var time = ""
        if let m = match(#"^([a-z]{3,9})\.?\s+(\d{1,2})(?:st|nd|rd|th)?(?:\s+(?:at\s+)?(.+))?$"#, s),
           let idx = monthAbbreviations.firstIndex(of: String(m[1].prefix(3))), let d = Int(m[2]) {
            (month, day, time) = (idx + 1, d, m[3])
        } else if let m = match(#"^(\d{1,2})(?:st|nd|rd|th)?\s+([a-z]{3,9})\.?(?:\s+(?:at\s+)?(.+))?$"#, s),
                  let idx = monthAbbreviations.firstIndex(of: String(m[2].prefix(3))), let d = Int(m[1]) {
            (month, day, time) = (idx + 1, d, m[3])
        } else {
            return nil
        }
        let year = cal.component(.year, from: now)
        guard var date = cal.date(from: DateComponents(year: year, month: month, day: day)) else { return nil }
        if date > now.addingTimeInterval(86_400), let earlier = cal.date(from: DateComponents(year: year - 1, month: month, day: day)) { date = earlier }
        return (date, time)
    }

    private static func combine(day: Date, time: String, cal: Calendar) -> Point? {
        if time.isEmpty { return Point(date: day, dateOnly: true) }
        guard let (h, m) = timeOfDay(time), let d = cal.date(bySettingHour: h, minute: m, second: 0, of: day) else { return nil }
        return Point(date: d, dateOnly: false)
    }

    /// "3pm", "3:15 pm", "15:00", "noon", "midnight". A bare number like "3" is rejected as ambiguous.
    static func timeOfDay(_ raw: String) -> (Int, Int)? {
        let s = raw.replacingOccurrences(of: ".", with: "")
        if s == "noon" { return (12, 0) }
        if s == "midnight" { return (0, 0) }
        guard let m = match(#"^(\d{1,2})(?::(\d{2}))?\s*(am|pm)?$"#, s), var h = Int(m[1]) else { return nil }
        let minute = Int(m[2]) ?? 0
        guard minute < 60 else { return nil }
        if !m[3].isEmpty {
            guard (1...12).contains(h) else { return nil }
            if m[3] == "pm", h != 12 { h += 12 }
            if m[3] == "am", h == 12 { h = 0 }
        } else {
            guard !m[2].isEmpty, h < 24 else { return nil }   // need "15:00" form without am/pm
        }
        return (h, minute)
    }

    // MARK: Day parts

    private static func dayPart(_ s: String, now: Date, cal: Calendar) -> (Date, Date)? {
        guard let m = match(#"^(?:(today|yesterday)\s+)?(?:this\s+)?(morning|afternoon|evening)$"#, s) else { return nil }
        let base = cal.startOfDay(for: m[1] == "yesterday" ? (cal.date(byAdding: .day, value: -1, to: now) ?? now) : now)
        let (a, b): (Int, Int) = m[2] == "morning" ? (5, 12) : (m[2] == "afternoon" ? (12, 18) : (18, 24))
        guard let from = cal.date(byAdding: .hour, value: a, to: base), let to = cal.date(byAdding: .hour, value: b, to: base) else { return nil }
        return (from, to)
    }

    // MARK: Multi-day ranges

    /// "this week" (Monday to now), "last week", "last 7 days", "past 3 hours", "this month", "last month".
    private static func namedRange(_ s: String, now: Date, cal: Calendar) -> (Date, Date)? {
        let today = cal.startOfDay(for: now)
        if let m = match(#"^(this|current|last|previous)\s+week$"#, s) {
            let sinceMonday = (cal.component(.weekday, from: today) + 5) % 7
            guard let monday = cal.date(byAdding: .day, value: -sinceMonday, to: today) else { return nil }
            if m[1] == "this" || m[1] == "current" { return (monday, now) }
            guard let previous = cal.date(byAdding: .day, value: -7, to: monday) else { return nil }
            return (previous, monday)
        }
        if let m = match(#"^(?:last|past|previous)\s+(\d+|a|one)\s+(day|days|week|weeks|hour|hours)$"#, s) {
            let n = Double(m[1]) ?? 1
            let unit = m[2].hasPrefix("w") ? 7 * 86_400.0 : (m[2].hasPrefix("d") ? 86_400.0 : 3_600.0)
            return (now.addingTimeInterval(-n * unit), now)
        }
        if s == "past week" { return (now.addingTimeInterval(-7 * 86_400), now) }
        if s == "past month" { return (now.addingTimeInterval(-30 * 86_400), now) }
        if s == "this month" || s == "current month" {
            guard let first = cal.date(from: cal.dateComponents([.year, .month], from: today)) else { return nil }
            return (first, now)
        }
        if s == "last month" || s == "previous month" {
            guard let first = cal.date(from: cal.dateComponents([.year, .month], from: today)),
                  let previous = cal.date(byAdding: .month, value: -1, to: first) else { return nil }
            return (previous, first)
        }
        return nil
    }

    // MARK: Helpers

    private static func normalize(_ s: String?) -> String? {
        guard var t = s?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !t.isEmpty, t != "null", t != "none" else { return nil }
        t = t.replacingOccurrences(of: ",", with: " ")
        t = t.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        if t.hasPrefix("at ") { t.removeFirst(3) }
        return t
    }

    /// Capture groups as strings (empty for groups that didn't participate); nil if no match.
    private static func match(_ pattern: String, _ s: String) -> [String]? {
        guard let re = try? NSRegularExpression(pattern: pattern),
              let m = re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            Range(m.range(at: i), in: s).map { String(s[$0]) } ?? ""
        }
    }

    static func stamp(_ d: Date, _ cal: Calendar = .current) -> String {
        let f = DateFormatter()
        f.calendar = cal
        f.dateFormat = "EEEE yyyy-MM-dd HH:mm"
        return f.string(from: d)
    }
}
