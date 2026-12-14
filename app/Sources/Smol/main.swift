import AppKit

let arguments = CommandLine.arguments

if let i = arguments.firstIndex(of: "--selftest") {
    let path = arguments.indices.contains(i + 1) ? arguments[i + 1] : "../eval/synthetic/screen.png"
    let computer = arguments.contains("--computer-tools")
    Task { exit(await SelfTest.run(imagePath: path.hasPrefix("--") ? "../eval/synthetic/screen.png" : path, computer: computer)) }
    dispatchMain()
} else if arguments.contains("--probe-processes") {
    // Dev aid: prints what the sampler sees (foreground command + cwd per terminal tab).
    for c in ProcessSampler.foregroundCommands() {
        print("\(c.tty)\tpid \(c.pid)\t\(c.commandLine)\tcwd=\(c.cwd ?? "?")")
    }
    exit(0)
} else if arguments.contains("--probe-history") {
    // Dev aid: imports your real Chrome/Brave history into a THROWAWAY database and prints counts only
    // (never titles or URLs), to check that the clone-and-read path works on the live files.
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("smol-probe-\(UUID().uuidString).sqlite")
    func cleanUp() { for suffix in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: tmp.path + suffix) } }
    guard let db = try? ActivityDB(url: tmp) else { cleanUp(); print("could not open scratch database"); exit(1) }
    let importer = BrowserHistoryImporter(db: db, privacy: PrivacyFilter.load())
    let t0 = Date()
    let r = importer.importNew(lookbackDays: 7)
    print("profiles read: \(r.profiles)  visits imported: \(r.imported)  dropped by privacy: \(r.skippedByPrivacy)  in \(String(format: "%.2f", Date().timeIntervalSince(t0))) s")
    let again = importer.importNew(lookbackDays: 7)
    print("second pass (nothing new expected): imported \(again.imported)")
    cleanUp()  // exit() skips `defer`, and this database holds (sanitized) browsing history
    exit(0)
} else if let i = arguments.firstIndex(of: "--selftest-recall") {
    let path = arguments.indices.contains(i + 1) ? arguments[i + 1] : "../eval/synthetic/screen.png"
    Task { @MainActor in exit(await RecallSelfTest.run(imagePath: path)) }
    dispatchMain()
} else if arguments.contains("--chat-test") {
    // Opens the real chat window, types into it with synthesized key events and talks to the model.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        MainMenu.install()
        Task { @MainActor in exit(await ChatSelfTest.run()) }
        app.run()
    }
} else if let i = arguments.firstIndex(of: "--snapshot-chat") {
    let out = arguments.indices.contains(i + 1) ? arguments[i + 1] : "chat.png"
    MainActor.assumeIsolated { ChatSelfTest.snapshot(to: out) }
    exit(0)
} else if arguments.contains("--selftest-routing") {
    Task { @MainActor in exit(await RouteEval.run(args: arguments)) }
    dispatchMain()
} else if let i = arguments.firstIndex(of: "--probe-files") {
    // Dev aid: find_files under the APP's own permissions. Run it through the bundle so macOS treats it as Smol:
    //   open -n -W --stdout out.txt build/Smol.app --args --probe-files "<words>" [--kind pdf]
    // Prints counts, kinds, top-level folders and timing only: never file names or paths.
    let query = arguments.indices.contains(i + 1) && !arguments[i + 1].hasPrefix("--") ? arguments[i + 1] : ""
    var args: [String: Any] = [:]
    if !query.isEmpty { args["query"] = query }
    if let k = arguments.firstIndex(of: "--kind"), arguments.indices.contains(k + 1) { args["kind"] = arguments[k + 1] }
    let started = Date()
    let tools = FileTools()
    let r = tools.execute(ToolCall(name: "find_files", arguments: args))
    let home = tools.scope.home
    func area(_ path: String) -> String {
        if path.contains("/Library/Mobile Documents/") { return "iCloud Drive" }
        if path.contains("/Library/CloudStorage/") { return "cloud storage" }
        guard path.hasPrefix(home + "/") else { return "elsewhere" }
        let rest = path.dropFirst(home.count + 1)
        return rest.contains("/") ? String(rest.prefix { $0 != "/" }) : "(home)"
    }
    func grab(_ pattern: String) -> String? { r.text.range(of: pattern, options: .regularExpression).map { String(r.text[$0]) } }
    print("shown: \(r.files.count)  \(grab(#"Showing \d+ of \d+( or more)?"#) ?? "")  skipped: \(grab(#"\d+ other match(es)? were skipped"#) ?? "none")")
    print("spotlight down: \(r.text.contains("Spotlight is not available"))  loosened to any word: \(r.text.contains("No file matched every word"))  error: \(r.text.contains("Error:"))")
    print("kinds: " + Dictionary(grouping: r.files, by: { $0.kind ?? "?" }).map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: ", "))
    print("areas: " + Dictionary(grouping: r.files, by: { area($0.path) }).map { "\($0.key)=\($0.value.count)" }.sorted().joined(separator: ", "))
    print(String(format: "time: %.2f s", Date().timeIntervalSince(started)))
    exit(0)
} else if let i = arguments.firstIndex(of: "--probe-system") {
    // Dev aid: `Smol --probe-system <topic> [folder]`. Prints system_info with app, process and folder names
    // masked, so only the shape and the numbers show.
    let topic = arguments.indices.contains(i + 1) ? arguments[i + 1] : "overview"
    var args: [String: Any] = ["topic": topic]
    if arguments.indices.contains(i + 2) { args["folder"] = arguments[i + 2] }
    let started = Date()
    let text = SystemTools().execute(ToolCall(name: "system_info", arguments: args)).text
    print(text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
        guard line.hasPrefix("- "), let colon = line.firstIndex(of: ":"), !line.hasPrefix("- macOS"), !line.hasPrefix("- Memory"),
              !line.hasPrefix("- Disk"), !line.hasPrefix("- Battery"), !line.hasPrefix("- Up for"), !line.hasPrefix("- Apple") else {
            return line.hasPrefix("Open now:") ? "Open now: ‹\(line.split(separator: ",").count) names›" : String(line)
        }
        return "- ‹name›" + line[colon...]
    }.joined(separator: "\n"))
    print(String(format: "(%.2fs)", Date().timeIntervalSince(started)))
    exit(0)
} else if arguments.contains("--selftest-chats") {
    Task { @MainActor in exit(await ChatStoreSelfTest.run()) }
    dispatchMain()
} else if arguments.contains("--selftest-files") {
    Task { @MainActor in exit(await FileSelfTest.run()) }
    dispatchMain()
} else if arguments.contains("--probe-ask") {
    Task { @MainActor in exit(await ToolProbe.ask(args: arguments)) }
    dispatchMain()
} else if arguments.contains("--probe-tool") {
    MainActor.assumeIsolated { exit(ToolProbe.run(args: arguments)) }
} else if arguments.contains("--selftest-memory") {
    MainActor.assumeIsolated { exit(MemorySelfTest.run()) }
} else if let i = arguments.firstIndex(of: "--snapshot") {
    let out = arguments.indices.contains(i + 1) ? arguments[i + 1] : "snapshot.png"
    MainActor.assumeIsolated { Snapshot.render(to: out) }
    exit(0)
} else if arguments.contains("--panel-test") {
    // Briefly shows the real panel (demo content, no capture, no model call) and reports its state.
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        let panel = PanelController()
        panel.showForTest()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            MainActor.assumeIsolated { print(panel.debugState()) }
            exit(0)
        }
        app.run()
    }
} else {
    MainActor.assumeIsolated {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}
