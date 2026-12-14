import SwiftUI

/// The chat window's list of saved conversations: search, New chat, and one row per chat grouped by when it was
/// last used. Right-click (or double-click) to rename; right-click to delete, with a confirmation.
struct ChatSidebar: View {
    @ObservedObject var model: ChatViewModel

    @State private var renaming: Int64?
    @State private var draft = ""
    @State private var pendingDelete: ChatStore.Conversation?
    @FocusState private var renameFocused: Bool

    static let width: CGFloat = 240

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.tertiary)
                    TextField("Search chats", text: $model.searchText)
                        .textFieldStyle(.plain)
                    if !model.searchText.isEmpty {
                        Button { model.searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                            .buttonStyle(.plain)
                            .foregroundStyle(.tertiary)
                            .help("Clear search")
                    }
                }
                .font(.system(size: 13))
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
                .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.primary.opacity(0.06)))
                Button { model.newChat() } label: { Image(systemName: "square.and.pencil") }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .help("New chat (⌘K)")
            }
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .padding(.bottom, 8)

            if model.conversations.isEmpty {
                VStack(spacing: 6) {
                    Spacer()
                    Text(model.searchText.isEmpty ? (model.canSave ? "No saved chats yet" : "Chats are not being saved") : "No chats match")
                        .font(.system(size: 13))
                        .foregroundStyle(.secondary)
                    if model.searchText.isEmpty, model.canSave {
                        Text("Conversations are kept here until you delete them.")
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                    }
                    Spacer()
                }
                .padding(.horizontal, 16)
                .frame(maxWidth: .infinity)
            } else {
                List(selection: selection) {
                    ForEach(model.groups) { group in
                        Section(group.label) {
                            ForEach(group.items) { conv in
                                row(conv).tag(conv.id)
                            }
                        }
                    }
                }
                .listStyle(.sidebar)
                .scrollContentBackground(.hidden)
            }
        }
        .frame(width: Self.width)
        .confirmationDialog("Delete this chat?", isPresented: deleteDialogShown, presenting: pendingDelete) { conv in
            Button("Delete", role: .destructive) { model.delete(conv.id) }
            Button("Cancel", role: .cancel) {}
        } message: { conv in
            Text("“\(conv.title)” will be removed from this Mac. This can't be undone.")
        }
    }

    /// Clicking a row opens that chat (and puts the cursor back in the message box).
    private var selection: Binding<Int64?> {
        Binding(get: { model.currentID }, set: { id in
            if let id, renaming != id { model.select(id) }
        })
    }

    private var deleteDialogShown: Binding<Bool> {
        Binding(get: { pendingDelete != nil }, set: { if !$0 { pendingDelete = nil } })
    }

    @ViewBuilder private func row(_ conv: ChatStore.Conversation) -> some View {
        Group {
            if renaming == conv.id {
                TextField("Title", text: $draft)
                    .textFieldStyle(.plain)
                    .focused($renameFocused)
                    .onSubmit { commitRename(conv.id) }
                    .onExitCommand { renaming = nil }
                    .onChange(of: renameFocused) { _, focused in if !focused, renaming == conv.id { commitRename(conv.id) } }
            } else {
                Text(conv.title)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .simultaneousGesture(TapGesture(count: 2).onEnded { startRename(conv) })
            }
        }
        .font(.system(size: 13))
        .help(conv.title)
        .contextMenu {
            Button("Rename…") { startRename(conv) }
            Divider()
            Button("Delete…", role: .destructive) { pendingDelete = conv }
        }
    }

    private func startRename(_ conv: ChatStore.Conversation) {
        draft = conv.title
        renaming = conv.id
        DispatchQueue.main.async { renameFocused = true }
    }

    private func commitRename(_ id: Int64) {
        let title = draft
        renaming = nil
        model.rename(id, to: title)
    }
}
