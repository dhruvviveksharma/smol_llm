import AppKit
import ApplicationServices
import ScreenCaptureKit

struct ScreenContext {
    var appName = "Unknown app"
    var windowTitle: String?
    var png: Data?
    var selectedText: String?
    var captureNote: String?
}

enum ScreenCapturer {
    static var hasScreenAccess: Bool { CGPreflightScreenCaptureAccess() }
    static var hasAccessibility: Bool { AXIsProcessTrusted() }

    static func requestScreenAccess() {
        _ = CGRequestScreenCaptureAccess()
        openSettings("Privacy_ScreenCapture")
    }

    static func requestAccessibility() {
        let opts = ["AXTrustedCheckOptionPrompt": true] as CFDictionary
        _ = AXIsProcessTrustedWithOptions(opts)
    }

    static func openSettings(_ anchor: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(anchor)") {
            NSWorkspace.shared.open(url)
        }
    }

    /// Selected text in the focused element of whatever app is frontmost.
    /// Must run BEFORE the panel becomes key, or focus moves to our own text field.
    static func selectedText() -> String? {
        let system = AXUIElementCreateSystemWide()
        var focused: CFTypeRef?
        guard AXUIElementCopyAttributeValue(system, kAXFocusedUIElementAttribute as CFString, &focused) == .success,
            let focused
        else { return nil }
        var selection: CFTypeRef?
        guard
            AXUIElementCopyAttributeValue(
                focused as! AXUIElement, kAXSelectedTextAttribute as CFString, &selection) == .success,
            let text = selection as? String, !text.isEmpty
        else { return nil }
        return String(text.prefix(4000))
    }

    /// Screenshot of the given app's frontmost window (or the display if it has none).
    static func capture(app: NSRunningApplication?) async -> ScreenContext {
        var ctx = ScreenContext()
        ctx.appName = app?.localizedName ?? "Unknown app"
        guard hasScreenAccess else {
            ctx.captureNote = "Screen Recording access not granted"
            return ctx
        }
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            let ownPID = ProcessInfo.processInfo.processIdentifier

            // Candidate windows of the target app, then pick the frontmost by real z-order.
            let candidates = content.windows.filter {
                $0.owningApplication?.processID == app?.processIdentifier && $0.windowLayer == 0
                    && $0.frame.width >= 120 && $0.frame.height >= 80
            }
            let zOrder =
                (CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
                    as? [[String: Any]]) ?? []
            let frontIDs = zOrder.compactMap { info -> CGWindowID? in
                guard (info[kCGWindowOwnerPID as String] as? Int32) == app?.processIdentifier,
                    (info[kCGWindowLayer as String] as? Int) == 0
                else { return nil }
                return info[kCGWindowNumber as String] as? CGWindowID
            }
            let window =
                frontIDs.compactMap { id in candidates.first { $0.windowID == id } }.first
                ?? candidates.max { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }

            let filter: SCContentFilter
            if let window {
                filter = SCContentFilter(desktopIndependentWindow: window)
                ctx.windowTitle = window.title
            } else if let display = content.displays.first {
                let own = content.applications.filter { $0.processID == ownPID }
                filter = SCContentFilter(display: display, excludingApplications: own, exceptingWindows: [])
            } else {
                ctx.captureNote = "No capturable window"
                return ctx
            }

            let info = SCShareableContent.info(for: filter)
            let scale = CGFloat(info.pointPixelScale)
            var w = info.contentRect.width * scale
            var h = info.contentRect.height * scale
            let longest = max(w, h)
            if longest > CGFloat(Config.maxImageEdge) {
                let k = CGFloat(Config.maxImageEdge) / longest
                w *= k
                h *= k
            }
            let cfg = SCStreamConfiguration()
            cfg.width = max(1, Int(w.rounded()))
            cfg.height = max(1, Int(h.rounded()))
            cfg.showsCursor = false

            let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: cfg)
            ctx.png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
        } catch {
            ctx.captureNote = "Screen capture failed: \(error.localizedDescription)"
        }
        return ctx
    }
}
