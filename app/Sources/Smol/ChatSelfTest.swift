import AppKit
import SwiftUI

/// `Smol --chat-test`: opens the REAL chat window, types into it with synthesized key events, and checks
/// focus, Return-to-send, Shift+Return, a live multi-turn conversation with the model, trimming and
/// closing. `Smol --snapshot-chat <png>` renders the window with a demo conversation, headlessly.
enum ChatSelfTest {
    @MainActor
    static func run() async -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")  \(name)" + (detail.isEmpty ? "" : "\n        \(detail)"))
            if !ok { failures += 1 }
        }

        // MARK: Pure helpers
        let blocks = RichText.blocks("Intro line\n\n```swift\nlet x = 1\n```\nAfter the code")
        check("chat: fenced code is split from prose", blocks == [.prose("Intro line"), .code("let x = 1"), .prose("After the code")], "\(blocks)")
        check("chat: an unclosed fence (still streaming) shows as code so far", RichText.blocks("Here:\n```py\nprint(1)") == [.prose("Here:"), .code("print(1)")])
        let plain = String(RichText.inline("* one\n  * nested\n## Title\n**bold** and `code`").characters)
        check("chat: bullets, nesting and headings are tidied", plain.contains("• one") && plain.contains("◦ nested") && plain.contains("Title") && !plain.contains("##"), plain)

        func turn(_ i: Int, _ size: Int) -> [[String: Any]] {
            [["role": "user", "content": "q\(i) " + String(repeating: "x", count: size)], ["role": "assistant", "content": "a\(i) " + String(repeating: "y", count: size)]]
        }
        let long = (0..<10).flatMap { turn($0, 1_500) }
        let trimmed = ChatViewModel.trimmed(long)
        check("chat: old turns are dropped whole, newest kept, within budget",
              trimmed.count < long.count && trimmed.count % 2 == 0 && (trimmed.last?["content"] as? String)?.hasPrefix("a9") == true
                  && trimmed.reduce(0, { $0 + (($1["content"] as? String)?.count ?? 0) }) <= ChatViewModel.historyBudgetChars,
              "kept \(trimmed.count) of \(long.count)")
        check("chat: a single huge turn is never dropped", ChatViewModel.trimmed(turn(0, 30_000)).count == 2)
        check("chat: busy tracking is per owner", {
            let a = NSObject(), b = NSObject()
            ChatActivity.mark(a, busy: true); ChatActivity.mark(b, busy: true); ChatActivity.mark(a, busy: false)
            let stillBusy = ChatActivity.busy
            ChatActivity.mark(b, busy: false)
            return stillBusy && !ChatActivity.busy
        }())

        // MARK: The real window
        let client = OllamaClient()
        guard await client.isUp(), await client.hasModel() else {
            print("FAIL  Ollama or the model is not available; skipping the live chat checks")
            return 1
        }
        let controller = ChatWindowController(model: ChatViewModel(client: client))
        let model = controller.model
        model.think = false
        controller.show(activate: false)   // never steal keyboard focus from the person running the test
        guard let window = controller.window else { print("FAIL  no window"); return 1 }
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))   // and never show on a real screen
        try? await Task.sleep(nanoseconds: 900_000_000)
        check("chat: the window opens", window.isVisible, "visible=\(window.isVisible)")
        check("chat: the app shows in the Dock while the window is open", NSApp.activationPolicy() == .regular)

        func findComposer(_ v: NSView) -> ComposerTextView? {
            if let t = v as? ComposerTextView { return t }
            for s in v.subviews { if let t = findComposer(s) { return t } }
            return nil
        }
        guard let composer = window.contentView.flatMap(findComposer) else { print("FAIL  composer not found"); return 1 }
        check("chat: the message box has keyboard focus when the window opens", window.firstResponder === composer)

        func key(_ code: UInt16, _ chars: String, _ flags: NSEvent.ModifierFlags = []) -> NSEvent {
            NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                             windowNumber: window.windowNumber, context: nil, characters: chars, charactersIgnoringModifiers: chars,
                             isARepeat: false, keyCode: code)!
        }
        func type(_ s: String) { composer.insertText(s, replacementRange: NSRange(location: NSNotFound, length: 0)) }
        func settle(_ seconds: Double = 0.2) async { try? await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000)) }

        type("first line")
        composer.keyDown(with: key(36, "\r", .shift))
        type("second line")
        await settle()
        check("chat: Shift+Return is a new line, not a send", model.input == "first line\nsecond line" && model.messages.isEmpty, "input=\(model.input.debugDescription)")
        composer.keyDown(with: key(36, "\r", .option))
        type("third")
        await settle()
        check("chat: Option+Return is a new line too", model.input.hasSuffix("\nthird") && model.messages.isEmpty)
        composer.keyDown(with: key(36, "\r"))
        await settle()
        check("chat: Return sends", model.messages.first?.text.hasPrefix("first line") == true && model.input.isEmpty, "messages=\(model.messages.count) input=\(model.input.debugDescription)")
        model.stop()
        try? await Task.sleep(nanoseconds: 600_000_000)

        // A live, multi-turn conversation.
        model.newChat()
        check("chat: new chat clears the conversation and the remembered history", model.messages.isEmpty && model.history.isEmpty && !model.isBusy)
        type("Remember this code word: kumquat. Reply with only the word OK.")
        composer.keyDown(with: key(36, "\r"))
        await settle(0.1)
        check("chat: sending shows the question and a placeholder answer at once", model.messages.count == 2 && model.isBusy)
        var waited = 0.0
        while model.isBusy, waited < 90 { await settle(0.25); waited += 0.25 }
        let first = model.messages.last
        check("chat: the first reply arrives, with timing", first?.role == .assistant && !(first?.text.isEmpty ?? true) && first?.stats != nil && !model.isBusy,
              "text=\(first?.text.prefix(80) ?? "nil") stats=\(first?.stats ?? "nil")")
        type("What was the code word? Answer with just the word.")
        composer.keyDown(with: key(36, "\r"))
        waited = 0
        while !model.isBusy && waited < 2 { await settle(0.05); waited += 0.05 }
        while model.isBusy, waited < 90 { await settle(0.25); waited += 0.25 }
        let second = model.messages.last
        check("chat: the second turn remembers the first", second?.text.lowercased().contains("kumquat") == true, "reply=\(second?.text.prefix(120) ?? "nil")")
        check("chat: four messages, history holds two full turns", model.messages.count == 4 && model.history.count == 4, "messages=\(model.messages.count) history=\(model.history.count)")
        check("chat: tool results are not carried into the history", model.history.allSatisfy { ($0["role"] as? String) != "tool" })

        // Stop mid-answer keeps what was written.
        model.newChat()
        type("Count slowly from 1 to 60, one number per line.")
        composer.keyDown(with: key(36, "\r"))
        waited = 0
        while (model.messages.last?.text.count ?? 0) < 12, waited < 60 { await settle(0.1); waited += 0.1 }
        model.stop()
        waited = 0
        while model.isBusy, waited < 10 { await settle(0.1); waited += 0.1 }
        let stopped = model.messages.last
        check("chat: Stop keeps the partial answer and says so", !model.isBusy && stopped?.note == "Stopped." && !(stopped?.text.isEmpty ?? true), "note=\(stopped?.note ?? "nil") text=\(stopped?.text.prefix(40) ?? "nil")")

        window.performClose(nil)
        await settle(0.3)
        check("chat: closing the window returns Smol to a menu-bar agent", NSApp.activationPolicy() == .accessory && !window.isVisible)
        check("chat: the conversation survives closing the window", !model.messages.isEmpty)

        print(failures == 0 ? "\nAll chat checks passed." : "\n\(failures) chat check(s) failed.")
        return failures == 0 ? 0 : 1
    }

    /// Renders the chat window with a demo conversation to a PNG (never visible on screen).
    @MainActor
    static func snapshot(to path: String) {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let model = ChatViewModel()
        model.loadDemo()
        let size = NSSize(width: 760, height: 700)
        let host = NSHostingView(rootView: ChatView(model: model))
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = "Smol"
        window.contentView = host
        window.setFrameOrigin(NSPoint(x: -20000, y: -20000))   // off-screen, but SwiftUI still runs its real update cycle
        window.orderFrontRegardless()
        host.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date().addingTimeInterval(1.2))
        host.layoutSubtreeIfNeeded()
        guard let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { print("snapshot failed"); return }
        host.cacheDisplay(in: host.bounds, to: rep)
        guard let png = rep.representation(using: .png, properties: [:]) else { print("snapshot encode failed"); return }
        try? png.write(to: URL(fileURLWithPath: path))
        print("wrote \(path) (\(Int(host.bounds.width))×\(Int(host.bounds.height)) pt)")
    }
}
