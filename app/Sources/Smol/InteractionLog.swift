import Foundation

/// Append-only JSONL of questions, answers and thumbs up/down, kept locally.
/// It is the dataset for a later LoRA fine-tune. Screenshots are NOT stored.
enum InteractionLog {
    private static let queue = DispatchQueue(label: "smol.interaction-log")
    static var fileURL: URL { Config.supportDir.appendingPathComponent("interactions.jsonl") }

    static func write(_ record: [String: Any]) {
        queue.async {
            var record = record
            record["ts"] = ISO8601DateFormatter().string(from: Date())
            guard let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) else { return }
            let url = fileURL
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
            }
            guard let handle = try? FileHandle(forWritingTo: url) else { return }
            defer { try? handle.close() }
            _ = try? handle.seekToEnd()
            try? handle.write(contentsOf: data + Data([0x0A]))
        }
    }
}
