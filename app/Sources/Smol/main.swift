import AppKit

let arguments = CommandLine.arguments

if let i = arguments.firstIndex(of: "--selftest") {
    let path = arguments.indices.contains(i + 1) ? arguments[i + 1] : "../eval/synthetic/screen.png"
    Task { exit(await SelfTest.run(imagePath: path)) }
    dispatchMain()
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
