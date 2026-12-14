import AppKit
import Combine
import SwiftUI

/// A normal, resizable window for longer conversations, as an alternative to the quick panel.
///
/// Smol is a menu-bar agent (no Dock icon). While this window is open the app becomes a regular app,
/// so it shows in the Dock and ⌘Tab like any window, and goes back to being a menu-bar agent when the
/// window closes. The conversation survives closing the window; "New chat" (⌘K) starts over.
@MainActor
final class ChatWindowController: NSObject, NSWindowDelegate {
    let model: ChatViewModel
    private(set) var window: NSWindow?
    private var titleWatch: AnyCancellable?

    init(model: ChatViewModel? = nil) {
        self.model = model ?? ChatViewModel()
    }

    var isVisible: Bool { window?.isVisible ?? false }

    /// Closes the window if it is the one you are looking at, otherwise brings it forward.
    func toggle() {
        if let window, window.isVisible, window.isKeyWindow { window.performClose(nil) } else { show() }
    }

    /// `activate: false` is for the self-test, which must not take keyboard focus from whoever is typing.
    func show(activate: Bool = true) {
        let w = window ?? makeWindow()
        window = w
        NSApp.setActivationPolicy(.regular)
        Self.installIconOnce()
        if activate {
            NSApp.activate(ignoringOtherApps: true)
            w.makeKeyAndOrderFront(nil)
        } else {
            w.orderFront(nil)
        }
        model.focusToken += 1
    }

    func windowWillClose(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
    }

    private func makeWindow() -> NSWindow {
        let host = NSHostingView(rootView: ChatView(model: model))
        let w = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        w.title = "Smol"
        w.contentView = host
        w.contentMinSize = NSSize(width: ChatView.mainMinWidth, height: 420)
        w.isReleasedWhenClosed = false
        w.delegate = self
        if !w.setFrameUsingName("SmolChatWindow") { w.center() }
        w.setFrameAutosaveName("SmolChatWindow")
        // The window title follows the chat on screen (shown in the Window menu, Mission Control and ⌘`).
        titleWatch = model.$currentTitle.sink { [weak w] title in w?.title = title.map { "Smol — \($0)" } ?? "Smol" }
        return w
    }

    // MARK: Dock icon (the app has no icon file: draw one)

    private static var iconInstalled = false

    private static func installIconOnce() {
        guard !iconInstalled else { return }
        iconInstalled = true
        let image = NSImage(size: NSSize(width: 512, height: 512), flipped: false) { rect in
            let body = NSBezierPath(roundedRect: rect.insetBy(dx: 36, dy: 36), xRadius: 112, yRadius: 112)
            NSGradient(colors: [NSColor(calibratedRed: 0.34, green: 0.42, blue: 0.84, alpha: 1),
                                NSColor(calibratedRed: 0.62, green: 0.40, blue: 0.82, alpha: 1)])?.draw(in: body, angle: 315)
            let config = NSImage.SymbolConfiguration(pointSize: 260, weight: .semibold)
                .applying(NSImage.SymbolConfiguration(paletteColors: [.white]))
            if let symbol = NSImage(systemSymbolName: "sparkle", accessibilityDescription: nil)?.withSymbolConfiguration(config) {
                let s = symbol.size
                symbol.draw(in: NSRect(x: rect.midX - s.width / 2, y: rect.midY - s.height / 2, width: s.width, height: s.height))
            }
            return true
        }
        NSApp.applicationIconImage = image
    }
}

/// Smol has no menu bar of its own (it is an agent app), which means ⌘V, ⌘C, ⌘A and ⌘Z do nothing in
/// text fields because those shortcuts live in the Edit menu. This installs a minimal one; it is
/// only visible while the app is in front.
@MainActor
enum MainMenu {
    static func install() {
        let main = NSMenu()

        let appItem = NSMenuItem()
        main.addItem(appItem)
        let appMenu = NSMenu()
        appItem.submenu = appMenu
        appMenu.addItem(withTitle: "Quit Smol", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")

        let editItem = NSMenuItem()
        main.addItem(editItem)
        let edit = NSMenu(title: "Edit")
        editItem.submenu = edit
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        let redo = edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        let windowItem = NSMenuItem()
        main.addItem(windowItem)
        let windowMenu = NSMenu(title: "Window")
        windowItem.submenu = windowMenu
        windowMenu.addItem(withTitle: "Close", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowMenu.addItem(withTitle: "Minimize", action: #selector(NSWindow.performMiniaturize(_:)), keyEquivalent: "m")

        NSApp.mainMenu = main
        NSApp.windowsMenu = windowMenu
    }
}
