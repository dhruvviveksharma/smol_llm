import AppKit
import SwiftUI

/// The chat window's content: the saved-chats sidebar (⌃⌘S), then header, scrolling transcript, composer.
struct ChatView: View {
    @ObservedObject var model: ChatViewModel
    @AppStorage("chatSidebarShown") private var showSidebar = true

    private var canSend: Bool { !model.input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }

    static let mainMinWidth: CGFloat = 480

    var body: some View {
        HStack(spacing: 0) {
            if showSidebar {
                ChatSidebar(model: model)
                    .background(Color.primary.opacity(0.035))
                Divider()
            }
            VStack(spacing: 0) {
                header
                Divider()
                transcript
                Divider()
                composer
            }
            .frame(minWidth: Self.mainMinWidth)
        }
        .frame(minHeight: 420)
        .background(Color(nsColor: .windowBackgroundColor))
        .background(shortcuts)
    }

    private func toggleSidebar() {
        withAnimation(.easeOut(duration: 0.15)) { showSidebar.toggle() }
        model.focusToken += 1
    }

    // MARK: Header

    private var header: some View {
        HStack(spacing: 10) {
            Button { toggleSidebar() } label: { Image(systemName: "sidebar.left") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help(showSidebar ? "Hide chats (⌃⌘S)" : "Show chats (⌃⌘S)")
            Image(systemName: "sparkle")
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(.secondary)
            Text("Smol").font(.system(size: 15, weight: .semibold))
            if let title = model.currentTitle {
                Text(title)
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
            Spacer()
            Picker("", selection: $model.think) {
                Text("Fast").tag(false)
                Text("Think").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 120)
            Button { model.newChat() } label: { Image(systemName: "square.and.pencil") }
                .buttonStyle(.plain)
                .foregroundStyle(.secondary)
                .help("New chat (⌘K)")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private var shortcuts: some View {
        ZStack {
            Button("") { model.think.toggle() }.keyboardShortcut("t", modifiers: .command)
            Button("") { model.newChat() }.keyboardShortcut("k", modifiers: .command)
            Button("") { toggleSidebar() }.keyboardShortcut("s", modifiers: [.command, .control])
        }
        .frame(width: 0, height: 0)
        .opacity(0)
    }

    // MARK: Transcript

    private var transcript: some View {
        ScrollViewReader { proxy in
            ScrollView {
                if model.messages.isEmpty {
                    emptyState
                } else {
                    LazyVStack(alignment: .leading, spacing: 18) {
                        ForEach(model.messages) { message in
                            MessageRow(message: message, model: model, isLast: message.id == model.messages.last?.id)
                                .id(message.id)
                        }
                        Color.clear.frame(height: 1).id("end")
                    }
                    .padding(.horizontal, 20)
                    .padding(.vertical, 16)
                }
            }
            .onChange(of: model.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.15)) { proxy.scrollTo("end") }
            }
            .onChange(of: model.messages.last?.text) { _, _ in
                if model.phase == .answering { proxy.scrollTo("end") }
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 14) {
            Spacer(minLength: 40)
            Image(systemName: "sparkle").font(.system(size: 34)).foregroundStyle(.tertiary)
            Text("Ask me anything").font(.system(size: 20, weight: .semibold))
            Text("I run on your Mac. I can look up what you did on this computer, find and read your files, and check disk space, apps, memory and battery. This chat can't see your screen; press \(Config.hotkeyLabel) for that.")
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 420)
            VStack(spacing: 8) {
                ForEach(["What was I doing this morning?", "Find my lease agreement", "How much disk space do I have left?"], id: \.self) { prompt in
                    Button { model.send(prompt) } label: {
                        Text(prompt)
                            .font(.system(size: 13))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .background(Capsule().fill(Color.primary.opacity(0.07)))
                    }
                    .buttonStyle(.plain)
                }
            }
            Spacer(minLength: 40)
        }
        .frame(maxWidth: .infinity)
        .padding(20)
    }

    // MARK: Composer

    private var composer: some View {
        VStack(spacing: 6) {
            HStack(alignment: .bottom, spacing: 10) {
                ComposerField(text: $model.input, placeholder: "Message Smol…", focusToken: model.focusToken) { model.send() }
                Button {
                    if model.isBusy { model.stop() } else { model.send() }
                } label: {
                    Image(systemName: model.isBusy ? "stop.circle.fill" : "arrow.up.circle.fill").font(.system(size: 28))
                }
                .buttonStyle(.plain)
                .foregroundStyle(model.isBusy || canSend ? Color.accentColor : Color.secondary.opacity(0.5))
                .disabled(!model.isBusy && !canSend)
                .help(model.isBusy ? "Stop" : "Send (⏎)")
                .padding(.bottom, 4)
            }
            Text("⏎ send   ⇧⏎ new line   ⌘K new chat   ⌘T \(model.think ? "fast" : "think")   ⌃⌘S chats")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
        }
        .padding(.horizontal, 14)
        .padding(.top, 12)
        .padding(.bottom, 8)
    }
}

// MARK: - One message

private struct MessageRow: View {
    let message: ChatViewModel.Message
    @ObservedObject var model: ChatViewModel
    let isLast: Bool

    private var working: Bool { isLast && model.isBusy }

    var body: some View {
        switch message.role {
        case .user:
            HStack {
                Spacer(minLength: 70)
                Text(message.text)
                    .font(.system(size: 15))
                    .textSelection(.enabled)
                    .padding(.horizontal, 13)
                    .padding(.vertical, 9)
                    .background(RoundedRectangle(cornerRadius: 16, style: .continuous).fill(Color.accentColor.opacity(0.16)))
            }
        case .assistant:
            VStack(alignment: .leading, spacing: 6) {
                if !message.text.isEmpty {
                    RichText(text: message.text)
                }
                if message.text.isEmpty, working {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text(model.toolStatus ?? (model.think ? "Thinking… (\(model.thinkingChars) chars)" : "Reading…"))
                            .font(.system(size: 13))
                            .foregroundStyle(.secondary)
                    }
                }
                if let note = message.note {
                    Text(note)
                        .font(.system(size: 13))
                        .foregroundStyle(message.isError ? Color.red : Color.secondary)
                }
                if !message.files.isEmpty, !working {
                    FileCardList(files: message.files, answer: message.text)
                        .frame(maxWidth: 560, alignment: .leading)
                }
                if !message.text.isEmpty, !working {
                    HStack(spacing: 10) {
                        if let stats = message.stats {
                            Text(stats).font(.system(size: 11)).foregroundStyle(.tertiary)
                        }
                        Button { model.copy(message) } label: { Image(systemName: "doc.on.doc") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .help("Copy")
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - Markdown-ish text: paragraphs with inline styling, and fenced code blocks

struct RichText: View {
    let text: String

    enum Block: Equatable {
        case prose(String)
        case code(String)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            ForEach(Array(Self.blocks(text).enumerated()), id: \.offset) { _, block in
                switch block {
                case .prose(let p):
                    Text(Self.inline(p))
                        .font(.system(size: 15))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                case .code(let c):
                    ScrollView(.horizontal, showsIndicators: false) {
                        Text(c)
                            .font(.system(size: 13, design: .monospaced))
                            .textSelection(.enabled)
                            .padding(10)
                    }
                    .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.07)))
                }
            }
        }
    }

    /// Splits on ``` fences. An unclosed fence (a reply still streaming) is shown as code so far.
    static func blocks(_ text: String) -> [Block] {
        var out: [Block] = []
        var buffer: [Substring] = []
        var inCode = false
        func flush() {
            let joined = buffer.joined(separator: "\n")
            if inCode {
                out.append(.code(joined))
            } else if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                out.append(.prose(joined.trimmingCharacters(in: .newlines)))
            }
            buffer = []
        }
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            if line.trimmingCharacters(in: .whitespaces).hasPrefix("```") {
                flush()
                inCode.toggle()
                continue
            }
            buffer.append(line)
        }
        flush()
        return out
    }

    /// Inline markdown (bold, italics, code, links); bullets and headings tidied, indentation kept.
    static func inline(_ text: String) -> AttributedString {
        let tidied = text.split(separator: "\n", omittingEmptySubsequences: false).map { line -> String in
            let indent = line.prefix(while: { $0 == " " })
            let rest = line.dropFirst(indent.count)
            if rest.hasPrefix("* ") || rest.hasPrefix("- ") {
                return indent + (indent.isEmpty ? "• " : "◦ ") + rest.dropFirst(2)
            }
            if rest.hasPrefix("#") {
                let title = rest.drop(while: { $0 == "#" }).trimmingCharacters(in: .whitespaces)
                return title.isEmpty ? "" : "**\(title)**"
            }
            return String(line)
        }.joined(separator: "\n")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: tidied, options: options)) ?? AttributedString(text)
    }
}

