import Foundation
import UniformTypeIdentifiers

/// File lookups for the model: `find_files` (Spotlight, by name or text inside files) and `read_file`
/// (the text of one file, in slices; see FileReader). Read-only: it never
/// opens, moves, changes or runs anything. Everything returned is wrapped in <file_data> tags and cleaned,
/// because file names and file contents are written by other people.
final class FileTools: @unchecked Sendable {
    let scope: FileScope
    let index: FileIndex
    /// Used when Spotlight cannot run, or finds nothing. Names (and small text files) only.
    let fallback: FileIndex?
    let reader: FileReader
    var clock: @Sendable () -> Date = { Date() }

    static let defaultResults = 8
    static let maxResults = 15
    /// Candidates examined per search (Spotlight order); beyond this the answer says it narrowed.
    static let examineCap = 2_500

    init(scope: FileScope = FileScope(), index: FileIndex = SpotlightIndex(), fallback: FileIndex? = FileSystemIndex()) {
        self.scope = scope
        self.index = index
        self.fallback = fallback
        self.reader = FileReader(scope: scope)
    }

    // MARK: Definitions sent to the model

    static let definitions: [[String: Any]] = [findFilesDefinition, readFileDefinition]

    private static func property(_ description: String) -> [String: Any] {
        ["type": "string", "description": description]
    }

    private static var findFilesDefinition: [String: Any] {
        var props: [String: Any] = [:]
        props["query"] = property("Words from the file name or its text, e.g. 'driving license'. Leave empty to list by kind, folder, date or size.")
        props["kind"] = property("pdf, image, document, spreadsheet, presentation, text, code, audio, video, archive, folder or app")
        props["folder"] = property("Downloads, Documents, Desktop, iCloud Drive, a folder name, or a path. Omit to search everywhere.")
        props["modified_after"] = property("Date or phrase, e.g. 'last week', 'yesterday', '2026-12-01'")
        props["modified_before"] = property("Date or phrase, same formats")
        props["min_size_mb"] = property("Only files at least this many MB")
        props["sort"] = property("relevance (default), recent, oldest or largest")
        props["limit"] = property("How many to return (default 8, max 15)")
        var function: [String: Any] = [:]
        function["name"] = "find_files"
        function["description"] =
            "Find files on this Mac by name or by text inside them. Use for 'find my driving license', 'where is my lease PDF', "
            + "'photos from last week', 'biggest files in Downloads'. Searches your home folder and iCloud Drive. "
            + "Returns name, type, size, date and full path."
        function["parameters"] = ["type": "object", "properties": props, "required": [String]()] as [String: Any]
        return ["type": "function", "function": function]
    }

    private static var readFileDefinition: [String: Any] {
        var props: [String: Any] = [:]
        props["path"] = property("Full path of the file, exactly as find_files returned it")
        props["offset"] = property("Character to start at, for reading on (default 0)")
        props["max_chars"] = property("How much to read (default 4000, max 6000)")
        var function: [String: Any] = [:]
        function["name"] = "read_file"
        function["description"] =
            "Read the text of one file found with find_files: documents, PDFs, notes, code. Use for 'what does my lease say about pets'. "
            + "Long files come in parts; the result says which offset to read next."
        function["parameters"] = ["type": "object", "properties": props, "required": ["path"]] as [String: Any]
        return ["type": "function", "function": function]
    }

    static func statusText(for tool: String) -> String { tool == "read_file" ? "Reading the file…" : "Searching your files…" }

    // MARK: Execution

    func execute(_ call: ToolCall) -> ToolResult {
        switch call.name {
        case "find_files": return find(call.arguments, now: clock())
        case "read_file": return reader.read(call.arguments)
        default: return ToolResult(text: Self.wrap("Error: unknown file tool '\(Fmt.clean(call.name, 40))'. Available: find_files, read_file."))
        }
    }

