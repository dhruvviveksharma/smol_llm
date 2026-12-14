import AppKit
import SwiftUI

@MainActor
final class AssistantViewModel: ObservableObject {
    enum Phase { case idle, waiting, answering, done }
    enum ScreenState: Equatable {
        case capturing
        case ready(String)
        case noAccess
        case failed(String)
    }

    @Published var query = ""
    @Published var lastQuestion = ""
    @Published var answer = ""
    @Published var thinkingChars = 0
    @Published var phase: Phase = .idle
    @Published var errorText: String?
    @Published var stats: String?
    @Published var feedback: Int?
    @Published var screenState: ScreenState = .capturing
    @Published var selectionChars = 0
    @Published var useScreen = true
    @Published var focusToken = 0
    @Published var think: Bool = UserDefaults.standard.bool(forKey: "think") {
        didSet { UserDefaults.standard.set(think, forKey: "think") }
    }

    private let client = OllamaClient()
    private var ctx: ScreenContext?
    private var messages: [[String: Any]] = []
    private var captureTask: Task<Void, Never>?
    private var streamTask: Task<Void, Never>?
    private var logID = UUID().uuidString

    // MARK: summon

    /// Called each time the panel opens: fresh conversation, fresh screenshot.
    func summon(app: NSRunningApplication?, selectedText: String?) {
        cancel()
        resetConversation()
        ctx = nil
        selectionChars = selectedText?.count ?? 0
        useScreen = true
        screenState = .capturing
        focusToken += 1

        captureTask = Task { [weak self] in
            var captured = await ScreenCapturer.capture(app: app)
            captured.selectedText = selectedText
            guard let self, !Task.isCancelled else { return }
            self.ctx = captured
            if captured.png != nil {
                let title = (captured.windowTitle?.isEmpty == false) ? " — \(captured.windowTitle!)" : ""
                self.screenState = .ready("\(captured.appName)\(title)")
            } else if !ScreenCapturer.hasScreenAccess {
                self.screenState = .noAccess
            } else {
                self.screenState = .failed(captured.captureNote ?? "No screenshot")
            }
        }
    }

    // MARK: ask

    func send() {
        let question = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !question.isEmpty, phase != .waiting, phase != .answering else { return }
        query = ""
        lastQuestion = question
        answer = ""
        thinkingChars = 0
        errorText = nil
        stats = nil
        feedback = nil
        phase = .waiting
        logID = UUID().uuidString

        let think = self.think
        let attachScreen = useScreen
        streamTask = Task { [weak self] in
            guard let self else { return }
            await self.captureTask?.value  // never race the screenshot

            let wasFirst = self.messages.isEmpty
            if wasFirst {
                self.messages = ChatBuilder.firstTurn(question: question, ctx: attachScreen ? self.ctx : nil)
            } else {
                self.messages.append(["role": "user", "content": question])
            }
            let sent = self.messages
            let started = Date()
            var firstAnswerAt: Date?
            var evalCount: Int?
            var evalNs: Int64?

            do {
                for try await chunk in self.client.stream(messages: sent, think: think) {
                    self.thinkingChars += chunk.thinking.count
                    if !chunk.content.isEmpty {
                        if firstAnswerAt == nil { firstAnswerAt = Date() }
                        self.answer += chunk.content
                        self.phase = .answering
                    }
                    if chunk.done {
                        evalCount = chunk.evalCount
                        evalNs = chunk.evalDurationNs
                    }
                }
                let total = Date().timeIntervalSince(started)
                let firstWord = firstAnswerAt.map { $0.timeIntervalSince(started) } ?? total
                var parts = [think ? "Think" : "Fast", String(format: "%.1fs to first word", firstWord)]
                if let evalCount, let evalNs, evalNs > 0 {
                    parts.append(String(format: "%.0f tok/s", Double(evalCount) / (Double(evalNs) / 1e9)))
                }
                self.stats = parts.joined(separator: " · ")
                self.messages.append(["role": "assistant", "content": self.answer])
                self.phase = .done
                self.log(question: question, think: think, screen: attachScreen, firstWord: firstWord, total: total, tokens: evalCount)
            } catch is CancellationError {
                self.dropFailedTurn(wasFirst)
            } catch {
                self.dropFailedTurn(wasFirst)
                self.errorText = Self.friendly(error)
                self.phase = .done
            }
        }
    }

    private func dropFailedTurn(_ wasFirst: Bool) {
        if wasFirst { messages = [] } else if messages.last?["role"] as? String == "user" { messages.removeLast() }
    }

    private static func friendly(_ error: Error) -> String {
        if let urlError = error as? URLError,
            [.cannotConnectToHost, .cannotFindHost, .networkConnectionLost, .notConnectedToInternet].contains(urlError.code)
        {
            return OllamaError.unreachable.errorDescription ?? "Can't reach Ollama."
        }
        return error.localizedDescription
    }

    // MARK: controls

    func cancel() {
        streamTask?.cancel()
        streamTask = nil
    }

    /// ⌘K: new conversation, same screenshot.
    func clear() {
        cancel()
        resetConversation()
    }

    private func resetConversation() {
        query = ""
        lastQuestion = ""
        answer = ""
        thinkingChars = 0
        errorText = nil
        stats = nil
        feedback = nil
        messages = []
        phase = .idle
    }

    func rate(_ value: Int) {
        feedback = (feedback == value) ? nil : value
        InteractionLog.write(["type": "feedback", "id": logID, "value": feedback ?? 0])
    }

    func copyAnswer() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(answer, forType: .string)
    }

    func grantScreenAccess() { ScreenCapturer.requestScreenAccess() }

    private func log(question: String, think: Bool, screen: Bool, firstWord: Double, total: Double, tokens: Int?) {
        var record: [String: Any] = [
            "type": "interaction", "id": logID, "model": Config.model, "think": think,
            "question": question, "answer": answer, "had_screenshot": screen && ctx?.png != nil,
            "selection_chars": selectionChars, "first_word_ms": Int(firstWord * 1000), "total_ms": Int(total * 1000),
        ]
        if let app = ctx?.appName { record["app"] = app }
        if let title = ctx?.windowTitle { record["window"] = title }
        if let tokens { record["tokens"] = tokens }
        InteractionLog.write(record)
    }

    /// Sample state for headless layout snapshots (see SelfTest.swift).
    func loadDemo() {
        screenState = .ready("Dashboard Demo — Service Health - prod-eu-west")
        lastQuestion = "Which services have a p95 latency above 300 ms?"
        answer =
            "Two services are above 300 ms p95:\n\n* **checkout-api**: 380 ms\n* **billing-worker**: 1,450 ms\n\n`billing-worker` is also the one with the active error-rate alert (7.6%)."
        phase = .done
        stats = "Fast · 0.4s to first word · 91 tok/s"
    }
}
