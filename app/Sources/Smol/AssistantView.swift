import SwiftUI

struct AssistantView: View {
    @ObservedObject var model: AssistantViewModel
    var onClose: () -> Void
    var snapshot = false

    @FocusState private var focused: Bool

    private var showBody: Bool { model.phase != .idle || model.errorText != nil }

    var body: some View {
        VStack(spacing: 0) {
            inputRow
            contextRow
            if showBody {
                Divider().opacity(0.5)
                answerArea
            }
            footer
        }
        .frame(width: 680)
        .fixedSize(horizontal: false, vertical: true)
        .background(panelBackground)
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 18, style: .continuous).strokeBorder(Color.primary.opacity(0.10)))
        .onExitCommand(perform: onClose)
        .onChange(of: model.focusToken) { _, _ in focused = true }
        .onAppear { focused = true }
        .background(shortcuts)
    }

    // MARK: pieces

    @ViewBuilder private var panelBackground: some View {
        if snapshot {
            Color(nsColor: .windowBackgroundColor)
        } else {
            Rectangle().fill(.regularMaterial)
        }
    }

    private var shortcuts: some View {
        ZStack {
            Button("") { model.think.toggle() }.keyboardShortcut("t", modifiers: .command)
            Button("") { model.clear() }.keyboardShortcut("k", modifiers: .command)
        }
        .frame(width: 0, height: 0)
        .opacity(0)
    }

    private var inputRow: some View {
        HStack(spacing: 12) {
            Image(systemName: "sparkle")
                .font(.system(size: 18, weight: .semibold))
                .foregroundStyle(.secondary)
            TextField("Ask about your screen, or anything…", text: $model.query)
                .textFieldStyle(.plain)
                .font(.system(size: 20))
                .focused($focused)
                .onSubmit { model.send() }
            Picker("", selection: $model.think) {
                Text("Fast").tag(false)
                Text("Think").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 120)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 14)
    }

    private var contextRow: some View {
        HStack(spacing: 8) {
            switch model.screenState {
            case .capturing:
                ProgressView().controlSize(.small)
                Text("Looking at your screen…")
            case .ready(let label):
                Button {
                    model.useScreen.toggle()
                } label: {
                    Label(model.useScreen ? label : "Screen off — click to include", systemImage: model.useScreen ? "display" : "eye.slash")
                        .lineLimit(1)
                }
                .buttonStyle(.plain)
                if model.selectionChars > 0 && model.useScreen {
                    Text("· selection (\(model.selectionChars) chars)")
                }
            case .noAccess:
                Image(systemName: "eye.slash")
                Button("Screen Recording is off — grant access…") { model.grantScreenAccess() }
                    .buttonStyle(.link)
            case .failed(let why):
                Image(systemName: "exclamationmark.triangle")
                Text(why).lineLimit(1)
            }
            Spacer()
        }
        .font(.system(size: 12))
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.bottom, 10)
    }

    private var answerArea: some View {
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    if !model.lastQuestion.isEmpty {
                        Text(model.lastQuestion)
                            .font(.system(size: 13, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    if model.phase == .waiting {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text(model.toolStatus ?? (model.think ? "Thinking… (\(model.thinkingChars) chars)" : "Reading…"))
                                .foregroundStyle(.secondary)
                        }
                    }
                    if !model.answer.isEmpty {
                        Text(rendered)
                            .font(.system(size: 15))
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    if model.phase == .done, !model.files.isEmpty {
                        FileCardList(files: model.files, answer: model.answer)
                    }
                    if let error = model.errorText {
                        Text(error).font(.system(size: 13)).foregroundStyle(.red)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(18)
            }
            .frame(maxHeight: 420)  // hugs content (inside fixedSize) up to this cap, then scrolls
            .onChange(of: model.answer) { _, _ in
                if model.phase == .answering { proxy.scrollTo("end") }
            }
        }
    }

    private var footer: some View {
        HStack(spacing: 12) {
            Text("⏎ ask   ⌘T \(model.think ? "fast" : "think")   ⌘K new   esc close")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
            Spacer()
            if model.phase == .done, !model.answer.isEmpty {
                if let stats = model.stats {
                    Text(stats).font(.system(size: 11)).foregroundStyle(.tertiary)
                }
                Button { model.rate(1) } label: {
                    Image(systemName: model.feedback == 1 ? "hand.thumbsup.fill" : "hand.thumbsup")
                }
                Button { model.rate(-1) } label: {
                    Image(systemName: model.feedback == -1 ? "hand.thumbsdown.fill" : "hand.thumbsdown")
                }
                Button { model.copyAnswer() } label: { Image(systemName: "doc.on.doc") }
            }
        }
        .buttonStyle(.plain)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }

    /// Inline markdown (bold, code) with bullet markers tidied; block syntax isn't rendered.
    private var rendered: AttributedString {
        let tidied = model.answer
            .split(separator: "\n", omittingEmptySubsequences: false)
            .map { line -> String in
                let trimmed = line.drop(while: { $0 == " " })
                if trimmed.hasPrefix("* ") || trimmed.hasPrefix("- ") { return "• " + String(trimmed.dropFirst(2)) }
                return String(line)
            }
            .joined(separator: "\n")
        let options = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        return (try? AttributedString(markdown: tidied, options: options)) ?? AttributedString(model.answer)
    }
}
