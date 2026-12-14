import Foundation

struct ChatChunk {
    var content = ""
    var thinking = ""
    var done = false
    var evalCount: Int?
    var evalDurationNs: Int64?
    var toolCalls: [ToolCall] = []
}

enum OllamaError: LocalizedError {
    case http(Int, String)
    case server(String)
    case unreachable

    var errorDescription: String? {
        switch self {
        case .http(let code, let body): return "Ollama returned HTTP \(code): \(body)"
        case .server(let msg): return "Ollama error: \(msg)"
        case .unreachable:
            return "Can't reach Ollama at \(Config.ollamaBase.absoluteString). Is the Ollama app running?"
        }
    }
}

/// Talks to Ollama's native API (not the OpenAI-compatible one): the native API
/// exposes `think`, `keep_alive` and `num_ctx`, which the app needs.
final class OllamaClient {
    let base: URL
    let model: String

    init(base: URL = Config.ollamaBase, model: String = Config.model) {
        self.base = base
        self.model = model
    }

    private func makeRequest(
        _ path: String, method: String = "POST", body: [String: Any]? = nil, timeout: TimeInterval = 600
    ) throws -> URLRequest {
        var req = URLRequest(url: base.appendingPathComponent(path))
        req.httpMethod = method
        req.timeoutInterval = timeout
        if let body {
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        return req
    }

    private func getJSON(_ path: String) async -> [String: Any]? {
        guard let req = try? makeRequest(path, method: "GET", timeout: 3),
            let (data, resp) = try? await URLSession.shared.data(for: req),
            (resp as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    func isUp() async -> Bool { await getJSON("api/version") != nil }

    func hasModel() async -> Bool {
        let json = await getJSON("api/tags")
        let models = (json?["models"] as? [[String: Any]]) ?? []
        return models.contains { ($0["name"] as? String) == model || ($0["model"] as? String) == model }
    }

    func isLoaded() async -> Bool {
        let json = await getJSON("api/ps")
        let models = (json?["models"] as? [[String: Any]]) ?? []
        return models.contains { ($0["name"] as? String) == model }
    }

    /// Load the model and keep it resident (keep_alive -1) with the same num_ctx the
    /// chats use, so the first real question doesn't trigger a reload.
    func preload() async {
        let body: [String: Any] = [
            "model": model, "keep_alive": -1, "stream": false, "options": ["num_ctx": Config.numCtx],
        ]
        guard let req = try? makeRequest("api/generate", body: body, timeout: 300) else { return }
        _ = try? await URLSession.shared.data(for: req)
    }

    /// Free the model's memory (called when the app quits).
    func unload() async {
        let body: [String: Any] = ["model": model, "keep_alive": 0, "stream": false]
        guard let req = try? makeRequest("api/generate", body: body, timeout: 5) else { return }
        _ = try? await URLSession.shared.data(for: req)
    }

    func stream(messages: [[String: Any]], think: Bool, tools: [[String: Any]]? = nil) -> AsyncThrowingStream<ChatChunk, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    var body: [String: Any] = [
                        "model": model, "messages": messages, "stream": true, "think": think,
                        "keep_alive": -1, "options": ["num_ctx": Config.numCtx],
                    ]
                    if let tools, !tools.isEmpty { body["tools"] = tools }
                    let req = try makeRequest("api/chat", body: body)
                    let (bytes, resp) = try await URLSession.shared.bytes(for: req)
                    guard let http = resp as? HTTPURLResponse else { throw OllamaError.unreachable }
                    if http.statusCode != 200 {
                        var text = ""
                        for try await line in bytes.lines { text += line }
                        throw OllamaError.http(http.statusCode, String(text.prefix(300)))
                    }
                    for try await line in bytes.lines {
                        guard let data = line.data(using: .utf8),
                            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
                        else { continue }
                        if let err = obj["error"] as? String { throw OllamaError.server(err) }
                        var chunk = ChatChunk()
                        if let m = obj["message"] as? [String: Any] {
                            chunk.content = m["content"] as? String ?? ""
                            chunk.thinking = m["thinking"] as? String ?? ""
                            for call in (m["tool_calls"] as? [[String: Any]]) ?? [] {
                                guard let fn = call["function"] as? [String: Any], let name = fn["name"] as? String else { continue }
                                var args = fn["arguments"] as? [String: Any] ?? [:]
                                if args.isEmpty, let text = fn["arguments"] as? String, let data = text.data(using: .utf8),
                                   let parsed = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                                    args = parsed
                                }
                                chunk.toolCalls.append(ToolCall(name: name, arguments: args))
                            }
                        }
                        chunk.done = obj["done"] as? Bool ?? false
                        chunk.evalCount = (obj["eval_count"] as? NSNumber)?.intValue
                        chunk.evalDurationNs = (obj["eval_duration"] as? NSNumber)?.int64Value
                        continuation.yield(chunk)
                    }
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
