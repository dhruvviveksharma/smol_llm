import AppKit
import Carbon.HIToolbox
import ServiceManagement

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let panel = PanelController()
    private var hotKey: HotKey?
    private let client = OllamaClient()
    private var modelStatus = "Checking Ollama…"

    func applicationDidFinishLaunching(_ notification: Notification) {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "sparkle", accessibilityDescription: "Smol")
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        hotKey = HotKey(keyCode: UInt32(kVK_Space), modifiers: UInt32(controlKey | optionKey)) { [weak self] in
            self?.panel.toggle()
        }
        if hotKey == nil { NSLog("Smol: could not register the global hotkey \(Config.hotkeyLabel)") }

        Task { await warmUp() }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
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
        menu.addItem(.separator())

        let status = NSMenuItem(title: modelStatus, action: nil, keyEquivalent: "")
        status.isEnabled = false
        menu.addItem(status)
        add(menu, "Reload model", #selector(reloadModel))
        let think = add(menu, "Think by default", #selector(toggleThink))
        think.state = panel.model.think ? .on : .off
        menu.addItem(.separator())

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

    @objc private func ask() { panel.show() }
    @objc private func reloadModel() { Task { await warmUp() } }
    @objc private func toggleThink() { panel.model.think.toggle() }
    @objc private func grantScreen() { ScreenCapturer.requestScreenAccess() }
    @objc private func grantAccessibility() { ScreenCapturer.requestAccessibility() }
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
