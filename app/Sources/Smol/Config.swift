import Foundation

enum Config {
    static let env = ProcessInfo.processInfo.environment

    static let ollamaBase = URL(string: env["SMOL_OLLAMA_URL"] ?? "http://127.0.0.1:11434")!
    static let model = env["SMOL_MODEL"] ?? "gemma4:e4b-it-q4_K_M"

    /// Context window requested from Ollama. Its default (4096) is tight once a
    /// screenshot and a few turns are in play; 8192 is a modest, deliberate bump.
    static let numCtx = 8192

    /// Longest edge of the screenshot sent to the model, in pixels.
    static let maxImageEdge = 1568

    static let hotkeyLabel = "⌃⌥Space"

    static let pauseHotkeyLabel = "⌃⌥P"

    static let chatHotkeyLabel = "⌃⌥C"

    /// The activity database (events, sessions, summaries). Owner-only.
    static var memoryDBURL: URL { supportDir.appendingPathComponent("memory.sqlite") }

    /// Saved chat-window conversations (kept until deleted). Owner-only; separate from the activity log.
    static var chatsDBURL: URL { supportDir.appendingPathComponent("chats.sqlite") }

    /// ~/Library/Application Support/Smol (owner-only). Holds the interaction log.
    static var supportDir: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = base.appendingPathComponent("Smol", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        return dir
    }
}
