import AppKit
import SwiftUI

/// The conversations behind the chat window: the one on screen, plus the saved ones in the sidebar.
///
/// Same model, tools and tool loop as the quick panel (`ChatRunner`), but no screenshot: the chat window is
/// itself in front, so there is nothing else to look at. Between turns only the plain question/answer text is
/// kept (tool results are fetched again if a follow-up needs them), and the history is trimmed to fit the
/// model's context window.
///
/// Saving (when a `ChatStore` is given): a conversation is created on its first message; each message is saved
/// as it completes (the question at send, the answer when it finishes or is stopped). Errors are not saved.
@MainActor
final class ChatViewModel: ObservableObject {
    struct Message: Identifiable, Equatable {
        enum Role { case user, assistant }
        let id = UUID()
        var role: Role
        var text: String
        var stats: String?
        /// Something to tell the person instead of (or after) the text: stopped, an error, no answer.
        var note: String?
        var isError = false
        /// Files the tools returned for this answer (shown as cards).
        var files: [FileRef] = []
    }

    enum Phase { case idle, waiting, answering }

    @Published private(set) var messages: [Message] = []
    @Published var input = ""
    @Published private(set) var phase: Phase = .idle {
        didSet { ChatActivity.mark(self, busy: phase != .idle) }
    }
    @Published private(set) var toolStatus: String?
    @Published private(set) var thinkingChars = 0
    @Published var focusToken = 0
    @Published var think: Bool = UserDefaults.standard.bool(forKey: "chatThink") {
        didSet { UserDefaults.standard.set(think, forKey: "chatThink") }
    }

    // Saved chats (the sidebar).
    @Published private(set) var conversations: [ChatStore.Conversation] = []
    /// The saved conversation on screen; nil for a new chat that has no messages yet.
    @Published private(set) var currentID: Int64?
    @Published private(set) var currentTitle: String?
    @Published var searchText = "" {
        didSet { if searchText != oldValue { reloadConversations() } }
    }

    var isBusy: Bool { phase != .idle }
    var canSave: Bool { store != nil }

    /// Plain user/assistant text of finished turns, oldest first (no tool traffic).
    private(set) var history: [[String: Any]] = []
    private let client: OllamaClient
    let store: ChatStore?
    private var streamTask: Task<Void, Never>?
    /// Bumped whenever the conversation on screen is replaced (new chat, another chat, delete). A reply still
    /// streaming for the old one then changes nothing on screen and nothing in the new chat's history.
    private var generation = 0
    /// "Now", for saving and for grouping the sidebar; tests pin it.
    var clock: () -> Date = { Date() }

    /// Roughly 3k tokens of earlier conversation; the rest of the 8k window is for the system prompt,
    /// the tool definitions, a tool result and the answer.
    nonisolated static let historyBudgetChars = 12_000

    init(client: OllamaClient = OllamaClient(), store: ChatStore? = nil) {
        self.client = client
        self.store = store
        reloadConversations()
    }

    // MARK: Sending

