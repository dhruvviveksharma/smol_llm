import Foundation

/// The hand-off point for the opt-in zsh hook (memory/shell/smol-hook.zsh).
///
/// The hook appends one tab-separated line per command to `shell-inbox.tsv`, but only while the
/// flag file `shell-hook-enabled` exists. This side creates the flag while tracking is on and
/// removes it on pause or quit, so a paused tracker never receives commands. Smol takes the inbox
/// by renaming it (atomic), parses it, filters it through `PrivacyFilter`, and deletes it. Raw
/// text never stays on disk longer than one tick, and the folder is owner-only.
struct ShellInbox {
    let dir: URL
    var inbox: URL { dir.appendingPathComponent("shell-inbox.tsv") }
    var flag: URL { dir.appendingPathComponent("shell-hook-enabled") }
    private var taken: URL { dir.appendingPathComponent("shell-inbox.reading") }

    /// ts, exit status, duration (ms), folder, terminal app, command
    struct Entry: Equatable {
        var ts: Double
        var exitCode: Int
        var durationMs: Int
        var cwd: String
        var terminal: String
        var command: String
    }

    static let maxBytes = 1_000_000
    static let maxEntriesPerPass = 500

    /// Shells that report `$TERM_PROGRAM` under a machine name.
    static let terminalNames: [String: String] = [
        "Apple_Terminal": "Terminal", "iTerm.app": "iTerm2", "ghostty": "Ghostty", "vscode": "VS Code",
        "WezTerm": "WezTerm", "Hyper": "Hyper", "tmux": "tmux", "WarpTerminal": "Warp", "kitty": "kitty",
    ]

    func setEnabled(_ on: Bool) {
        let fm = FileManager.default
        if on {
            try? fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            if !fm.fileExists(atPath: flag.path) {
                fm.createFile(atPath: flag.path, contents: Data(), attributes: [.posixPermissions: 0o600])
            }
        } else {
            try? fm.removeItem(at: flag)
        }
    }

    /// Takes everything the hook has written so far and removes it from disk.
    func take() -> String? {
        let fm = FileManager.default
        if fm.fileExists(atPath: inbox.path) {
            // A leftover from a crash is read first, then replaced.
            if fm.fileExists(atPath: taken.path) { try? fm.removeItem(at: taken) }
            do { try fm.moveItem(at: inbox, to: taken) } catch { return nil }
        }
        guard fm.fileExists(atPath: taken.path) else { return nil }
        defer { try? fm.removeItem(at: taken) }
        guard let data = try? Data(contentsOf: taken), data.count <= Self.maxBytes else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    /// Drops whatever is waiting without reading it ("forget").
    func discard() {
        try? FileManager.default.removeItem(at: inbox)
        try? FileManager.default.removeItem(at: taken)
    }

    static func parse(_ text: String) -> [Entry] {
        var out: [Entry] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: true) {
            let f = line.split(separator: "\t", maxSplits: 5, omittingEmptySubsequences: false)
            guard f.count == 6, let ts = Double(f[0]), let rc = Int(f[1]) else { continue }
            let ms = Int(f[2]) ?? 0
            let command = String(f[5]).trimmingCharacters(in: .whitespaces)
            guard !command.isEmpty else { continue }
            out.append(Entry(ts: ts, exitCode: rc, durationMs: max(ms, 0), cwd: String(f[3]),
                             terminal: String(f[4]), command: command))
            if out.count >= maxEntriesPerPass { break }
        }
        return out
    }

    /// Commands that add noise, not information, to a timeline.
    static let noise: Set<String> = [
        "cd", "ls", "ll", "la", "pwd", "clear", "cls", "exit", "logout", "true", "false", ":", "fg", "bg", "jobs",
        "which", "whoami", "date", "z", "zi", "reset",
    ]
    static func isNoise(_ command: String) -> Bool {
        let first = command.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init)?.lowercased() ?? ""
        let words = command.split(whereSeparator: { $0 == " " || $0 == "\t" })
        return noise.contains(first) && words.count <= 2 && !command.contains("|") && !command.contains(">")
    }
}
