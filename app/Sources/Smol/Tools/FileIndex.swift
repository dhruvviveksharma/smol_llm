import Foundation
import UniformTypeIdentifiers

/// The kinds of file a question can ask for ("my lease PDF", "photos from last week").
enum FileKind: String, CaseIterable, Sendable {
    case pdf, image, document, spreadsheet, presentation, text, code, audio, video, archive, folder, app

    /// Uniform type identifiers Spotlight and the local check both use.
    var contentTypes: [String] {
        switch self {
        case .pdf: return ["com.adobe.pdf"]
        case .image: return ["public.image"]
        case .document:
            return ["com.adobe.pdf", "org.openxmlformats.wordprocessingml.document", "com.microsoft.word.doc",
                    "com.apple.iwork.pages.sffpages", "public.rtf", "org.oasis-open.opendocument.text"]
        case .spreadsheet:
            return ["org.openxmlformats.spreadsheetml.sheet", "com.microsoft.excel.xls", "com.apple.iwork.numbers.sffnumbers",
                    "public.comma-separated-values-text"]
        case .presentation:
            return ["org.openxmlformats.presentationml.presentation", "com.microsoft.powerpoint.ppt", "com.apple.iwork.keynote.key"]
        case .text: return ["public.plain-text"]
        case .code: return ["public.source-code"]
        case .audio: return ["public.audio"]
        case .video: return ["public.movie"]
        case .archive: return ["public.archive"]
        case .folder: return ["public.folder"]
        case .app: return ["com.apple.application-bundle"]
        }
    }

    /// Accepts the words a model or a person would use.
    static func parse(_ raw: String?) -> FileKind? {
        guard let raw else { return nil }
        let w = raw.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if let direct = FileKind(rawValue: w) { return direct }
        switch w {
        case "pdfs": return .pdf
        case "photo", "photos", "picture", "pictures", "images", "screenshot", "screenshots": return .image
        case "doc", "docs", "documents", "word", "pages": return .document
        case "sheet", "sheets", "excel", "numbers", "csv", "spreadsheets": return .spreadsheet
        case "slides", "slide", "deck", "keynote", "powerpoint", "presentations": return .presentation
        case "txt", "note", "notes", "markdown": return .text
        case "source", "script", "scripts", "source code": return .code
        case "music", "song", "songs", "sound": return .audio
        case "movie", "movies", "videos", "film": return .video
        case "zip", "zips", "archives", "compressed": return .archive
        case "folders", "directory", "directories": return .folder
        case "application", "applications", "apps": return .app
        default: return nil
        }
    }

    /// The same test done locally, so results do not depend on Spotlight having honoured the filter.
    func matches(path: String, isDirectory: Bool) -> Bool {
        let url = URL(fileURLWithPath: path)
        switch self {
        case .folder: return isDirectory && url.pathExtension.lowercased() != "app"
        case .app: return url.pathExtension.lowercased() == "app"
        default:
            guard let type = UTType(filenameExtension: url.pathExtension.lowercased()) else { return false }
            return contentTypes.contains { UTType($0).map { type.conforms(to: $0) } ?? false }
        }
    }
}

/// What to look for. The tokens are already cleaned to letters, digits, `_` and `-`, so they are safe to
/// place inside a Spotlight query string.
struct FileQuery: Sendable {
    var tokens: [String] = []
    /// True: every word must match (name or text). False: any word.
    var matchAll = true
    var kind: FileKind?
    var after: Date?
    var before: Date?
    var minSize: Int64?
}

struct IndexResult: Sendable {
    var paths: [String] = []
    /// More matched than were returned.
    var truncated = false
    /// The index could not run at all (Spotlight off, tool missing, timed out with nothing).
    var failed = false
}

/// Something that can list candidate files for a query. Spotlight in the app; a plain folder walk in
/// tests and as a fallback when Spotlight is off. Callers filter, rank and check scope themselves.
protocol FileIndex: Sendable {
    func candidates(_ query: FileQuery, roots: [String]) -> IndexResult
}

// MARK: - Spotlight

struct SpotlightIndex: FileIndex {
    var executable = "/usr/bin/mdfind"
    var timeout: TimeInterval = 5
    /// Most output read per place; the process is stopped past this.
    var maxBytes = 3_000_000

