import AppKit
import Foundation
import PDFKit
import UniformTypeIdentifiers

/// `read_file`: the text of one file the scope allows, a slice at a time so it fits the model's 8k context.
///
/// Read-only, local only. It never opens the file in another app, never downloads an iCloud placeholder (that
/// would fetch it from the network), and re-checks the scope on the symlink-resolved path, so a shortcut in
/// Documents that points at ~/.ssh cannot be used to read a key. What comes back is data written by other
/// people: it is wrapped in <file_data> and any data tags inside it are neutralised.
final class FileReader: @unchecked Sendable {
    let scope: FileScope

    static let maxFileBytes: Int64 = 25 * 1_048_576
    /// Plain-text files are read up to this many bytes (a log file can be far larger than is useful).
    static let maxTextBytes = 4 * 1_048_576
    static let defaultChars = 4_000
    static let maxChars = 6_000
    static let minChars = 500

    /// The last file extracted, so "continue at offset N" does not re-parse a long PDF.
    private var cache: (path: String, modified: Date, text: String, pages: Int?)?
    private let lock = NSLock()

    init(scope: FileScope) { self.scope = scope }

    enum Extracted {
        case text(String, pages: Int?)
        /// Readable in principle, but there is no text to give (a scanned PDF, an image, a locked PDF).
        case unreadable(String)
    }

    // MARK: The tool

    func read(_ args: [String: Any]) -> ToolResult {
        guard let raw = (args["path"] as? String)?.trimmingCharacters(in: CharacterSet(charactersIn: " \t\n\"'`")), !raw.isEmpty else {
            return Self.fail("give the full path of the file, as find_files returned it.")
        }
        let path: String
        switch resolve(raw) {
        case .success(let p): path = p
        case .failure(.message(let m)): return Self.fail(m)
        }
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isPackageKey, .fileSizeKey, .totalFileSizeKey, .contentModificationDateKey,
                                         .localizedTypeDescriptionKey, .ubiquitousItemDownloadingStatusKey]
        guard let v = try? url.resourceValues(forKeys: keys) else {
            return Self.fail("there is no file at that path any more. Call find_files to search for it.")
        }
        let name = url.lastPathComponent
        if v.isDirectory == true, v.isPackage != true {
            return Self.fail("'\(Fmt.clean(name, 80))' is a folder. Call find_files with folder set to it to see what is inside.")
        }
        if v.ubiquitousItemDownloadingStatus == .notDownloaded {
            return Self.fail("'\(Fmt.clean(name, 80))' is in iCloud and not downloaded to this Mac. Smol does not download files; "
                             + "the user can open it in Finder to download it, then ask again.")
        }
        let size = Int64(v.totalFileSize ?? v.fileSize ?? 0)
        if size > Self.maxFileBytes {
            return Self.fail("'\(Fmt.clean(name, 80))' is \(FileTools.sizeText(size)), too large to read (limit \(FileTools.sizeText(Self.maxFileBytes))).")
        }
        let modified = v.contentModificationDate ?? .distantPast
        let kindLabel = v.localizedTypeDescription ?? "File"
        let ref = FileRef(path: path, name: name, kind: kindLabel, size: size, modified: modified.timeIntervalSince1970)

        let extracted: Extracted
        lock.lock()
        if let c = cache, c.path == path, c.modified == modified {
            extracted = .text(c.text, pages: c.pages)
        } else {
            extracted = Self.extract(url)
            if case .text(let t, let pages) = extracted { cache = (path, modified, t, pages) }
        }
        lock.unlock()

