import Foundation

/// Maps a working directory to a project name: the first folder under a watched root
/// (e.g. ~/Downloads/Projects/smol_llm/app -> "smol_llm"), else the nearest ancestor with .git.
///
/// It deliberately avoids touching the disk for paths in macOS-protected folders (Desktop,
/// Documents, Downloads, iCloud Drive): looking inside them from this app would trigger a
/// permission prompt. Watched roots are matched as plain strings, so they need no I/O either.
final class ProjectResolver: @unchecked Sendable {
    private let roots: [String]
    private let lock = NSLock()
    private var cache: [String: String] = [:]  // "" means "no project"

    init(roots: [String]) {
        self.roots = roots.map { ($0 as NSString).standardizingPath }.sorted { $0.count > $1.count }
    }

    func project(forPath raw: String) -> String? {
        let path = (raw as NSString).standardizingPath
        lock.lock()
        if let hit = cache[path] { lock.unlock(); return hit.isEmpty ? nil : hit }
        lock.unlock()

        let result = resolve(path)

        lock.lock()
        if cache.count > 2_000 { cache.removeAll() }
        cache[path] = result ?? ""
        lock.unlock()
        return result
    }

    private func resolve(_ path: String) -> String? {
        for root in roots where path.hasPrefix(root + "/") {
            return path.dropFirst(root.count + 1).split(separator: "/").first.map(String.init)
        }
        if Self.isProtected(path) { return nil }
        let home = NSHomeDirectory()
        var dir = path
        for _ in 0..<8 {
            if dir.isEmpty || dir == "/" || dir == home { return nil }
            if FileManager.default.fileExists(atPath: dir + "/.git") { return (dir as NSString).lastPathComponent }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return nil
    }

    static func isProtected(_ path: String) -> Bool {
        let home = NSHomeDirectory()
        return ["Desktop", "Documents", "Downloads", "Library/Mobile Documents"].contains {
            path == home + "/" + $0 || path.hasPrefix(home + "/" + $0 + "/")
        }
    }
}