    static func wrap(_ body: String) -> String { "<file_data>\n\(body)\n</file_data>" }

    private func arg(_ args: [String: Any], _ key: String) -> String? {
        if let s = args[key] as? String { let t = s.trimmingCharacters(in: .whitespacesAndNewlines); return t.isEmpty ? nil : t }
        if let n = args[key] as? NSNumber { return n.stringValue }
        return nil
    }

    enum Sort: String { case relevance, recent, oldest, largest }

    /// A candidate with what ranking and display need.
    struct Info {
        var path: String
        var name: String
        var isDirectory: Bool
        var size: Int64
        var modified: Date
        var kindLabel: String
        var nameHits = 0
        var cloudOnly = false
    }

    // MARK: find_files

    private func find(_ args: [String: Any], now: Date) -> ToolResult {
        let rawQuery = arg(args, "query") ?? ""
        let tokens = Self.tokens(from: rawQuery)
        let kindArg = arg(args, "kind")
        let kind = FileKind.parse(kindArg)
        let sort = Sort(rawValue: (arg(args, "sort") ?? "").lowercased()) ?? (tokens.isEmpty ? .recent : .relevance)
        let limit = min(max(Int(arg(args, "limit") ?? "") ?? Self.defaultResults, 1), Self.maxResults)
        var notes: [String] = []
        if let kindArg, kind == nil { notes.append("Note: '\(Fmt.clean(kindArg, 30))' is not a file kind I know, so kind was ignored.") }

        var after: Date?, before: Date?
        do {
            if let s = arg(args, "modified_after") { after = try TimeParser.resolve(start: s, end: nil, now: now).from }
            if let s = arg(args, "modified_before") { before = try TimeParser.resolve(start: s, end: nil, now: now).from }
        } catch let e as TimeParser.ParseError {
            return ToolResult(text: Self.wrap("Error: " + e.message))
        } catch { return ToolResult(text: Self.wrap("Error: \(error)")) }
        var minSize: Int64?
        if let mb = arg(args, "min_size_mb"), let v = Double(mb), v > 0 { minSize = Int64(v * 1_048_576) }

        var folderPath: String?
        var scopeLabel = "your home folder and iCloud Drive"
        if let folder = arg(args, "folder") {
            switch scope.resolveFolder(folder) {
            case .success(let path):
                if path != scope.home { folderPath = path; scopeLabel = Self.tilde(path, home: scope.home) }
            case .failure(.message(let m)): return ToolResult(text: Self.wrap("Error: " + m))
            }
        }
        if tokens.isEmpty, kind == nil, folderPath == nil, after == nil, before == nil, minSize == nil {
            return ToolResult(text: Self.wrap("Error: give some words to search for, or at least a kind, folder, date or size."))
        }

        let roots = folderPath.map { [$0] } ?? scope.searchRoots()
        let includeHomeLevel = folderPath == nil
        var query = FileQuery(tokens: tokens, matchAll: true, kind: kind, after: after, before: before, minSize: minSize)

        var run = gatherTiered(query, roots: roots, includeHomeLevel: includeHomeLevel, sort: sort, limit: limit, now: now)
        if run.infos.isEmpty, tokens.count >= 2 {
            query.matchAll = false
            let looser = gatherTiered(query, roots: roots, includeHomeLevel: includeHomeLevel, sort: sort, limit: limit, now: now)
            if !looser.infos.isEmpty {
                run = looser
                notes.append("No file matched every word, so these match some of them.")
            }
        }
        if run.indexFailed { notes.append("Spotlight is not available, so only file names (and small text files) were searched.") }

        var infos = run.infos
        for i in infos.indices {
            let folded = FileSystemIndex.fold(infos[i].name)
            infos[i].nameHits = tokens.filter { folded.contains($0) }.count
        }
        Self.rank(&infos, sort: sort, tokenCount: tokens.count)

        let total = infos.count
        var shown = Array(infos.prefix(limit))
        for i in shown.indices { shown[i].cloudOnly = Self.isCloudOnly(shown[i].path) }

        let phrase = rawQuery.isEmpty ? "(no words)" : "\"\(Fmt.clean(rawQuery, 80))\""
        var out = ["Files matching \(phrase) in \(scopeLabel)\(kind.map { ", kind: \($0.rawValue)" } ?? ""). Matches are by file name or by text inside the file."]
        out += notes

        if shown.isEmpty {
            out.append("No files matched. Spotlight finds file names and the text inside documents; photos and scans are usually found by file name only. "
                       + "Try other words or spellings (license/licence), a single word, or drop the kind and folder filters.")
        } else {
            for (i, f) in shown.enumerated() {
                var details = [f.kindLabel, f.isDirectory ? nil : Self.sizeText(f.size), "modified " + Self.dateText(f.modified)].compactMap { $0 }
                if f.cloudOnly { details.append("in iCloud, not downloaded to this Mac") }
                let how = tokens.isEmpty ? "" : (f.nameHits == tokens.count || (!query.matchAll && f.nameHits > 0) ? " [name match]" : " [matched text inside]")
                out.append("\(i + 1). \(Fmt.clean(f.name, 120)) — \(details.joined(separator: ", "))\(how)")
                out.append("   \(Fmt.clean(f.path, 400))")
            }
            if total > shown.count {
                out.append("Showing \(shown.count) of \(total) matches\(run.truncated ? " or more" : ""). Narrow with kind, folder or dates to see others.")
            }
        }
        if run.hidden > 0 {
            out.append("\(run.hidden) other match\(run.hidden == 1 ? "" : "es") were skipped (credential files, hidden folders, code dependencies or app bundles).")
        }
        let refs = shown.map { f -> FileRef in
            FileRef(path: f.path, name: f.name, kind: f.kindLabel, size: f.isDirectory ? nil : f.size, modified: f.modified.timeIntervalSince1970,
                    matchedText: !tokens.isEmpty && f.nameHits == 0, inCloudOnly: f.cloudOnly)
        }
        return ToolResult(text: Self.wrap(out.joined(separator: "\n")), files: refs)
    }