// MARK: - Composer: Return sends, Shift/Option+Return is a new line, grows up to a few lines

struct ComposerField: View {
    @Binding var text: String
    var placeholder: String
    var focusToken: Int
    var onSend: () -> Void

    @State private var height: CGFloat = 22

    var body: some View {
        ComposerRepresentable(text: $text, height: $height, placeholder: placeholder, focusToken: focusToken, onSend: onSend)
            .frame(height: height)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(RoundedRectangle(cornerRadius: 14, style: .continuous).fill(Color.primary.opacity(0.06)))
            .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
    }
}

final class ComposerTextView: NSTextView {
    var placeholder = ""
    var onSend: (() -> Void)?

    override func keyDown(with event: NSEvent) {
        let isReturn = event.keyCode == 36 || event.keyCode == 76   // Return, keypad Enter
        if isReturn, !hasMarkedText() {                              // not while an input method is composing
            if event.modifierFlags.intersection([.shift, .option]).isEmpty {
                onSend?()
            } else {
                insertNewlineIgnoringFieldEditor(nil)
            }
            return
        }
        super.keyDown(with: event)
    }

    override func didChangeText() {
        super.didChangeText()
        needsDisplay = true   // the placeholder shows only while empty
    }

    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        guard string.isEmpty, !placeholder.isEmpty else { return }
        let attributes: [NSAttributedString.Key: Any] = [
            .font: font ?? NSFont.systemFont(ofSize: 15), .foregroundColor: NSColor.placeholderTextColor,
        ]
        let x = textContainerInset.width + (textContainer?.lineFragmentPadding ?? 0)
        (placeholder as NSString).draw(at: NSPoint(x: x, y: textContainerInset.height), withAttributes: attributes)
    }
}

