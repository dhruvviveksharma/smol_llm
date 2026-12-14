import AppKit
import Carbon.HIToolbox
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let panel = PanelController()
    /// The chat window keeps its conversations (until deleted) in chats.sqlite; the quick panel does not.
    private let chat = ChatWindowController(model: ChatViewModel(store: ChatStore.openDefault()))
    private var hotKey: HotKey?
    private var pauseHotKey: HotKey?
    private var chatHotKey: HotKey?
    private var tracker: ActivityTracker?
    private let client = OllamaClient()
    private var modelStatus = "Checking Ollama…"
    private var summarizer: Summarizer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainMenu.install()   // ⌘V / ⌘C / ⌘A in text fields need an Edit menu, even in a menu-bar app
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Smol")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            self?.panel.toggle()
        }
        if hotKey == nil { NSLog("Smol: could not register the global hotkey \(Config.hotkeyLabel)") }

        // Activity tracking (no screen recording): see Activity/ActivityTracker.swift.
        var activityTools: ActivityTools?
        defer { ToolRegistry.shared = ToolRegistry(activity: activityTools, files: FileTools(), system: SystemTools()) }  // the model's tools, whatever started
        do {
            let db = try ActivityDB(url: Config.memoryDBURL)
            let privacy = PrivacyFilter.load()
            let tracker = ActivityTracker(db: db, privacy: privacy, history: BrowserHistoryImporter(db: db, privacy: privacy),
                                          supportDir: Config.supportDir)
            tracker.onChange = { [weak self] in Task { @MainActor in self?.updateStatusIcon() } }
            tracker.start()
            self.tracker = tracker
            activityTools = ActivityTools(db: tracker.db, tracker: tracker)
            let summarizer = Summarizer(db: tracker.db)
            summarizer.refresh = { [weak tracker] in tracker?.refreshSessions() }
            summarizer.start()
            self.summarizer = summarizer
        } catch {
            NSLog("Smol: activity tracking is off, could not open the database: \(error)")
        }
        pauseHotKey = HotKey(keyCode: UInt32(kVK_ANSI_P), modifiers: UInt32(controlKey | optionKey), id: 2) { [weak self] in
            self?.togglePause()
        }
        if pauseHotKey == nil { NSLog("Smol: could not register the pause hotkey \(Config.pauseHotkeyLabel)") }
        chatHotKey = HotKey(keyCode: UInt32(kVK_ANSI_C), modifiers: UInt32(controlKey | optionKey), id: 3) { [weak self] in
            self?.chat.toggle()
        }
        if chatHotKey == nil { NSLog("Smol: could not register the chat hotkey \(Config.chatHotkeyLabel)") }
        updateStatusIcon()

        Task { await warmUp() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        tracker?.stop()  // writes the "tracker stopped" gap marker so the timeline isn't stretched
        // Free the model's memory when the assistant isn't running.
        Task {
            await client.unload()
            NSApp.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func warmUp() async {
        guard await client.isUp() else {
            modelStatus = "Ollama isn't running"
            return
        }
        guard await client.hasModel() else {
            modelStatus = "Model not installed: \(Config.model)"
            return
        }
        modelStatus = "Loading \(Config.model)…"
        await client.preload()
        modelStatus = (await client.isLoaded()) ? "\(Config.model): loaded, kept warm" : "\(Config.model): not loaded"
    }

    // MARK: menu

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        add(menu, "Ask Smol…   \(Config.hotkeyLabel)", #selector(ask))
        add(menu, "Open chat window…   \(Config.chatHotkeyLabel)", #selector(openChat))
        if chat.model.canSave {
            let deleteAll = add(menu, "Delete all chats…", #selector(deleteAllChats))
            deleteAll.isEnabled = !chat.model.conversations.isEmpty || chat.model.searchText.isEmpty == false
        }
        menu.addItem(.separator())

        let status = NSMenuItem(title: modelStatus, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        add(menu, "Reload model", #selector(reloadModel))
        let think = add(menu, "Think by default", #selector(toggleThink))
        think.state = panel.model.think ? .on : .off
        menu.addItem(.separator())

        if let tracker {
            let status = NSMenuItem(title: tracker.statusLine, action: nil, keyEquivalent: "")
            status.isEnabled = false
            menu.addItem(status)
            add(menu, tracker.isPaused ? "Resume tracking   \(Config.pauseHotkeyLabel)" : "Pause tracking   \(Config.pauseHotkeyLabel)", #selector(togglePauseAction))
            if !tracker.isPaused { add(menu, "Pause tracking for 1 hour", #selector(pauseHour)) }
            add(menu, "Forget the last 15 minutes", #selector(forgetRecent))
            add(menu, "Show activity data in Finder", #selector(showActivityData))
            let problems = tracker.sourceProblems
            if !problems.isEmpty {
                menu.addItem(.separator())
                for line in problems {
                    let item = NSMenuItem(title: line, action: nil, keyEquivalent: "")
                    item.isEnabled = false
                    menu.addItem(item)
                }
                add(menu, "Open Full Disk Access settings…", #selector(openFullDiskAccess))
            }
            menu.addItem(.separator())
        }

        if ScreenCapturer.hasScreenAccess {
            let item = NSMenuItem(title: "Screen Recording: granted", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            add(menu, "Grant Screen Recording…", #selector(grantScreen))
        }
        if ScreenCapturer.hasAccessibility {
            let item = NSMenuItem(title: "Accessibility (selected text): granted", action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        } else {
            add(menu, "Grant Accessibility (selected text)…", #selector(grantAccessibility))
        }
        menu.addItem(.separator())

        add(menu, "Show interaction log in Finder", #selector(showLog))
        let login = add(menu, "Launch at login", #selector(toggleLogin))
        login.state = SMAppService.mainApp.status == .enabled ? .on : .off
        menu.addItem(.separator())
        add(menu, "Quit Smol", #selector(quit))

        Task { await refreshStatus() }
    }

    @discardableResult
    private func add(_ menu: NSMenu, _ title: String, _ action: Selector) -> NSMenuItem {
        let item = NSMenuItem(title: title, action: action, keyEquivalent: "")
        item.target = self
        menu.addItem(item)
        return item
    }

    private func refreshStatus() async {
        if !(await client.isUp()) { modelStatus = "Ollama isn't running"; return }
        if !(await client.hasModel()) { modelStatus = "Model not installed: \(Config.model)"; return }
        modelStatus = (await client.isLoaded()) ? "\(Config.model): loaded, kept warm" : "\(Config.model): not loaded"
    }

    private func updateStatusIcon() {
        let paused = tracker?.isPaused ?? false
        statusItem.button?.image = NSImage(
            systemSymbolName: paused ? "pause.circle" : "sparkle",
            accessibilityDescription: paused ? "Smol (activity tracking paused)" : "Smol")
    }

    private func togglePause() {
        tracker?.togglePause()
        updateStatusIcon()
    }

    @objc private func togglePauseAction() { togglePause() }
    @objc private func pauseHour() { tracker?.pause(for: 3_600); updateStatusIcon() }
    @objc private func forgetRecent() { tracker?.forget(minutes: 15) }
    @objc private func showActivityData() { NSWorkspace.shared.activateFileViewerSelecting([Config.memoryDBURL]) }
    @objc private func ask() { panel.show() }
    @objc private func openChat() { chat.show() }
    @objc private func deleteAllChats() {
        let alert = NSAlert()
        alert.messageText = "Delete all saved chats?"
        alert.informativeText = "Every conversation in the chat window's sidebar will be removed from this Mac. This can't be undone. (The interaction log is separate and is not changed.)"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Delete All")
        alert.addButton(withTitle: "Cancel")
        alert.buttons.first?.hasDestructiveAction = true
        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn { chat.model.deleteAll() }
    }
    @objc private func reloadModel() { Task { await warmUp() } }
    @objc private func toggleThink() { panel.model.think.toggle() }
    @objc private func grantScreen() { ScreenCapturer.requestScreenAccess() }
    @objc private func grantAccessibility() { ScreenCapturer.requestAccessibility() }
    /// Opens the pane; the user decides. Smol cannot (and should not) grant itself anything.
    @objc private func openFullDiskAccess() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AllFiles") { NSWorkspace.shared.open(url) }
    }
    @objc private func showLog() {
        _ = InteractionLog.fileURL.deletingLastPathComponent()
        NSWorkspace.shared.activateFileViewerSelecting([InteractionLog.fileURL.deletingLastPathComponent()])
    }
    @objc private func toggleLogin() {
        let service = SMAppService.mainApp
        if service.status == .enabled { try? service.unregister() } else { try? service.register() }
    }
    @objc private func quit() { NSApp.terminate(nil) }
}