    func send(_ text: String? = nil) {
        let question = (text ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isBusy else { return }
        input = ""
        let askedAt = clock()
        // The file and system tools ride along only when the question (or the previous answer) needs them.
        let recentComputerUse = messages.last { $0.role == .assistant }.map { ToolRegistry.usedComputerTools(stats: $0.stats, files: $0.files) } ?? false
        let tools = ToolRegistry.shared?.offered(for: question, recentComputerUse: recentComputerUse)
        if let store, currentID == nil {
            do {
                let conv = try store.create(title: question, now: askedAt.timeIntervalSince1970)
                currentID = conv.id
                currentTitle = conv.title
            } catch { NSLog("Smol: could not save the chat: \(error)") }
        }
        let conv = currentID
        save(ChatStore.Message(role: .user, text: question, ts: askedAt.timeIntervalSince1970), to: conv)

        messages.append(Message(role: .user, text: question))
        let reply = Message(role: .assistant, text: "")
        messages.append(reply)
        let replyID = reply.id
        phase = .waiting
        thinkingChars = 0
        toolStatus = nil

        let think = self.think
        let turn = history + [["role": "user", "content": question]]
        let request: [[String: Any]] = [["role": "system", "content": Self.systemPrompt(recall: tools != nil, computer: tools?.hasComputerTools ?? false, now: tools?.clock() ?? Date())]] + turn
        let turnNumber = messages.filter { $0.role == .user }.count
        let started = Date()
        let gen = generation

        streamTask = Task { [weak self] in
            guard let self else { return }
            do {
                let runner = ChatRunner(client: self.client, tools: tools)
                let outcome = try await runner.run(
                    messages: request, think: think,
                    onAnswer: { [weak self] text in
                        guard let self, self.generation == gen else { return }
                        self.update(replyID) { $0.text = text }
                        if !text.isEmpty { self.phase = .answering; self.toolStatus = nil }
                    },
                    onThinking: { [weak self] chars in
                        guard let self, self.generation == gen else { return }
                        self.thinkingChars = chars
                    },
                    onTool: { [weak self] name in
                        guard let self, self.generation == gen else { return }
                        self.phase = .waiting
                        self.toolStatus = ToolRegistry.statusText(for: name)
                    })
                // Another chat is on screen now; `interrupt()` already saved what this one had.
                guard self.generation == gen else { return }
                // Cancelling ends the stream quietly (no error), so the runner returns what it had: that is "stopped", not "finished".
                if Task.isCancelled { self.finishStopped(replyID, turn: turn, files: outcome.files, conv: conv); return }
                let answer = outcome.answer.trimmingCharacters(in: .whitespacesAndNewlines)
                let total = Date().timeIntervalSince(started)
                let firstWord = outcome.firstAnswerAt.map { $0.timeIntervalSince(started) } ?? total
                var parts = [think ? "Think" : "Fast", String(format: "%.1fs to first word", firstWord)]
                if let n = outcome.evalCount, let ns = outcome.evalNs, ns > 0 {
                    parts.append(String(format: "%.0f tok/s", Double(n) / (Double(ns) / 1e9)))
                }
                if let used = ToolRegistry.summary(of: outcome.toolsUsed) { parts.append(used) }

                if answer.isEmpty {
                    self.update(replyID) { $0.text = ""; $0.note = "The model returned no answer. Try asking again."; $0.files = outcome.files }
                } else {
                    let stats = parts.joined(separator: " · ")
                    self.history = Self.trimmed(turn + [["role": "assistant", "content": answer]])
                    self.update(replyID) { $0.text = answer; $0.stats = stats; $0.files = outcome.files }
                    self.save(ChatStore.Message(role: .assistant, text: answer, stats: stats, files: outcome.files, ts: self.clock().timeIntervalSince1970), to: conv)
                    Self.log(turn: turnNumber, question: question, answer: answer, think: think, firstWord: firstWord, total: total,
                             tokens: outcome.evalCount, tools: outcome.toolsUsed)
                }
                self.toolStatus = nil
                self.phase = .idle
            } catch is CancellationError {
                guard self.generation == gen else { return }
                self.finishStopped(replyID, turn: turn, conv: conv)
            } catch let error as URLError where error.code == .cancelled {
                guard self.generation == gen else { return }
                self.finishStopped(replyID, turn: turn, conv: conv)
            } catch {
                guard self.generation == gen else { return }
                self.update(replyID) { $0.text = ""; $0.note = AssistantViewModel.friendly(error); $0.isError = true }
                self.toolStatus = nil
                self.phase = .idle
            }
        }
    }

    /// Keeps whatever was already written, marked as stopped, remembers it for follow-ups, and saves it.
    private func finishStopped(_ replyID: UUID, turn: [[String: Any]], files: [FileRef] = [], conv: Int64?) {
        let partial = messages.first { $0.id == replyID }?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if partial.isEmpty, files.isEmpty {
            messages.removeAll { $0.id == replyID }
        } else {
            update(replyID) { $0.text = partial; $0.note = "Stopped."; $0.files = files }
            if !partial.isEmpty { history = Self.trimmed(turn + [["role": "assistant", "content": partial]]) }
            save(ChatStore.Message(role: .assistant, text: partial, note: "Stopped.", files: files, ts: clock().timeIntervalSince1970), to: conv)
        }
        toolStatus = nil
        phase = .idle
    }

    func stop() { streamTask?.cancel() }

    /// Stops a reply that is still streaming because another conversation is about to replace this one: the
    /// partial answer is saved (marked "Stopped."), exactly as the Stop button would, and the old task is
    /// silenced so it cannot touch the next conversation.
    private func interrupt() {
        generation += 1
        guard isBusy else { return }
        streamTask?.cancel()
        streamTask = nil
        if let reply = messages.last, reply.role == .assistant {
            let partial = reply.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !partial.isEmpty {
                save(ChatStore.Message(role: .assistant, text: partial, note: "Stopped.", ts: clock().timeIntervalSince1970), to: currentID)
            }
        }
        toolStatus = nil
        phase = .idle
    }

    // MARK: Conversations

    /// ⌘K: a clean conversation (saved as a new chat once you send something).
    func newChat() {
        interrupt()
        messages = []
        history = []
        input = ""
        currentID = nil
        currentTitle = nil
        toolStatus = nil
        thinkingChars = 0
        phase = .idle
        focusToken += 1
    }

    /// Opens a saved chat. A reply still streaming in the current one is stopped and kept, as with Stop.
    func select(_ id: Int64) {
        guard id != currentID || isBusy else { focusToken += 1; return }
        guard let store, let stored = try? store.messages(id) else { return }
        interrupt()
        messages = stored.map {
            Message(role: $0.role == .user ? .user : .assistant, text: $0.text, stats: $0.stats, note: $0.note, files: $0.files)
        }
        history = Self.history(from: stored)
        currentID = id
        currentTitle = conversations.first { $0.id == id }?.title ?? (try? store.conversation(id))?.title
        toolStatus = nil
        thinkingChars = 0
        phase = .idle
        focusToken += 1
    }

    func rename(_ id: Int64, to title: String) {
        guard let store, !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        do { try store.rename(id, to: title) } catch { NSLog("Smol: rename failed: \(error)") }
        if id == currentID { currentTitle = (try? store.conversation(id))?.title }
        reloadConversations()
        focusToken += 1
    }

    func delete(_ id: Int64) {
        guard let store else { return }
        if id == currentID { newChat() }
        do { try store.delete(id) } catch { NSLog("Smol: delete failed: \(error)") }
        reloadConversations()
    }

    func deleteAll() {
        guard let store else { return }
        newChat()
        do { try store.deleteAll() } catch { NSLog("Smol: delete all failed: \(error)") }
        reloadConversations()
    }

    func reloadConversations() {
        guard let store else { conversations = []; return }
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        conversations = (q.isEmpty ? try? store.list() : try? store.search(q)) ?? []
    }

    var groups: [ChatStore.Group] { ChatStore.groups(conversations, now: clock()) }

    private func save(_ message: ChatStore.Message, to conv: Int64?) {
        guard let store, let conv else { return }
        do { try store.append(message, to: conv) } catch { NSLog("Smol: could not save a message: \(error)") }
        reloadConversations()
    }

    // MARK: Small actions

    func copy(_ message: Message) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.text, forType: .string)
    }

    private func update(_ id: UUID, _ change: (inout Message) -> Void) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        change(&messages[i])
    }

    // MARK: Prompt, history, log

    static func systemPrompt(recall: Bool, computer: Bool = false, now: Date) -> String {
        Prompts.chat + (recall ? Prompts.recall(now: now, computer: computer) : "")
    }

    /// The model's view of a saved chat: each question that got an answer, with that answer (stopped ones
    /// included, as when the chat was live), trimmed to the budget. Unanswered questions are left out.
    nonisolated static func history(from stored: [ChatStore.Message]) -> [[String: Any]] {
        var out: [[String: Any]] = []
        var pendingQuestion: String?
        for m in stored {
            switch m.role {
            case .user: pendingQuestion = m.text
            case .assistant:
                if let q = pendingQuestion, !m.text.isEmpty {
                    out.append(["role": "user", "content": q])
                    out.append(["role": "assistant", "content": m.text])
                }
                pendingQuestion = nil
            }
        }
        return trimmed(out)
    }

    /// Drops the oldest whole turns (user + assistant) until the history fits the budget; always keeps the last turn.
    nonisolated static func trimmed(_ history: [[String: Any]], budget: Int = historyBudgetChars) -> [[String: Any]] {
        var h = history
        func size() -> Int { h.reduce(0) { $0 + (($1["content"] as? String)?.count ?? 0) } }
        while h.count > 2, size() > budget { h.removeFirst(2) }
        return h
    }

    /// Text only. Tool results (your activity, your files) are never written here, only which tools ran.
    private static func log(turn: Int, question: String, answer: String, think: Bool, firstWord: Double, total: Double, tokens: Int?, tools: [String]) {
        var record: [String: Any] = [
            "type": "interaction", "id": UUID().uuidString, "surface": "chat", "turn": turn, "model": Config.model, "think": think,
            "question": question, "answer": answer, "first_word_ms": Int(firstWord * 1000), "total_ms": Int(total * 1000),
        ]
        if let tokens { record["tokens"] = tokens }
        if !tools.isEmpty { record["tools"] = tools }
        InteractionLog.write(record)
    }

    // MARK: Demo (headless snapshots)

    func loadDemo(repo: String? = nil) {
        func user(_ t: String) -> Message { Message(role: .user, text: t) }
        func bot(_ t: String, stats: String? = nil, files: [FileRef] = []) -> Message { Message(role: .assistant, text: t, stats: stats, files: files) }
        var demo = [
            user("What was I doing this morning?"),
            bot("Between 07:35 and 10:10 you were mostly in **Google Chrome**, then **Xcode** until about noon:\n\n* 07:35–09:10 browsing (ChatGPT, Gmail, a Q4 roadmap doc)\n* 09:59 a commit in `smol_llm`\n* 10:30–12:05 editing `AppDelegate.swift`", stats: "Fast · 1.9s to first word · 84 tok/s · looked up activity"),
        ]
        if let repo {
            // Real files from this repository, so the cards show real icons and sizes.
            let refs = ["README.md", "app/README.md", "pyproject.toml"].compactMap { rel -> FileRef? in
                let path = repo + "/" + rel
                guard let info = FileTools.info(for: path) else { return nil }
                return FileRef(path: path, name: info.name, kind: info.kindLabel, size: info.size, modified: info.modified.timeIntervalSince1970)
            }
            demo += [
                user("Where's the README for the Smol app?"),
                bot("There are two: the project overview **README.md** at the top of `smol_llm`, and the app's own **app/README.md**, which covers building and permissions.", stats: "Fast · 1.2s to first word · 88 tok/s · searched files", files: refs),
            ]
        }
        demo += [
            user("Show me how to debounce a function in Swift"),
            bot("Here's a small debouncer using a cancellable `Task`:\n\n```swift\nfinal class Debouncer {\n    private var task: Task<Void, Never>?\n    func call(after delay: Duration, _ work: @escaping @Sendable () -> Void) {\n        task?.cancel()\n        task = Task {\n            try? await Task.sleep(for: delay)\n            if !Task.isCancelled { work() }\n        }\n    }\n}\n```\n\nEach call cancels the previous one, so only the last call in a burst runs.", stats: "Fast · 0.6s to first word · 91 tok/s"),
        ]
        messages = demo
        phase = .idle
    }
}
