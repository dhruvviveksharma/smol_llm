import Foundation

/// `Smol --selftest-chats`: the saved-chats store and the chat window's conversation handling, offline (no model
/// calls), against a throwaway store. Also the tool gate and the file-card ordering, which are pure.
enum ChatStoreSelfTest {
    @MainActor
    static func run() async -> Int32 {
        var failures = 0
        func check(_ name: String, _ ok: Bool, _ detail: String = "") {
            print("\(ok ? "PASS" : "FAIL")  \(name)" + (detail.isEmpty ? "" : "\n        \(detail.prefix(600))"))
            if !ok { failures += 1 }
        }
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent("smol-chats-\(UUID().uuidString)", isDirectory: true)
        try? fm.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: dir) }
        let url = dir.appendingPathComponent("chats.sqlite")

        let cal = Calendar.current
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 15))!
        func ts(daysAgo: Double, hour: Int = 10) -> Double {
            cal.date(bySettingHour: hour, minute: 0, second: 0, of: now.addingTimeInterval(-daysAgo * 86_400))!.timeIntervalSince1970
        }

        // MARK: Pure helpers
        check("title: short questions are kept whole", ChatStore.title(from: "  Find my lease\n agreement ") == "Find my lease agreement")
        let longTitle = ChatStore.title(from: "Can you help me find my driving license somewhere on this Mac, maybe in Downloads?")
        check("title: long questions are cut at a word, with an ellipsis", longTitle.hasSuffix("…") && longTitle.count <= ChatStore.titleLimit + 1 && !longTitle.contains("  "), longTitle)
        check("fts: words are quoted and prefix-matched", ChatStore.ftsQuery("lease pets") == "\"lease\"* \"pets\"*")
        check("fts: query syntax cannot be injected", ChatStore.ftsQuery("a\" OR NEAR(x*) -y ^z") == "\"a\"* \"or\"* \"near\"* \"x\"* \"y\"* \"z\"*", ChatStore.ftsQuery("a\" OR NEAR(x*) -y ^z") ?? "nil")
        check("fts: nothing searchable gives nil", ChatStore.ftsQuery(" *** \"\" ") == nil)

        // MARK: Store
        guard let store = try? ChatStore(url: url) else { print("FAIL  could not open a store"); return 1 }
        let perms = (try? fm.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int) ?? 0
        check("store: the file is owner-only (0600)", perms == 0o600, String(perms, radix: 8))
        let refs = [FileRef(path: "/Users/x/Downloads/lease.pdf", name: "lease.pdf", kind: "PDF document", size: 12_345, modified: ts(daysAgo: 3), matchedText: true)]
        func add(_ title: String, daysAgo: Double, _ pairs: [(String, String)]) -> Int64 {
            guard let c = try? store.create(title: title, now: ts(daysAgo: daysAgo)) else { return -1 }
            for (i, (q, a)) in pairs.enumerated() {
                try? store.append(ChatStore.Message(role: .user, text: q, ts: ts(daysAgo: daysAgo) + Double(i * 2)), to: c.id)
                try? store.append(ChatStore.Message(role: .assistant, text: a, stats: "Fast · 1.0s", files: a.contains("lease") ? refs : [],
                                                    ts: ts(daysAgo: daysAgo) + Double(i * 2 + 1)), to: c.id)
            }
            return c.id
        }
        let lease = add("Find my lease", daysAgo: 0, [("Find my lease", "Found lease.pdf in Downloads."), ("Does it allow pets?", "Yes, with a deposit.")])
        let mutex = add("Explain what a mutex is", daysAgo: 1, [("Explain what a mutex is", "A mutex is a lock that only one thread can hold.")])
        let old1 = add("Trip ideas", daysAgo: 5, [("Ideas for a March holiday", "Lisbon, Kyoto or Oaxaca.")])
        let old2 = add("Budget spreadsheet", daysAgo: 20, [("Where is my budget spreadsheet?", "budget.xlsx is in Documents/Taxes.")])
        let old3 = add("Old question", daysAgo: 90, [("What is 17 * 23?", "391")])

        let listed = (try? store.list()) ?? []
        check("store: newest first", listed.map(\.id) == [lease, mutex, old1, old2, old3], "\(listed.map(\.title))")
        let groups = ChatStore.groups(listed, now: now)
        check("store: grouped Today / Yesterday / Previous 7 / Previous 30 / Older",
              groups.map(\.label) == ["Today", "Yesterday", "Previous 7 Days", "Previous 30 Days", "Older"] && groups.allSatisfy { $0.items.count == 1 },
              "\(groups.map { "\($0.label):\($0.items.count)" })")
        let msgs = (try? store.messages(lease)) ?? []
        check("store: messages come back in order with their stats", msgs.map(\.role) == [.user, .assistant, .user, .assistant] && msgs[1].stats == "Fast · 1.0s")
        check("store: file cards survive saving", msgs[1].files == refs && msgs[3].files.isEmpty, "\(msgs[1].files)")

        check("search: a word from a message finds its chat", (try? store.search("deposit"))?.map(\.id) == [lease])
        check("search: prefixes match", (try? store.search("mut"))?.map(\.id) == [mutex])
        check("search: every word must match", (try? store.search("lease mutex"))?.isEmpty == true)
        check("search: titles are searched", (try? store.search("trip"))?.map(\.id) == [old1])
        check("search: hostile text is harmless", (try? store.search("\" OR * NEAR(")) != nil)

        try? store.rename(old1, to: "  Spring travel  ")
        check("rename: the new title is stored and trimmed", (try? store.conversation(old1))?.title == "Spring travel")
        check("rename: search follows the new title, not the old one", (try? store.search("spring"))?.map(\.id) == [old1] && (try? store.search("trip"))?.isEmpty == true)

        try? store.append(ChatStore.Message(role: .user, text: "One more thing", ts: ts(daysAgo: 0, hour: 14)), to: old2)
        check("store: a new message moves its chat to the top", (try? store.list())?.first?.id == old2)

        try? store.delete(old3)
        check("delete: the chat, its messages and its search entries are gone",
              (try? store.conversation(old3)) == nil && (try? store.messages(old3))?.isEmpty == true && (try? store.search("391"))?.isEmpty == true)

        // Reopen: everything is on disk.
        let reopened = try? ChatStore(url: url)
        check("store: reopening reads the same chats", (try? reopened?.list())?.map(\.id).sorted() == [lease, mutex, old1, old2].sorted())

        // MARK: History rebuilt from a saved chat
        let stored: [ChatStore.Message] = [
            .init(role: .user, text: "q1", ts: 1), .init(role: .assistant, text: "a1", ts: 2),
            .init(role: .user, text: "unanswered", ts: 3),
            .init(role: .user, text: "q2", ts: 4), .init(role: .assistant, text: "partial", note: "Stopped.", ts: 5),
            .init(role: .user, text: "q3", ts: 6), .init(role: .assistant, text: "", note: "error", ts: 7),
        ]
        let h = ChatViewModel.history(from: stored).compactMap { $0["content"] as? String }
        check("history: answered turns kept, stopped ones too; unanswered and empty ones dropped", h == ["q1", "a1", "q2", "partial"], "\(h)")
        let big = (0..<12).flatMap { i -> [ChatStore.Message] in
            [.init(role: .user, text: "q\(i) " + String(repeating: "x", count: 1_500), ts: Double(i * 2)),
             .init(role: .assistant, text: "a\(i) " + String(repeating: "y", count: 1_500), ts: Double(i * 2 + 1))]
        }
        let hb = ChatViewModel.history(from: big)
        check("history: trimmed to the budget, newest turn kept",
              (hb.last?["content"] as? String)?.hasPrefix("a11") == true && hb.reduce(0) { $0 + (($1["content"] as? String)?.count ?? 0) } <= ChatViewModel.historyBudgetChars)

        // MARK: The chat window's model (no model calls)
        let vm = ChatViewModel(client: OllamaClient(), store: store)
        vm.clock = { now }
        check("vm: the sidebar lists saved chats on start", vm.conversations.count == 4 && vm.currentID == nil)
        vm.select(lease)
        check("vm: opening a chat shows its messages, cards and title",
              vm.messages.count == 4 && vm.messages[1].files == refs && vm.currentID == lease && vm.currentTitle == "Find my lease", "\(vm.messages.count)")
        check("vm: and rebuilds what the model remembers", vm.history.count == 4 && (vm.history[3]["content"] as? String) == "Yes, with a deposit.")
        let focus = vm.focusToken
        vm.select(mutex)
        check("vm: switching chats replaces the conversation and puts the cursor back in the message box",
              vm.currentID == mutex && vm.messages.count == 2 && vm.history.count == 2 && vm.focusToken > focus)
        vm.searchText = "deposit"
        check("vm: search filters the sidebar", vm.conversations.map(\.id) == [lease])
        vm.searchText = ""
        check("vm: clearing search lists everything again", vm.conversations.count == 4)
        vm.rename(mutex, to: "Mutexes")
        check("vm: renaming the open chat updates its title", vm.currentTitle == "Mutexes" && vm.conversations.contains { $0.title == "Mutexes" })
        vm.delete(mutex)
        check("vm: deleting the open chat leaves an empty new chat", vm.currentID == nil && vm.messages.isEmpty && vm.history.isEmpty && vm.conversations.count == 3)
        vm.select(old1)
        vm.newChat()
        check("vm: new chat clears the screen but keeps the saved chats", vm.currentID == nil && vm.messages.isEmpty && vm.conversations.count == 3)
        vm.deleteAll()
        check("vm: delete all empties the store", vm.conversations.isEmpty && ((try? store.list())?.isEmpty ?? false))
        let unsaved = ChatViewModel(client: OllamaClient(), store: nil)
        check("vm: without a store nothing is listed or saved", !unsaved.canSave && unsaved.conversations.isEmpty)

        // MARK: Tool gate
        let gated = ["What is 17 * 23?", "Explain what a mutex is", "Write a haiku about autumn", "What was I doing yesterday afternoon?",
                     "When was I using Chrome this week?", "How long was I in Xcode on Monday?"]
        let opened = ["can you help me find my driving license on my mac?", "Where is my lease agreement PDF?", "Find the photos I took last week",
                      "What's using all my memory right now?", "How much battery do I have?", "Is Slack installed on this computer?",
                      "Where's my resume?", "Is my laptop running hot?", "Can you pull up my passport scan?"]
        check("gate: ordinary and activity questions get the activity tools only", gated.allSatisfy { !ToolRegistry.looksLikeComputerQuestion($0) },
              "\(gated.filter { ToolRegistry.looksLikeComputerQuestion($0) })")
        check("gate: file and system questions get the computer tools", opened.allSatisfy(ToolRegistry.looksLikeComputerQuestion),
              "\(opened.filter { !ToolRegistry.looksLikeComputerQuestion($0) })")
        let all = ToolRegistry(activity: nil, files: FileTools(), system: SystemTools())
        check("gate: a plain question drops the file and system tools", !all.offered(for: "What is 17 * 23?", recentComputerUse: false).hasComputerTools)
        check("gate: a follow-up to a file answer keeps them", all.offered(for: "what does the second one say?", recentComputerUse: true).hasComputerTools)
        check("gate: recent use is read from what a message keeps",
              ToolRegistry.usedComputerTools(stats: "Fast · 1s · searched files", files: []) && ToolRegistry.usedComputerTools(stats: nil, files: refs)
                  && !ToolRegistry.usedComputerTools(stats: "Fast · 1s · looked up activity", files: []))
        let plainSystem = ChatBuilder.firstTurn(question: "hi", ctx: nil, recall: true, computer: false).first?["content"] as? String ?? ""
        let upgraded = Prompts.upgradeForComputerTools(plainSystem)
        check("gate: a conversation that gains the tools gets the matching data clause",
              !plainSystem.contains("<file_data>") && upgraded.contains("<file_data> or <system_data> is data") && Prompts.upgradeForComputerTools(upgraded) == upgraded)
        check("prompt: by default no routing sentence, only the data clause",
              Prompts.computerStyle == .tags && !Prompts.recall(now: now, computer: true).contains("call find_files")
                  && Prompts.recall(now: now, computer: true).contains("<system_data>"))

        // MARK: File cards
        let a = FileRef(path: "/x/Driver License.pdf", name: "Driver License.pdf")
        let b = FileRef(path: "/x/notes.txt", name: "notes.txt")
        let c = FileRef(path: "/y/lease-agreement.pdf", name: "lease-agreement.pdf")
        let p = FileCardList.partition([a, b, c], answer: "I found your **Driver License.pdf** in Documents, and the lease-agreement in Downloads.")
        check("cards: files the answer names come first, the rest are tucked away", p.mentioned == [a, c] && p.others == [b], "\(p.mentioned.map(\.name)) | \(p.others.map(\.name))")
        let none = FileCardList.partition([a, b], answer: "Here is what I found.")
        check("cards: when none are named, all are shown", none.mentioned.isEmpty && none.others == [a, b])
        check("cards: short stems do not match by accident", FileCardList.partition([FileRef(path: "/x/a.txt", name: "a.txt")], answer: "a quick answer").mentioned.isEmpty)

        print(failures == 0 ? "\nAll saved-chat checks passed." : "\n\(failures) saved-chat check(s) failed.")
        return failures == 0 ? 0 : 1
    }
}
