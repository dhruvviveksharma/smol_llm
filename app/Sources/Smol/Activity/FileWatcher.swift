import CoreServices
import Foundation

/// Watches the project folders for file changes with FSEvents. This only tells us WHICH files
/// changed and when, never their contents. Build output, dependency folders, editor swap files and
/// credential-looking names are filtered out before anything is passed on.
final class FileWatcher: @unchecked Sendable {
    struct Change {
        var path: String
        var kind: String   // created, modified, deleted, renamed
    }

    private let roots: [String]
    private let latency: CFTimeInterval
    private let queue: DispatchQueue
    private let handler: @Sendable ([Change]) -> Void
    private var stream: FSEventStreamRef?

    static let ignoredComponents: Set<String> = [
        ".git", "node_modules", ".build", "build", "dist", "target", "DerivedData", "__pycache__", ".venv", "venv",
        ".next", ".nuxt", ".cache", ".gradle", ".idea", ".vscode", "Pods", ".pytest_cache", ".mypy_cache",
        ".ruff_cache", ".tox", ".eggs", ".terraform", "coverage", ".DS_Store",
    ]
    private static let ignoredSuffixes = [".swp", ".swo", ".tmp", ".pyc", ".o", ".class", ".log", "~", ".lock", ".sqlite-wal", ".sqlite-shm"]
    private static let credentialNames = [".env", ".npmrc", ".pypirc", ".netrc", "id_rsa", "id_ed25519", "credentials", "secrets"]
    private static let credentialSuffixes = [".pem", ".key", ".p12", ".pfx", ".keystore", ".kdbx"]

    init(roots: [String], latency: CFTimeInterval = 5, queue: DispatchQueue, handler: @escaping @Sendable ([Change]) -> Void) {
        self.roots = roots
        self.latency = latency
        self.queue = queue
        self.handler = handler
    }

    /// True if this path is worth a record.
    static func isInteresting(_ path: String) -> Bool {
        let parts = path.split(separator: "/").map(String.init)
        guard let name = parts.last else { return false }
        if parts.contains(where: { ignoredComponents.contains($0) }) { return false }
        if ignoredSuffixes.contains(where: { name.hasSuffix($0) }) { return false }
        let lower = name.lowercased()
        if credentialNames.contains(where: { lower == $0 || lower.hasPrefix($0 + ".") }) { return false }
        if credentialSuffixes.contains(where: { lower.hasSuffix($0) }) { return false }
        if name.hasPrefix(".#") || (name.hasPrefix("#") && name.hasSuffix("#")) { return false }   // editor lock files
        return true
    }

    @discardableResult
    func start() -> Bool {
        guard stream == nil, !roots.isEmpty else { return stream != nil }
        var context = FSEventStreamContext(version: 0, info: Unmanaged.passUnretained(self).toOpaque(),
                                           retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, _ in
            guard let info else { return }
            let watcher = Unmanaged<FileWatcher>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self) as? [String] ?? []
            var changes: [Change] = []
            for i in 0..<min(count, list.count) {
                let f = flags[i]
                guard f & UInt32(kFSEventStreamEventFlagItemIsFile) != 0 else { continue }   // files only
                let kind: String
                if f & UInt32(kFSEventStreamEventFlagItemRemoved) != 0 { kind = "deleted" }
                else if f & UInt32(kFSEventStreamEventFlagItemCreated) != 0 { kind = "created" }
                else if f & UInt32(kFSEventStreamEventFlagItemRenamed) != 0 { kind = "renamed" }
                else if f & UInt32(kFSEventStreamEventFlagItemModified) != 0 { kind = "modified" }
                else { continue }
                guard FileWatcher.isInteresting(list[i]) else { continue }
                changes.append(Change(path: list[i], kind: kind))
            }
            if !changes.isEmpty { watcher.handler(changes) }
        }
        let flags = UInt32(kFSEventStreamCreateFlagFileEvents | kFSEventStreamCreateFlagNoDefer | kFSEventStreamCreateFlagUseCFTypes)
        guard let s = FSEventStreamCreate(nil, callback, &context, roots as CFArray,
                                          FSEventStreamEventId(kFSEventStreamEventIdSinceNow), latency, flags) else { return false }
        FSEventStreamSetDispatchQueue(s, queue)
        guard FSEventStreamStart(s) else {
            FSEventStreamInvalidate(s)
            FSEventStreamRelease(s)
            return false
        }
        stream = s
        return true
    }

    func stop() {
        guard let s = stream else { return }
        FSEventStreamStop(s)
        FSEventStreamInvalidate(s)
        FSEventStreamRelease(s)
        stream = nil
    }

    deinit { stop() }
}
