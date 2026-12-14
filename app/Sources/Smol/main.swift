import AppKit

let arguments = CommandLine.arguments

if let i = arguments.firstIndex(of: "--selftest") {
    let path = arguments.indices.contains(i + 1) ? arguments[i + 1] : "../eval/synthetic/screen.png"
    Task { exit(await SelfTest.run(imagePath: path)) }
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