    // MARK: Gathering

    struct Gathered {
        var infos: [Info] = []
        var hidden = 0
        var truncated = false
        var indexFailed = false
    }

    /// "Largest" and "recent" cannot be sorted by Spotlight, so ask for progressively looser size or date
    /// limits until enough files come back.
    private func gatherTiered(_ base: FileQuery, roots: [String], includeHomeLevel: Bool, sort: Sort, limit: Int, now: Date) -> Gathered {
        var tiers: [FileQuery] = [base]
        switch sort {
        case .largest where base.minSize == nil:
            tiers = [200, 20, 1].map { var q = base; q.minSize = Int64($0) * 1_048_576; return q } + [base]
        case .recent where base.after == nil:
            tiers = [2, 14, 120].map { var q = base; q.after = now.addingTimeInterval(-Double($0) * 86_400); return q } + [base]
        default: break
        }
        var last = Gathered()
        for tier in tiers {
            last = gather(tier, roots: roots, includeHomeLevel: includeHomeLevel)
            if last.infos.count >= limit { break }
        }
        return last
    }

    private func gather(_ query: FileQuery, roots: [String], includeHomeLevel: Bool) -> Gathered {
        var g = Gathered()
        var result = index.candidates(query, roots: roots)
        if result.failed || (result.paths.isEmpty && !query.tokens.isEmpty), let fallback {
            let walked = fallback.candidates(query, roots: roots)
            if result.failed { g.indexFailed = true }
            result.paths += walked.paths
            result.truncated = result.truncated || walked.truncated
        }
        var paths = result.paths
        if includeHomeLevel {
            paths += scope.homeLevelFiles().filter { FileSystemIndex.matches(name: ($0 as NSString).lastPathComponent, query: query) }
        }
        g.truncated = result.truncated

        var seen = Set<String>()
        var examined = 0
        for raw in paths {
            let path = (raw as NSString).standardizingPath
            guard seen.insert(path).inserted else { continue }
            // Judged by where a link really points as well as by its own name: a shortcut inside Documents
            // that leads to ~/.ssh must not be listed.
            switch scope.verdictResolving(path) {
            case .allowed: break
            case .skipped: g.hidden += 1; continue
            case .outOfScope:
                if scope.verdict(path) == .allowed { g.hidden += 1 }   // a link that leaves scope
                continue
            }
            examined += 1
            if examined > Self.examineCap { g.truncated = true; break }
            guard let info = Self.info(for: path) else { continue }
            if let kind = query.kind, !kind.matches(path: path, isDirectory: info.isDirectory) { continue }
            if let min = query.minSize, info.size < min || info.isDirectory { continue }
            if let a = query.after, info.modified < a { continue }
            if let b = query.before, info.modified > b { continue }
            g.infos.append(info)
        }
        return g
    }

