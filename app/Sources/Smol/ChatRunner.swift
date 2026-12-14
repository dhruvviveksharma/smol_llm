import Foundation

/// One user turn against the model, including any tool calls it makes on the way.
/// Shared by the app and the self-tests so both exercise exactly the same loop.
///
/// Flow: stream the reply; if the model asks for tools, run them (read-only), append the
/// results as `tool` messages and let it continue, up to `maxRounds` times. The visible answer
/// is only ever the last round's text, so a preamble like "let me check" is discarded.
@MainActor
struct ChatRunner {
    let client: OllamaClient
    var tools: ToolRegistry?
    var maxRounds = 4

    /// Most file cards shown under one answer.
    static let maxFileCards = 8

    struct Outcome {
        var messages: [[String: Any]]   // conversation including this turn's tool traffic and final answer
        var answer: String
        var thinkingChars = 0
        var toolsUsed: [String] = []
        var toolArguments: [[String: Any]] = []
        /// Files the tools returned this turn (deduplicated, in the order found), for the file cards.
        var files: [FileRef] = []
        var firstAnswerAt: Date?
        var evalCount: Int?
        var evalNs: Int64?
    }

    func run(
        messages: [[String: Any]], think: Bool,
        onAnswer: (String) -> Void = { _ in },
        onThinking: (Int) -> Void = { _ in },
        onTool: (String) -> Void = { _ in }
    ) async throws -> Outcome {
        var msgs = messages
        var out = Outcome(messages: messages, answer: "")

        for round in 0...maxRounds {
            var roundText = ""
            var calls: [ToolCall] = []
            let offer = tools != nil && round < maxRounds  // the last round must answer, not call
            for try await chunk in client.stream(messages: msgs, think: think, tools: offer ? tools?.definitions : nil) {
                out.thinkingChars += chunk.thinking.count
                onThinking(out.thinkingChars)
                if !chunk.content.isEmpty {
                    if out.firstAnswerAt == nil { out.firstAnswerAt = Date() }
                    roundText += chunk.content
                    onAnswer(roundText)
                }
                calls += chunk.toolCalls
                if chunk.done {
                    out.evalCount = chunk.evalCount
                    out.evalNs = chunk.evalDurationNs
                }
            }

            guard !calls.isEmpty, let tools else {
                out.answer = roundText
                break
            }

            // Tool round: drop any preamble from the visible answer, run the tools, feed results back.
            onAnswer("")
            out.firstAnswerAt = nil
            msgs.append([
                "role": "assistant", "content": roundText,
                "tool_calls": calls.map { ["function": ["name": $0.name, "arguments": $0.arguments]] },
            ])
            for call in calls {
                onTool(call.name)
                out.toolsUsed.append(call.name)
                out.toolArguments.append(call.arguments)
                let result = await tools.execute(call)
                for file in result.files where !out.files.contains(where: { $0.path == file.path }) && out.files.count < Self.maxFileCards {
                    out.files.append(file)
                }
                msgs.append(["role": "tool", "tool_name": call.name, "content": result.text])
            }
        }

        msgs.append(["role": "assistant", "content": out.answer])
        out.messages = msgs
        return out
    }
}
