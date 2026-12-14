import AppKit
import SwiftUI

/// File cards under an answer: the files a tool actually returned (never paths the model wrote itself), each
/// with its icon, folder, size and date, plus Reveal in Finder and Copy path. Smol never opens a file; showing
/// it in Finder is the one thing a click does, and only when you click.
///
/// Files the answer mentions by name come first; the rest of what the search returned sits behind "N more".
struct FileCardList: View {
    let files: [FileRef]
    let answer: String
    @State private var showAll = false

    var body: some View {
        let parts = Self.partition(files, answer: answer)
        if !files.isEmpty {
            VStack(alignment: .leading, spacing: 6) {
                ForEach(parts.mentioned, id: \.path) { FileCard(file: $0) }
                if !parts.others.isEmpty {
                    if showAll || parts.mentioned.isEmpty {
                        ForEach(parts.others, id: \.path) { FileCard(file: $0) }
                    }
                    if !parts.mentioned.isEmpty {
                        Button {
                            withAnimation(.easeOut(duration: 0.15)) { showAll.toggle() }
                        } label: {
                            Label(showAll ? "Show fewer" : "\(parts.others.count) more found",
                                  systemImage: showAll ? "chevron.up" : "chevron.down")
                                .font(.system(size: 12))
                        }
                        .buttonStyle(.plain)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                    }
                }
            }
            .padding(.top, 2)
        }
    }

    /// Files the answer names (by full name, or by name without its extension when that is distinctive), in the
    /// order the tool returned them; then the rest. Pure, tested.
    static func partition(_ files: [FileRef], answer: String) -> (mentioned: [FileRef], others: [FileRef]) {
        let text = answer.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
        var mentioned: [FileRef] = []
        var others: [FileRef] = []
        for f in files {
            let name = f.name.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: nil)
            let stem = (name as NSString).deletingPathExtension
            let hit = text.contains(name) || (stem.count >= 6 && text.contains(stem))
            if hit { mentioned.append(f) } else { others.append(f) }
        }
        return (mentioned, others)
    }
}

struct FileCard: View {
    let file: FileRef
    @State private var copied = false
    @State private var hovering = false

    private var url: URL { URL(fileURLWithPath: file.path) }
    private var exists: Bool { FileManager.default.fileExists(atPath: file.path) }

    var body: some View {
        let present = exists
        HStack(spacing: 10) {
            Image(nsImage: Self.icon(for: file.path))
                .resizable()
                .frame(width: 30, height: 30)
                .opacity(present ? 1 : 0.4)
            VStack(alignment: .leading, spacing: 2) {
                Text(file.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                Text(Self.detail(file, exists: present))
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer(minLength: 8)
            Button {
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } label: {
                Label("Show in Finder", systemImage: "magnifyingglass")
                    .labelStyle(.iconOnly)
            }
            .disabled(!present)
            .help(present ? "Show in Finder" : "This file has moved or been deleted")
            Button {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.path, forType: .string)
                copied = true
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { copied = false }
            } label: {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
            }
            .help("Copy path")
        }
        .buttonStyle(.borderless)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(hovering ? 0.08 : 0.05)))
        .onHover { hovering = $0 }
        .contextMenu {
            Button("Show in Finder") { NSWorkspace.shared.activateFileViewerSelecting([url]) }.disabled(!present)
            Button("Copy Path") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(file.path, forType: .string)
            }
        }
    }

    /// "~/Documents/ID · 1.2 MB · Dec 9 2026", or why it can't be shown.
    static func detail(_ f: FileRef, exists: Bool) -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath().path
        let folder = FileTools.tilde((f.path as NSString).deletingLastPathComponent, home: home)
            .replacingOccurrences(of: "~/Library/Mobile Documents/com~apple~CloudDocs", with: "iCloud Drive")
        var parts = [folder]
        if let s = f.size { parts.append(FileTools.sizeText(s)) }
        if let m = f.modified { parts.append(Self.date(Date(timeIntervalSince1970: m))) }
        if !exists { parts.append("moved or deleted") } else if f.inCloudOnly { parts.append("in iCloud") }
        return parts.joined(separator: " · ")
    }

    static func date(_ d: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = Calendar.current.isDate(d, equalTo: Date(), toGranularity: .year) ? "MMM d" : "MMM d yyyy"
        return f.string(from: d)
    }

    @MainActor private static var icons: [String: NSImage] = [:]

    /// The Finder icon (cached per file: these are asked for on every redraw).
    @MainActor static func icon(for path: String) -> NSImage {
        if let cached = icons[path] { return cached }
        let image = NSWorkspace.shared.icon(forFile: path)
        if icons.count > 400 { icons.removeAll() }
        icons[path] = image
        return image
    }
}