    /// The Spotlight query for `query`. Pure (and tested): the tokens were whitelisted, so nothing the model
    /// wrote can break out of the quotes.
    static func predicate(_ q: FileQuery) -> String {
        var clauses: [String] = []
        if !q.tokens.isEmpty {
            let each = q.tokens.map { "(kMDItemDisplayName == \"*\($0)*\"cd || kMDItemTextContent == \"\($0)*\"cd)" }
            clauses.append("(" + each.joined(separator: q.matchAll ? " && " : " || ") + ")")
        }
        if let kind = q.kind {
            clauses.append("(" + kind.contentTypes.map { "kMDItemContentTypeTree == \"\($0)\"" }.joined(separator: " || ") + ")")
        }
        if let after = q.after { clauses.append("kMDItemFSContentChangeDate >= $time.iso(\(iso(after)))") }
        if let before = q.before { clauses.append("kMDItemFSContentChangeDate <= $time.iso(\(iso(before)))") }
        if let size = q.minSize, size > 0 { clauses.append("kMDItemFSSize >= \(size)") }
        return clauses.isEmpty ? "kMDItemContentTypeTree == \"public.item\"" : clauses.joined(separator: " && ")
    }

    private static func iso(_ d: Date) -> String {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f.string(from: d)
    }

    func candidates(_ query: FileQuery, roots: [String]) -> IndexResult {
        var result = IndexResult()
        let predicate = Self.predicate(query)
        var anySucceeded = false
        for root in roots {
            let one = run(predicate: predicate, root: root)
            if one.ok { anySucceeded = true }
            result.paths += one.paths
            if one.truncated { result.truncated = true }
        }
        result.failed = !anySucceeded && !roots.isEmpty
        return result
    }

    private func run(predicate: String, root: String) -> (paths: [String], truncated: Bool, ok: Bool) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-0", "-onlyin", root, predicate]   // an argument array: no shell is involved
        let out = Pipe()
        process.standardOutput = out
        process.standardError = FileHandle.nullDevice
        do { try process.run() } catch { return ([], false, false) }

        let killer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: killer)
        var data = Data()
        var truncated = false
        let reader = out.fileHandleForReading
        while true {
            let chunk = reader.availableData
            if chunk.isEmpty { break }
            data.append(chunk)
            if data.count > maxBytes { truncated = true; process.terminate(); break }
        }
        process.waitUntilExit()
        killer.cancel()
        let ok = truncated || process.terminationStatus == 0
        let paths = data.split(separator: 0).compactMap { String(data: Data($0), encoding: .utf8) }
        return (paths, truncated, ok)
    }
}

// MARK: - Plain folder walk

/// Walks folders and matches names (and, for small text files, their contents). Slow next to Spotlight,
/// so it has a time budget; used by tests, and as the fallback when Spotlight is off or finds nothing.
struct FileSystemIndex: FileIndex {
    var budget: TimeInterval = 4
    var maxVisited = 250_000
    var scanText = true
    /// Text files larger than this are not read.
    var maxTextBytes = 256 * 1_024

    func candidates(_ query: FileQuery, roots: [String]) -> IndexResult {
        var result = IndexResult()
        let deadline = Date().addingTimeInterval(budget)
        var visited = 0
        let fm = FileManager.default
        for root in roots {
            guard let walker = fm.enumerator(
                at: URL(fileURLWithPath: root), includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            while let url = walker.nextObject() as? URL {
                visited += 1
                if visited > maxVisited || Date() > deadline { result.truncated = true; break }
                let name = url.lastPathComponent
                if FileWatcher.ignoredComponents.contains(name) { walker.skipDescendants(); continue }
                if Self.matches(name: name, query: query) { result.paths.append(url.path); continue }
                if scanText, !query.tokens.isEmpty, textMatches(url, query) { result.paths.append(url.path) }
            }
        }
        return result
    }

    static func matches(name: String, query: FileQuery) -> Bool {
        if query.tokens.isEmpty { return true }
        let folded = fold(name)
        let hits = query.tokens.filter { folded.contains($0) }.count
        return query.matchAll ? hits == query.tokens.count : hits > 0
    }

    private func textMatches(_ url: URL, _ query: FileQuery) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey]), values.isDirectory != true,
              let size = values.fileSize, size > 0, size <= maxTextBytes,
              let type = UTType(filenameExtension: url.pathExtension.lowercased()), type.conforms(to: .plainText),
              let data = try? Data(contentsOf: url, options: .mappedIfSafe), let text = String(data: data, encoding: .utf8) else { return false }
        let folded = Self.fold(text)
        let hits = query.tokens.filter { folded.contains($0) }.count
        return query.matchAll ? hits == query.tokens.count : hits > 0
    }

    static func fold(_ s: String) -> String {
        s.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
    }
}