    // MARK: Ranking and formatting (pure, tested)

    static func rank(_ infos: inout [Info], sort: Sort, tokenCount: Int) {
        switch sort {
        case .relevance:
            infos.sort { a, b in
                if a.nameHits != b.nameHits { return a.nameHits > b.nameHits }
                if a.isDirectory != b.isDirectory { return !a.isDirectory }   // documents before folders at equal relevance
                return a.modified > b.modified
            }
        case .recent: infos.sort { $0.modified > $1.modified }
        case .oldest: infos.sort { $0.modified < $1.modified }
        case .largest: infos.sort { $0.size > $1.size }
        }
    }

    /// Lowercased words safe to place inside a Spotlight query: letters, digits, `_` and `-` only.
    static func tokens(from raw: String) -> [String] {
        let skip = ActivityDB.stopwords.union([
            "file", "files", "folder", "folders", "document", "documents", "doc", "docs", "find", "show", "look", "copy",
            "please", "any", "all", "named", "called", "containing", "mac", "computer", "laptop", "somewhere", "saved", "stored",
        ])
        var out: [String] = []
        let pieces = raw.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "'" || $0 == "’") })
        for piece in pieces {
            var w = String(piece).replacingOccurrences(of: "'", with: "").replacingOccurrences(of: "’", with: "")
            w = w.trimmingCharacters(in: CharacterSet(charactersIn: "-_"))
            guard w.count >= 2, !skip.contains(w), !out.contains(w) else { continue }
            out.append(w)
        }
        return Array(out.prefix(6))
    }

    static func info(for path: String) -> Info? {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .contentModificationDateKey, .localizedTypeDescriptionKey]
        guard let v = try? url.resourceValues(forKeys: keys) else { return nil }
        let isDir = (v.isDirectory ?? false) && !(v.isPackage ?? false)
        let ext = url.pathExtension
        let label = v.localizedTypeDescription ?? (isDir ? "Folder" : (ext.isEmpty ? "File" : ext.uppercased() + " file"))
        return Info(path: path, name: url.lastPathComponent, isDirectory: isDir, size: Int64(v.fileSize ?? 0),
                    modified: v.contentModificationDate ?? .distantPast, kindLabel: label)
    }

    static func isCloudOnly(_ path: String) -> Bool {
        let v = try? URL(fileURLWithPath: path).resourceValues(forKeys: [.ubiquitousItemDownloadingStatusKey])
        return v?.ubiquitousItemDownloadingStatus == .notDownloaded
    }

    static func tilde(_ path: String, home: String) -> String {
        path == home ? "~" : (path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path)
    }

    static func sizeText(_ bytes: Int64) -> String {
        ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file)
    }

    static func dateText(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "MMM d yyyy HH:mm"
        return f.string(from: d)
    }
}
