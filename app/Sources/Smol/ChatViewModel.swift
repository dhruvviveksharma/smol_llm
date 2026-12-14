import AppKit
import SwiftUI

/// The conversation behind the chat window: several turns, kept until "New chat".
///
/// Same model, recall tools and tool loop as the quick panel (`ChatRunner`), but no screenshot: the
/// chat window is itself in front, so there is nothing else to look at. Between turns only the plain
/// question/answer text is kept (tool results are fetched again if a follow-up needs them), and the
/// history is trimmed to fit the model's context window.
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

    var isBusy: Bool { phase != .idle }

    /// Plain user/assistant text of finished turns, oldest first (no tool traffic).
    private(set) var history: [[String: Any]] = []
    private let client: OllamaClient
    private var streamTask: Task<Void, Never>?

    /// Roughly 3k tokens of earlier conversation; the rest of the 8k window is for the system prompt,
    /// the tool definitions, a tool result and the answer.
    nonisolated static let historyBudgetChars = 12_000

    init(client: OllamaClient = OllamaClient()) {
        self.client = client
    }

    // MARK: Sending

    func send(_ text: String? = nil) {
        let question = (text ?? input).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, !isBusy else { return }
        input = ""
        messages.append(Message(role: .user, text: question))
        let reply = Message(role: .assistant, text: "")
        messages.append(reply)
        let replyID = reply.id
        phase = .waiting
        thinkingChars = 0
        toolStatus = nil

        let think = self.think
        let tools = ActivityTools.shared
        let turn = history + [["role": "user", "content": question]]
        let request: [[String: Any]] = [["role": "system", "content": Self.systemPrompt(recall: tools != nil, now: tools?.clock() ?? Date())]] + turn
        let turnNumber = messages.filter { $0.role == .user }.count
        let started = Date()

        streamTask = Task { [weak self] in
            guard let self else { return }
            do {
                let runner = ChatRunner(client: self.client, tools: tools)
                let outcome = try await runner.run(
                    messages: request, think: think,
                    onAnswer: { [weak self] text in
                        guard let self else { return }
                        self.update(replyID) { $0.text = text }
                        if !text.isEmpty { self.phase = .answering; self.toolStatus = nil }
                    },
                    onThinking: { [weak self] chars in self?.thinkingChars = chars },
                    onTool: { [weak self] name in
                        self?.phase = .waiting
                        self?.toolStatus = ActivityTools.statusText(for: name)
                    })
                // Cancelling ends the stream quietly (no error), so the runner returns what it had: that is "stopped", not "finished".
                try Task.checkCancellation()
                let answer = outcome.answer.trimmingCharacters(in: .whitespacesAndNewlines)
                let total = Date().timeIntervalSince(started)
                let firstWord = outcome.firstAnswerAt.map { $0.timeIntervalSince(started) } ?? total
                var parts = [think ? "Think" : "Fast", String(format: "%.1fs to first word", firstWord)]
                if let n = outcome.evalCount, let ns = outcome.evalNs, ns > 0 {
                    parts.append(String(format: "%.0f tok/s", Double(n) / (Double(ns) / 1e9)))
                }
                if !outcome.toolsUsed.isEmpty { parts.append("looked up activity") }

                if answer.isEmpty {
                    self.update(replyID) { $0.text = ""; $0.note = "The model returned no answer. Try asking again." }
                } else {
                    self.history = Self.trimmed(turn + [["role": "assistant", "content": answer]])
                    self.update(replyID) { $0.text = answer; $0.stats = parts.joined(separator: " · ") }
                    Self.log(turn: turnNumber, question: question, answer: answer, think: think, firstWord: firstWord, total: total,
                             tokens: outcome.evalCount, tools: outcome.toolsUsed)
                }
                self.toolStatus = nil
                self.phase = .idle
            } catch is CancellationError {
                self.finishStopped(replyID, turn: turn)
            } catch let error as URLError where error.code == .cancelled {
                self.finishStopped(replyID, turn: turn)
            } catch {
                self.update(replyID) { $0.text = ""; $0.note = AssistantViewModel.friendly(error); $0.isError = true }
                self.toolStatus = nil
                self.phase = .idle
            }
        }
    }

    /// Keeps whatever was already written, marked as stopped, and remembers it for follow-ups.
    private func finishStopped(_ replyID: UUID, turn: [[String: Any]]) {
        let partial = messages.first { $0.id == replyID }?.text.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if partial.isEmpty {
            messages.removeAll { $0.id == replyID }
        } else {
            update(replyID) { $0.text = partial; $0.note = "Stopped." }
            history = Self.trimmed(turn + [["role": "assistant", "content": partial]])
        }
        toolStatus = nil
        phase = .idle
    }

    func stop() { streamTask?.cancel() }

    /// ⌘K: a clean conversation.
    func newChat() {
        streamTask?.cancel()
        streamTask = nil
        messages = []
        history = []
        input = ""
        toolStatus = nil
        thinkingChars = 0
        phase = .idle
        focusToken += 1
    }

    func copy(_ message: Message) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(message.text, forType: .string)
    }

    private func update(_ id: UUID, _ change: (inout Message) -> Void) {
        guard let i = messages.firstIndex(where: { $0.id == id }) else { return }
        change(&messages[i])
    }

    // MARK: Prompt, history, log

    static func systemPrompt(recall: Bool, now: Date) -> String {
        Prompts.chat + (recall ? Prompts.recall(now: now) : "")
    }

    /// Drops the oldest whole turns (user + assistant) until the history fits the budget; always keeps the last turn.
    nonisolated static func trimmed(_ history: [[String: Any]], budget: Int = historyBudgetChars) -> [[String: Any]] {
        var h = history
        func size() -> Int { h.reduce(0) { $0 + (($1["content"] as? String)?.count ?? 0) } }
        while h.count > 2, size() > budget { h.removeFirst(2) }
        return h
    }

    /// Text only. Tool results (your activity) are never written here, only which tools ran.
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

    func loadDemo() {
        func user(_ t: String) -> Message { Message(role: .user, text: t) }
        func bot(_ t: String, stats: String? = nil) -> Message { Message(role: .assistant, text: t, stats: stats) }
        messages = [
            user("What was I doing this morning?"),
            bot("Between 07:35 and 10:10 you were mostly in **Google Chrome**, then **Xcode** until about noon:\n\n* 07:35–09:10 browsing (ChatGPT, Gmail, a Q4 roadmap doc)\n* 09:59 a commit in `smol_llm`\n* 10:30–12:05 editing `AppDelegate.swift`", stats: "Fast · 1.9s to first word · 84 tok/s · looked up activity"),
            user("Show me how to debounce a function in Swift"),
            bot("Here's a small debouncer using a cancellable `Task`:\n\n```swift\nfinal class Debouncer {\n    private var task: Task<Void, Never>?\n    func call(after delay: Duration, _ work: @escaping @Sendable () -> Void) {\n        task?.cancel()\n        task = Task {\n            try? await Task.sleep(for: delay)\n            if !Task.isCancelled { work() }\n        }\n    }\n}\n```\n\nEach call cancels the previous one, so only the last call in a burst runs.", stats: "Fast · 0.6s to first word · 91 tok/s"),
        ]
        phase = .idle
    }
}
