import ApplicationServices
import Foundation

/// Window title and document path of an app's focused window, via the Accessibility API
/// (the same permission Smol already asks for to read selected text). This reads text labels
/// only: no pixels, no screen recording.
enum AXContext {
    struct Info {
        var title: String?
        var documentPath: String?
    }

    /// nil if Accessibility isn't granted or the app has no focused window.
    static func windowInfo(pid: pid_t) -> Info? {
        guard AXIsProcessTrusted() else { return nil }
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 0.4)  // a hung app must not stall tracking
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(app, kAXFocusedWindowAttribute as CFString, &ref) == .success,
              let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        let window = ref as! AXUIElement  // type checked above
        var doc: String?
        if let raw = string(window, kAXDocumentAttribute), let url = URL(string: raw), url.isFileURL { doc = url.path }
        return Info(title: string(window, kAXTitleAttribute), documentPath: doc)
    }

    private static func string(_ element: AXUIElement, _ attribute: String) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &ref) == .success else { return nil }
        return ref as? String
    }

    /// Drops unread-count and unsaved-dot noise so "Inbox (3) - Gmail" and "Inbox (4) - Gmail"
    /// are the same title and don't split a session in two.
    static func normalize(_ title: String) -> String {
        var t = title.trimmingCharacters(in: .whitespacesAndNewlines)
        t = t.replacingOccurrences(of: #"^[●•○◦]\s*"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"^[\(\[]\d{1,4}[\)\]]\s*"#, with: "", options: .regularExpression)
        t = t.replacingOccurrences(of: #"\s[\(\[]\d{1,4}[\)\]]"#, with: "", options: .regularExpression)
        return t.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