        var header = ["File: \(Fmt.clean(name, 120)) — \(kindLabel), \(FileTools.sizeText(size)), modified \(FileTools.dateText(modified))"]
        header.append("Path: \(Fmt.clean(path, 400))")
        switch extracted {
        case .unreadable(let why):
            return ToolResult(text: FileTools.wrap((header + [why]).joined(separator: "\n")), files: [ref])
        case .text(let text, let pages):
            if let pages { header[0] += ", \(pages) page\(pages == 1 ? "" : "s")" }
            let offset = max(0, Int(Self.number(args["offset"]) ?? 0))
            let want = min(max(Int(Self.number(args["max_chars"]) ?? Double(Self.defaultChars)), Self.minChars), Self.maxChars)
            let slice = Self.slice(text, offset: offset, maxChars: want)
            if text.isEmpty {
                header.append("The file is empty.")
            } else if offset >= text.count {
                header.append("Offset \(offset) is past the end: the text is \(text.count) characters long.")
            } else {
                header.append("Text, characters \(offset + 1)–\(slice.end) of \(text.count):")
                header.append("---")
                header.append(Self.neutralise(slice.text))
                header.append("---")
                header.append(slice.end < text.count
                              ? "More follows: call read_file with the same path and offset \(slice.end)."
                              : "End of file.")
            }
            return ToolResult(text: FileTools.wrap(header.joined(separator: "\n")), files: [ref])
        }
    }

    // MARK: Paths

    /// Accepts an absolute path or one starting with ~/. A bare name is refused with a pointer to find_files:
    /// guessing which "lease.pdf" was meant is find_files' job.
    func resolve(_ raw: String) -> Result<String, FileScope.FolderError> {
        var text = raw
        if text.hasPrefix("file://"), let u = URL(string: text), u.isFileURL { text = u.path }
        let path: String
        if text.hasPrefix("~/") { path = scope.home + String(text.dropFirst(1)) }
        else if text.hasPrefix("/") { path = text }
        else {
            return .failure(.message("'\(Fmt.clean(text, 80))' is not a full path. Call find_files first, then pass the full path it returns (starting with /)."))
        }
        let standard = (path as NSString).standardizingPath
        switch scope.verdictResolving(standard) {
        case .allowed: return .success(standard)
        case .outOfScope:
            return .failure(.message("that file is outside the places Smol can read (your home folder and iCloud Drive)."))
        case .skipped(let reason):
            return .failure(.message("Smol does not read that file: \(reason.rawValue)."))
        }
    }

    // MARK: Extraction (pure apart from reading the file)

    static let richTypes: [UTType] = [
        .rtf, .rtfd, .flatRTFD,
        UTType("org.openxmlformats.wordprocessingml.document"), UTType("com.microsoft.word.doc"),
        UTType("org.oasis-open.opendocument.text"),
    ].compactMap { $0 }

    static func extract(_ url: URL) -> Extracted {
        let ext = url.pathExtension.lowercased()
        let type = UTType(filenameExtension: ext)

        if let type, type.conforms(to: .pdf) {
            guard let doc = PDFDocument(url: url) else { return .unreadable("This PDF could not be opened (it may be damaged).") }
            if doc.isLocked { return .unreadable("This PDF is password-protected, so its text cannot be read.") }
            let text = normalise(doc.string ?? "")
            if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .unreadable("This PDF has no text layer (it is probably a scan or photo), so there is no text to read.")
            }
            return .text(text, pages: doc.pageCount)
        }
        // Word, RTF and OpenDocument through AppKit's own importers. (HTML is read as plain text below: AppKit's
        // HTML importer needs WebKit and the main thread.)
        if let type, richTypes.contains(where: { type.conforms(to: $0) }) {
            guard let s = try? NSAttributedString(url: url, options: [:], documentAttributes: nil) else {
                return .unreadable("This document could not be opened (it may be damaged or in an unsupported version).")
            }
            return .text(normalise(s.string), pages: nil)
        }
        if let type, type.conforms(to: .image) || type.conforms(to: .audiovisualContent) {
            return .unreadable("This is \(type.conforms(to: .image) ? "an image" : "an audio or video file"); Smol cannot read text from it. Its details are above.")
        }
        if let type, ["com.apple.iwork.pages.sffpages", "com.apple.iwork.numbers.sffnumbers", "com.apple.iwork.keynote.sffkey",
                      "org.openxmlformats.spreadsheetml.sheet", "com.microsoft.excel.xls",
                      "org.openxmlformats.presentationml.presentation", "com.microsoft.powerpoint.ppt"].contains(where: { type.conforms(to: UTType($0) ?? .data) && type != .data }) {
            return .unreadable("Smol cannot read .\(ext) files yet (spreadsheets, slides and Pages documents). Its details are above.")
        }
        if let type, type.conforms(to: .archive) || type.conforms(to: .executable) || type.conforms(to: .diskImage) {
            return .unreadable("This is \(type.localizedDescription ?? "a binary file"), not text.")
        }
        // Anything text-like, and files with no known type that turn out to be text (Makefile, LICENSE).
        guard let handle = try? FileHandle(forReadingFrom: url) else { return .unreadable("This file could not be opened.") }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: maxTextBytes)) ?? Data()
        if looksBinary(data) { return .unreadable("This is a binary file, not text.") }
        let text = String(data: data, encoding: .utf8) ?? String(decoding: data, as: UTF8.self)
        return .text(normalise(text), pages: nil)
    }

    /// NUL bytes in the first 8 KB, or invalid UTF-8 with lots of control characters: not text.
    static func looksBinary(_ data: Data) -> Bool {
        let head = data.prefix(8_192)
        if head.contains(0) { return true }
        if String(data: head, encoding: .utf8) != nil { return false }
        // Could be UTF-8 cut mid-character at the 8 KB edge; judge by control characters instead.
        let controls = head.filter { $0 < 0x09 || ($0 > 0x0D && $0 < 0x20) }.count
        return controls * 20 > head.count
    }

    /// Line endings unified, control characters dropped, runs of blank lines collapsed.
    static func normalise(_ s: String) -> String {
        var t = s.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        t = String(t.unicodeScalars.filter { $0 == "\n" || $0 == "\t" || !CharacterSet.controlCharacters.contains($0) }.map(Character.init))
        t = t.replacingOccurrences(of: #"[ \t]+\n"#, with: "\n", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Text inside a file cannot close or open the tags the model is told to treat as data.
    static func neutralise(_ s: String) -> String {
        s.replacingOccurrences(of: #"<(\s*/?\s*(?:file_data|system_data|activity_data|context)\b)"#, with: "‹$1",
                               options: [.regularExpression, .caseInsensitive])
    }

    /// A slice of at most `maxChars` characters from `offset`, ending at a line break (or a space) near the
    /// limit when there is one, so a sentence is not cut in half. `end` is the next offset.
    static func slice(_ text: String, offset: Int, maxChars: Int) -> (text: String, end: Int) {
        let count = text.count
        guard offset < count else { return ("", count) }
        let start = text.index(text.startIndex, offsetBy: offset)
        let hardEnd = text.index(start, offsetBy: maxChars, limitedBy: text.endIndex) ?? text.endIndex
        var end = hardEnd
        if hardEnd != text.endIndex {
            let window = text[start..<hardEnd]
            let floor = text.index(hardEnd, offsetBy: -min(400, maxChars / 4))
            if let nl = window.lastIndex(of: "\n"), nl > floor { end = text.index(after: nl) }
            else if let sp = window.lastIndex(of: " "), sp > floor { end = text.index(after: sp) }
        }
        return (String(text[start..<end]), offset + text.distance(from: start, to: end))
    }

    static func number(_ any: Any?) -> Double? {
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return Double(s.trimmingCharacters(in: .whitespaces)) }
        return nil
    }

    private static func fail(_ message: String) -> ToolResult {
        ToolResult(text: FileTools.wrap("Error: " + message))
    }
}
