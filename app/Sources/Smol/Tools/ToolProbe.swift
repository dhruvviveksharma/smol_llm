import Foundation

/// Dev aid: `Smol --probe-tool <copy of memory.sqlite> <tool> '<json args>' [--rebuild] [--redact] [--now <ISO local>]`
///
/// Runs one recall tool against a COPY of the activity database and prints what the model would be
/// given. `--rebuild` re-derives sessions with the current rules first (what the app does once after
/// an update); `--redact` masks titles, URLs, commands and summary text so only the shape and times
/// show. Never point it at the live database: it writes (the rebuild), so copy it first.
enum ToolProbe {
    @MainActor
    static func run(args: [String]) -> Int32 {
        guard let i = args.firstIndex(of: "--probe-tool"), args.indices.contains(i + 2) else {
            print("usage: Smol --probe-tool <db copy> <get_activity|search_activity> '<json args>' [--rebuild] [--redact] [--now 2026-12-14T14:00]")
            return 2
        }
        let path = args[i + 1]
        let name = args[i + 2]
        let json = args.indices.contains(i + 3) && !args[i + 3].hasPrefix("--") ? args[i + 3] : "{}"
        guard path.hasSuffix(".sqlite") || path.hasSuffix(".db"), FileManager.default.fileExists(atPath: path) else {
            print("not a database file: \(path)")
            return 2
        }
        guard let db = try? ActivityDB(url: URL(fileURLWithPath: path)) else { print("could not open \(path)"); return 1 }
        guard let obj = (try? JSONSerialization.jsonObject(with: Data(json.utf8))) as? [String: Any] else {
            print("arguments must be a JSON object")
            return 2
        }

        var now = Date()
        if let n = args.firstIndex(of: "--now"), args.indices.contains(n + 1),
           let parsed = TimeParser.point(args[n + 1].lowercased(), now: now, cal: .current) {
            now = parsed.date
        }
        if args.contains("--rebuild") { Sessionizer.rebuild(db: db, now: now.timeIntervalSince1970) }

        let tools = ActivityTools(db: db)
        let fixed = now
        tools.clock = { fixed }
        var output = tools.execute(ToolCall(name: name, arguments: obj))
        if args.contains("--redact") { output = redact(output) }
        print(output)
        return 0
    }

    /// `Smol --probe-ask "<question>" [--times N] [--think] [--no-recall] [--no-tools] [--no-files] [--no-gate] [--computer-prompt full|tags]`: asks the model the same question N times
    /// in the app's exact configuration (recall prompt + tools, on an empty scratch store) and prints each answer.
    /// For measuring how often a small model gets something wrong, instead of guessing from one run.
    @MainActor
    static func ask(args: [String]) async -> Int32 {
        guard let i = args.firstIndex(of: "--probe-ask"), args.indices.contains(i + 1) else {
            print("usage: Smol --probe-ask \"<question>\" [--times N] [--think] [--no-recall] [--no-tools] [--no-files] [--computer-prompt full|tags]")
            return 2
        }
        let question = args[i + 1]
        var times = 5
        if let t = args.firstIndex(of: "--times"), args.indices.contains(t + 1), let n = Int(args[t + 1]) { times = max(1, min(n, 50)) }
        let think = args.contains("--think")
        let recall = !args.contains("--no-recall")

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("smol-ask-\(UUID().uuidString).sqlite")
        defer { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: scratch.path + suffix) } }
        guard let db = try? ActivityDB(url: scratch) else { print("could not open scratch store"); return 1 }
        let computer = !args.contains("--no-files")
        Prompts.applyStyleFlag(args)
        let all = recall && !args.contains("--no-tools")
            ? ToolRegistry(activity: ActivityTools(db: db), files: computer ? FileTools() : nil, system: computer ? SystemTools() : nil) : nil
        // As the app does: file and system tools only for questions that look like they need them.
        let tools = args.contains("--no-gate") ? all : all?.offered(for: question, recentComputerUse: false)
        print("tools offered: \(tools?.definitions.compactMap { ($0["function"] as? [String: Any])?["name"] as? String }.joined(separator: ", ") ?? "none")")
        let client = OllamaClient()
        guard await client.isUp(), await client.hasModel() else { print("Ollama or the model is not available"); return 1 }
        for n in 1...times {
            do {
                let a = try await SelfTest.ask(client, ChatBuilder.firstTurn(question: question, ctx: nil, recall: recall, computer: tools?.hasComputerTools ?? false), think: think, registry: tools)
                print("\(n). tools=\(a.toolsUsed) \(a.content.replacingOccurrences(of: "\n", with: " ").prefix(110))")
            } catch {
                print("\(n). error: \(error.localizedDescription)")
            }
        }
        return 0
    }

    /// Keeps times, apps, counts and structure; hides what other people wrote (titles, URLs, commands, summaries).
    static func redact(_ text: String) -> String {
        text.split(separator: "\n", omittingEmptySubsequences: false).map { raw -> String in
            var line = String(raw)
            if line.hasPrefix("- "), let colon = line.firstIndex(of: ":"), let space = line[colon...].firstIndex(of: " ") {
                line = String(line[..<space]) + " …"                                  // summary text
            }
            if let bar = line.range(of: " | ") { line = String(line[..<bar.lowerBound]) + " | …" }   // page/command digest
            line = line.replacingOccurrences(of: #""[^"]*""#, with: "\"…\"", options: .regularExpression)
            line = line.replacingOccurrences(of: #"\b[\w-]+(?:\.[\w-]+)+(?:/\S*)?"#, with: "‹url›", options: .regularExpression)
            return line
        }.joined(separator: "\n")
    }
}
