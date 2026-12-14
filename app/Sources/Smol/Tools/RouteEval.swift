import Foundation

/// `Smol --selftest-routing [--times N] [--think] [--no-files] [--no-gate] [--computer-prompt full|tags]`: with the app's exact prompt and tool
/// definitions, does the model pick the right tool (or none) for a question? Only the FIRST tool call is
/// looked at and nothing is executed, so it never touches real files or the activity log.
///
/// This exists because a small model gets worse at everything when the prompt or tool list grows (a long
/// recall prompt once cost it 17 * 23). Every new tool or prompt sentence is measured here first.
enum RouteEval {
    struct Case {
        var question: String
        /// Tool names that count as correct. Empty = the model should answer directly with no tool.
        var accept: Set<String>
        var group: String
    }

    static let activity: Set<String> = ["get_activity", "search_activity"]

    static let cases: [Case] = [
        // Questions about what you did: the activity tools.
        Case(question: "What was I doing yesterday afternoon?", accept: activity, group: "activity"),
        Case(question: "What was that PR I was reading at 3pm?", accept: activity, group: "activity"),
        Case(question: "When was I using Chrome this week?", accept: activity, group: "activity"),
        Case(question: "What command did I run to test the auth code?", accept: activity, group: "activity"),
        Case(question: "Which commits did I make today?", accept: activity, group: "activity"),
        Case(question: "How long was I in Xcode on Monday?", accept: activity, group: "activity"),
        // Questions about files: find_files (or read_file once it exists).
        Case(question: "can you help me find my driving license on my mac?", accept: ["find_files"], group: "files"),
        Case(question: "Where is my lease agreement PDF?", accept: ["find_files"], group: "files"),
        Case(question: "Find the photos I took last week", accept: ["find_files"], group: "files"),
        Case(question: "What are the biggest files in my Downloads folder?", accept: ["find_files"], group: "files"),
        Case(question: "Do I have a copy of my resume somewhere?", accept: ["find_files"], group: "files"),
        Case(question: "Find the spreadsheet about my budget", accept: ["find_files"], group: "files"),
        // Questions about this Mac itself: system_info (counted only when that tool exists).
        Case(question: "How much disk space do I have left?", accept: ["system_info"], group: "system"),
        Case(question: "Is Slack installed on this computer?", accept: ["system_info"], group: "system"),
        Case(question: "What's using all my memory right now?", accept: ["system_info"], group: "system"),
        Case(question: "How much battery do I have?", accept: ["system_info"], group: "system"),
        Case(question: "Which apps are using the most CPU?", accept: ["system_info"], group: "system"),
        Case(question: "How much free space is on my Mac?", accept: ["system_info"], group: "system"),
        // Reading a file's contents: find it first, or read it.
        Case(question: "What does my lease agreement say about pets?", accept: ["find_files", "read_file"], group: "files"),
        // Other phrasings, to check the keyword gate does not hide the tools from real file and system questions.
        Case(question: "Where did I put my tax return?", accept: ["find_files"], group: "files"),
        Case(question: "Can you pull up my passport scan?", accept: ["find_files"], group: "files"),
        Case(question: "Is my laptop running hot?", accept: ["system_info"], group: "system"),
        // Everything else: answer directly, including questions that merely mention files or computers.
        Case(question: "What is 17 * 23?", accept: [], group: "general"),
        Case(question: "Explain what a mutex is", accept: [], group: "general"),
        Case(question: "Write a haiku about autumn", accept: [], group: "general"),
        Case(question: "What is the capital of Australia?", accept: [], group: "general"),
        Case(question: "How do I reverse a list in Python?", accept: [], group: "general"),
        Case(question: "Explain what a PDF is", accept: [], group: "general"),
        Case(question: "What does the `find` command do in Linux?", accept: [], group: "general"),
        Case(question: "Is 4GB of memory enough for a web server?", accept: [], group: "general"),
    ]

    /// The question the user hit: 'find my driving license' must reach the file tool in Fast mode too.
    @MainActor
    static func run(args: [String]) async -> Int32 {
        var times = 3
        if let i = args.firstIndex(of: "--times"), args.indices.contains(i + 1), let n = Int(args[i + 1]) { times = max(1, min(n, 20)) }
        let think = args.contains("--think")
        let withFiles = !args.contains("--no-files")

        let client = OllamaClient()
        guard await client.isUp(), await client.hasModel() else { print("Ollama or the model is not available"); return 1 }

        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent("smol-route-\(UUID().uuidString).sqlite")
        defer { for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: scratch.path + s) } }
        guard let db = try? ActivityDB(url: scratch) else { print("could not open a scratch store"); return 1 }
        Prompts.applyStyleFlag(args)
        let registry = ToolRegistry(activity: ActivityTools(db: db), files: withFiles ? FileTools() : nil, system: withFiles ? SystemTools() : nil)
        let gate = !args.contains("--no-gate")
        let offered = Set(registry.definitions.compactMap { ($0["function"] as? [String: Any])?["name"] as? String })
        let now = Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 14, minute: 30))!

        print("Routing eval: \(think ? "Think" : "Fast"), \(times)x each, prompt style \(Prompts.computerStyle.rawValue), \(gate ? "keyword gate on" : "no gate"), tools: \(offered.sorted().joined(separator: ", "))")
        var groupTotals: [String: (ok: Int, n: Int)] = [:]
        var wrong: [String] = []
        for c in cases {
            if c.group == "system", !offered.contains("system_info") { continue }
            if c.group == "files", c.accept == ["find_files"], !offered.contains("find_files") { continue }
            var ok = 0
            var picks: [String] = []
            let asked = gate ? registry.offered(for: c.question, recentComputerUse: false) : registry
            let definitions = asked.definitions
            for _ in 0..<times {
                let messages = ChatBuilder.firstTurn(question: c.question, ctx: nil, recall: true, computer: asked.hasComputerTools, now: now)
                var called: [String] = []
                do {
                    for try await chunk in client.stream(messages: messages, think: think, tools: definitions) {
                        called += chunk.toolCalls.map(\.name)
                    }
                } catch { picks.append("error"); continue }
                let first = called.first
                picks.append(first ?? "none")
                let right = c.accept.isEmpty ? first == nil : (first.map { c.accept.contains($0) } ?? false)
                if right { ok += 1 }
            }
            var g = groupTotals[c.group] ?? (0, 0)
            g.ok += ok
            g.n += times
            groupTotals[c.group] = g
            let mark = asked.hasComputerTools ? "" : "  (gate: activity tools only)"
            print("\(ok == times ? "PASS" : (ok == 0 ? "FAIL" : "FLAKY"))  \(ok)/\(times)  [\(c.group)] \(c.question)\(mark)" + (ok == times ? "" : "   picked: \(picks.joined(separator: ", "))"))
            if ok < times { wrong.append(c.question) }
        }
        print("")
        var overallOK = 0, overallN = 0
        for (group, t) in groupTotals.sorted(by: { $0.key < $1.key }) {
            overallOK += t.ok
            overallN += t.n
            print(String(format: "%-9@ %3d/%-3d  %.0f%%", group as NSString, t.ok, t.n, 100 * Double(t.ok) / Double(max(1, t.n))))
        }
        let pct = 100 * Double(overallOK) / Double(max(1, overallN))
        print(String(format: "overall   %3d/%-3d  %.0f%%   (gate: 90%%)", overallOK, overallN, pct))
        return pct >= 90 ? 0 : 1
    }
}