private struct ComposerRepresentable: NSViewRepresentable {
    @Binding var text: String
    @Binding var height: CGFloat
    var placeholder: String
    var focusToken: Int
    var onSend: () -> Void

    static let minHeight: CGFloat = 22
    static let maxHeight: CGFloat = 150   // about seven lines, then it scrolls

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = false

        let tv = ComposerTextView()
        tv.delegate = context.coordinator
        tv.isRichText = false
        tv.allowsUndo = true
        tv.font = NSFont.systemFont(ofSize: 15)
        tv.drawsBackground = false
        tv.textContainerInset = .zero
        tv.textContainer?.lineFragmentPadding = 0
        tv.textContainer?.widthTracksTextView = true
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.autoresizingMask = [.width]
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.placeholder = placeholder
        tv.onSend = { [weak coordinator = context.coordinator] in coordinator?.parent.onSend() }
        tv.postsFrameChangedNotifications = true
        NotificationCenter.default.addObserver(
            context.coordinator, selector: #selector(Coordinator.frameChanged), name: NSView.frameDidChangeNotification, object: tv)

        scroll.documentView = tv
        context.coordinator.textView = tv
        context.coordinator.scroll = scroll
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        let c = context.coordinator
        c.parent = self
        guard let tv = c.textView else { return }
        if tv.string != text {
            tv.string = text
            tv.needsDisplay = true
        }
        c.recalculateHeight()
        if c.lastFocusToken != focusToken {
            c.lastFocusToken = focusToken
            DispatchQueue.main.async { tv.window?.makeFirstResponder(tv) }
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: ComposerRepresentable
        weak var textView: ComposerTextView?
        weak var scroll: NSScrollView?
        var lastFocusToken = -1

        init(_ parent: ComposerRepresentable) { self.parent = parent }

        func textDidChange(_ notification: Notification) {
            guard let tv = textView else { return }
            if parent.text != tv.string { parent.text = tv.string }
            recalculateHeight()
        }

        @objc func frameChanged() { recalculateHeight() }

        func recalculateHeight() {
            guard let tv = textView, let layout = tv.layoutManager, let container = tv.textContainer else { return }
            layout.ensureLayout(for: container)
            let content = ceil(layout.usedRect(for: container).height)
            let clamped = min(max(content, ComposerRepresentable.minHeight), ComposerRepresentable.maxHeight)
            scroll?.hasVerticalScroller = content > ComposerRepresentable.maxHeight
            if abs(parent.height - clamped) > 0.5 {
                DispatchQueue.main.async { [weak self] in self?.parent.height = clamped }
            }
        }
    }
}
