import Foundation

/// A file a tool actually returned. The chat window shows these as cards (with Reveal in Finder);
/// they come from tool results, never from paths or links the model wrote itself.
struct FileRef: Codable, Equatable, Sendable {
    var path: String
    var name: String
    var kind: String?
    var size: Int64?
    /// Last modified, seconds since 1970.
    var modified: Double?
    /// True when the file matched on text inside it rather than on its name.
    var matchedText = false
    /// iCloud placeholder that is not downloaded to this Mac.
    var inCloudOnly = false
}

/// What a tool returns: the text the model reads, plus any structured file hits for the UI.
struct ToolResult {
    var text: String
    var files: [FileRef] = []
}

/// Every tool the model can call, behind one door. Each tool is read-only: it never changes, opens
/// or runs anything. Tool output is untrusted data (titles, file names and file contents are
/// written by other people), so each set wraps and cleans what it returns.
final class ToolRegistry: @unchecked Sendable {
    let activity: ActivityTools?
    let files: FileTools?
    let system: SystemTools?

    /// The registry the app offers (set by the app delegate; nil = no tools at all).
    nonisolated(unsafe) static var shared: ToolRegistry?

    init(activity: ActivityTools?, files: FileTools? = nil, system: SystemTools? = nil) {
        self.activity = activity
        self.files = files
        self.system = system
    }

    /// True when any tool beyond activity recall is offered (the prompt then names them).
    var hasComputerTools: Bool { files != nil || system != nil }

    /// The tools to offer for one question. The file and system tools are attached only when the question looks
    /// like it is about files or this Mac, or the previous answer used them (so "read the second one" works).
    ///
    /// Why: every tool definition is prompt the small model has to carry, and it measurably costs accuracy on
    /// ordinary questions. "What is 17 * 23?" was right 99/120 times with the activity tools alone, 61/80 with
    /// find_files added and 39/80 with all five tools, while the routing eval stayed at 100% either way. Gated,
    /// an ordinary question gets exactly the activity-only setup. False positives ("Explain what a PDF is") are
    /// cheap: the routing eval checks the model still answers those directly.
    func offered(for question: String, recentComputerUse: Bool) -> ToolRegistry {
        guard hasComputerTools, !recentComputerUse, !Self.looksLikeComputerQuestion(question) else { return self }
        let gated = ToolRegistry(activity: activity)
        let fixed = clock
        gated.clockOverride = fixed
        return gated
    }

    /// Set on a gated copy so it keeps the clock of the registry it came from.
    private var clockOverride: (@Sendable () -> Date)?

    static let computerWords: Set<String> = [
        // Files and where they live.
        "file", "files", "folder", "folders", "document", "documents", "doc", "docs", "pdf", "pdfs", "photo", "photos", "picture",
        "pictures", "image", "images", "screenshot", "screenshots", "scan", "scans", "scanned", "download", "downloads", "downloaded",
        "desktop", "icloud", "dropbox", "spreadsheet", "spreadsheets", "excel", "sheet", "sheets", "slides", "presentation", "deck",
        "keynote", "resume", "cv", "invoice", "invoices", "receipt", "receipts", "contract", "lease", "license", "licence", "passport",
        "statement", "statements", "notes", "txt", "csv", "zip", "video", "videos", "movie", "movies", "song", "songs", "copy",
        "saved", "save", "somewhere", "find", "where", "locate", "search", "read",
        // This Mac.
        "disk", "space", "storage", "ssd", "drive", "memory", "ram", "cpu", "processor", "battery", "charge", "charging", "app", "apps",
        "application", "applications", "installed", "install", "version", "running", "process", "processes", "slow", "hot", "uptime",
        "mac", "macbook", "computer", "laptop", "macos",
    ]

    static func looksLikeComputerQuestion(_ question: String) -> Bool {
        question.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) }).contains { computerWords.contains(String($0)) }
    }

    /// Did an answer use the file or system tools? (Read from what is kept with a message, so it works for
    /// saved chats too.)
    static func usedComputerTools(stats: String?, files: [FileRef]) -> Bool {
        !files.isEmpty || ["searched files", "read a file", "checked this Mac"].contains { stats?.contains($0) == true }
    }

    /// The "current time" the prompt and the time-aware tools use; tests pin it to a fixed day.
    var clock: @Sendable () -> Date { clockOverride ?? activity?.clock ?? files?.clock ?? { Date() } }

    var definitions: [[String: Any]] {
        var all: [[String: Any]] = []
        if activity != nil { all += ActivityTools.definitions }
        if files != nil { all += FileTools.definitions }
        if system != nil { all += SystemTools.definitions }
        return all
    }

    var isEmpty: Bool { definitions.isEmpty }

    /// Runs one tool call. Async so a slow lookup (a Spotlight query) never blocks the window: file work is
    /// done on a background queue.
    func execute(_ call: ToolCall) async -> ToolResult {
        switch call.name {
        case "get_activity", "search_activity":
            if let activity { return ToolResult(text: activity.execute(call)) }
            return ToolResult(text: "Error: activity tracking is off, so there is no activity record to search.")
        case "find_files", "read_file":
            guard let files else { return ToolResult(text: "Error: file search is not available.") }
            return await Self.background { files.execute(call) }
        case "system_info":
            guard let system else { return ToolResult(text: "Error: system information is not available.") }
            return await Self.background { system.execute(call) }
        default:
            return ToolResult(text: "Error: unknown tool '\(call.name)'. Available: \(definitions.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }.joined(separator: ", ")).")
        }
    }

    /// The line shown while a tool runs.
    static func statusText(for tool: String) -> String {
        switch tool {
        case "get_activity", "search_activity": return ActivityTools.statusText(for: tool)
        case "find_files", "read_file": return FileTools.statusText(for: tool)
        case "system_info": return SystemTools.statusText(for: tool)
        default: return "Looking that up…"
        }
    }

    /// A few words for the stats line under an answer ("looked up activity · searched files").
    static func summary(of toolsUsed: [String]) -> String? {
        var parts: [String] = []
        func add(_ s: String) { if !parts.contains(s) { parts.append(s) } }
        for t in toolsUsed {
            switch t {
            case "get_activity", "search_activity": add("looked up activity")
            case "find_files": add("searched files")
            case "read_file": add("read a file")
            case "system_info": add("checked this Mac")
            default: add("used a tool")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    private static func background<T>(_ work: @escaping () -> T) async -> T {
        nonisolated(unsafe) let box = work
        return await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { continuation.resume(returning: box()) }
        }
    }
}
