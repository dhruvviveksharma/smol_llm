import AppKit
import Combine
import SwiftUI

/// Borderless, non-activating panel that can still take keyboard focus: the
/// frontmost app stays frontmost (so we can look at it) while you type to us.
final class AssistantPanel: NSPanel {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }
}

@MainActor
final class PanelController: NSObject {
    let model = AssistantViewModel()
    private let panel: AssistantPanel
    private let host: NSHostingView<AssistantView>
    private var topY: CGFloat = 0
    private var clickMonitor: Any?
    private var targetApp: NSRunningApplication?
    private var cancellables = Set<AnyCancellable>()

    var isVisible: Bool { panel.isVisible }

    override init() {
        panel = AssistantPanel(
            contentRect: NSRect(x: 0, y: 0, width: 680, height: 96),
            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
        host = NSHostingView(rootView: AssistantView(model: model, onClose: {}))
        super.init()
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.backgroundColor = .clear
        panel.isOpaque = false
        panel.hasShadow = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]

        host.rootView = AssistantView(model: model, onClose: { [weak self] in self?.hide() })
        host.sizingOptions = [.intrinsicContentSize]  // lets fittingSize report the real content height
        panel.contentView = host

        // Re-measure after every state change (a token arrives, the screen chip updates, ...).
        // Measuring layout directly is more dependable than preference callbacks.
        model.objectWillChange
            .debounce(for: .milliseconds(30), scheduler: RunLoop.main)
            .sink { [weak self] _ in self?.resizeToFit() }
            .store(in: &cancellables)
    }

    func toggle() { isVisible ? hide() : show() }

    func show() {
        // Everything that inspects the user's app must happen before we take key focus.
        let front = NSWorkspace.shared.frontmostApplication
        if let front, front.processIdentifier != ProcessInfo.processInfo.processIdentifier { targetApp = front }
        let selection = ScreenCapturer.hasAccessibility ? ScreenCapturer.selectedText() : nil

        position()
        panel.makeKeyAndOrderFront(nil)
        installClickMonitor()
        model.summon(app: targetApp, selectedText: selection)
        resizeToFit()
    }

    func hide() {
        model.cancel()
        panel.orderOut(nil)
        if let clickMonitor { NSEvent.removeMonitor(clickMonitor) }
        clickMonitor = nil
    }

    // MARK: geometry

    private func position() {
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens[0]
        let area = screen.visibleFrame
        topY = area.maxY - area.height * 0.18
        let size = panel.frame.size
        panel.setFrame(NSRect(x: area.midX - size.width / 2, y: topY - size.height, width: size.width, height: size.height), display: false)
    }

    private func resizeToFit() {
        host.layoutSubtreeIfNeeded()
        let height = host.fittingSize.height
        guard height > 10, abs(height - panel.frame.height) > 0.5 else { return }
        var frame = panel.frame
        frame.size.height = height
        frame.origin.y = topY - height  // keep the top edge fixed; grow downward
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }

    private func installClickMonitor() {
        guard clickMonitor == nil else { return }
        clickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown, .otherMouseDown]) {
            [weak self] _ in
            Task { @MainActor in self?.hide() }
        }
    }

    // MARK: diagnostics (--panel-test)

    /// Shows the real panel with demo content, with no capture or model call.
    func showForTest() {
        position()
        panel.makeKeyAndOrderFront(nil)
        model.loadDemo()
        resizeToFit()
    }

    func debugState() -> String {
        resizeToFit()
        let f = panel.frame
        return String(
            format: "panel frame %.0f×%.0f at (%.0f, %.0f) · fitting height %.0f · isKeyWindow=%@ · appIsActive=%@ · visible=%@",
            f.width, f.height, f.origin.x, f.origin.y, host.fittingSize.height,
            panel.isKeyWindow ? "true" : "false", NSApp.isActive ? "true" : "false", panel.isVisible ? "true" : "false")
    }
}
