import Foundation

/// Where the file tools may look, and what they must never list or read. One place, so `find_files`,
/// `read_file` and `system_info` all agree.
///
/// In scope: your home folder, plus iCloud Drive and the cloud-provider folders (Dropbox, Google Drive,
/// OneDrive), which macOS keeps inside ~/Library. The rest of ~/Library is application data, not documents.
///
/// Never listed or readable: hidden folders and files, code dependencies and build output, the inside of
/// app and photo-library bundles, credential and key files, password-manager data, and Smol's own data.
struct FileScope: Sendable {
    /// The real (symlink-resolved) home folder, without a trailing slash.
    let home: String
    let supportDir: String
    /// iCloud Drive and each ~/Library/CloudStorage provider folder that exists.
    let cloudRoots: [String]

    enum Reason: String, Sendable {
        case hidden = "hidden folder or file"
        case dependencies = "code dependencies or build output"
        case appBundle = "inside an app or library bundle"
        case credential = "credential or key file"
        case smolData = "Smol's own data"
    }

    enum Verdict: Equatable, Sendable {
        case allowed
        case outOfScope
        case skipped(Reason)
    }

    init(home: URL = FileManager.default.homeDirectoryForCurrentUser, supportDir: URL? = nil) {
        let h = home.resolvingSymlinksInPath().path
        self.home = h
        self.supportDir = (supportDir ?? Config.supportDir).resolvingSymlinksInPath().path
        var roots: [String] = []
        let fm = FileManager.default
        let icloud = h + "/Library/Mobile Documents/com~apple~CloudDocs"
        var isDir: ObjCBool = false
        if fm.fileExists(atPath: icloud, isDirectory: &isDir), isDir.boolValue { roots.append(icloud) }
        let storage = h + "/Library/CloudStorage"
        if let names = try? fm.contentsOfDirectory(atPath: storage) {
            for name in names.sorted() where !name.hasPrefix(".") {
                var d: ObjCBool = false
                if fm.fileExists(atPath: storage + "/" + name, isDirectory: &d), d.boolValue { roots.append(storage + "/" + name) }
            }
        }
        self.cloudRoots = roots
    }

    // MARK: Rules

    /// Bundles whose contents are never listed (the bundle itself can be).
    static let bundleSuffixes = [".app", ".photoslibrary", ".sparsebundle", ".imovielibrary", ".fcpbundle"]
    static let passwordManagerPrefixes = ["1password", "bitwarden", "keepass", "lastpass", "dashlane"]
    private static let extraCredentialNames = ["id_ecdsa", "id_dsa", "known_hosts", "authorized_keys", "wallet.dat"]
    private static let extraCredentialSuffixes = [".keychain", ".keychain-db", ".jks", ".ppk", ".asc"]

    /// Decides one path. Pass a standardized absolute path; for anything you are about to read, check the
    /// symlink-resolved path as well (`verdictResolving`).
    func verdict(_ rawPath: String) -> Verdict {
        let path = (rawPath as NSString).standardizingPath
        if path == supportDir || path.hasPrefix(supportDir + "/") { return .skipped(.smolData) }
        guard path.hasPrefix(home + "/") else { return .outOfScope }

        // Components below the root this path belongs to (home, or a cloud folder inside ~/Library).
        var below: Substring
        if let cloud = cloudRoots.first(where: { path == $0 || path.hasPrefix($0 + "/") }) {
            below = path.dropFirst(cloud.count)
        } else {
            below = path.dropFirst(home.count)
            if below.hasPrefix("/Library") && (below.count == 8 || below.dropFirst(8).hasPrefix("/")) { return .outOfScope }
        }
        let parts = below.split(separator: "/").map(String.init)
        for (i, part) in parts.enumerated() {
            let isLast = i == parts.count - 1
            if part.hasPrefix(".") { return .skipped(.hidden) }
            if FileWatcher.ignoredComponents.contains(part) { return .skipped(.dependencies) }
            let lower = part.lowercased()
            if !isLast, Self.bundleSuffixes.contains(where: { lower.hasSuffix($0) }) { return .skipped(.appBundle) }
            if Self.passwordManagerPrefixes.contains(where: { lower.hasPrefix($0) }) { return .skipped(.credential) }
        }
        if let name = parts.last, Self.isCredentialName(name) { return .skipped(.credential) }
        return .allowed
    }

    /// Resolves symlinks first, so a link inside your documents that points at ~/.ssh cannot be used to
    /// reach it. Both the path as given and where it really points must be allowed.
    func verdictResolving(_ rawPath: String) -> Verdict {
        let given = verdict(rawPath)
        guard given == .allowed else { return given }
        return verdict(URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().path)
    }

    static func isCredentialName(_ name: String) -> Bool {
        let lower = name.lowercased()
        let names = FileWatcher.credentialNames + extraCredentialNames
        if names.contains(where: { lower == $0 || lower.hasPrefix($0 + ".") || lower.hasPrefix($0 + "_") }) { return true }
        return (FileWatcher.credentialSuffixes + extraCredentialSuffixes).contains(where: { lower.hasSuffix($0) })
    }

    // MARK: Where to search

    /// The places a search runs over: each non-hidden folder directly inside home except Library, plus
    /// the cloud folders. (Spotlight is queried per place, so ~/Library's ~430,000 entries never crowd out
    /// your documents.) Files sitting directly in home are matched by name separately.
    func searchRoots() -> [String] {
        var roots: [String] = []
        let fm = FileManager.default
        for name in ((try? fm.contentsOfDirectory(atPath: home)) ?? []).sorted() where !name.hasPrefix(".") && name != "Library" {
            var isDir: ObjCBool = false
            let path = home + "/" + name
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue, verdict(path) == .allowed,
               !Self.bundleSuffixes.contains(where: { name.lowercased().hasSuffix($0) }) { roots.append(path) }
        }
        return roots + cloudRoots
    }

    /// Loose files directly inside the home folder (not folders), allowed ones only.
    func homeLevelFiles() -> [String] {
        let fm = FileManager.default
        return ((try? fm.contentsOfDirectory(atPath: home)) ?? []).sorted().compactMap { name in
            let path = home + "/" + name
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: path, isDirectory: &isDir), !isDir.boolValue, verdict(path) == .allowed else { return nil }
            return path
        }
    }

    // MARK: Folder arguments

    enum FolderError: Error { case message(String) }

    /// Turns what the model passed ('Downloads', '~/Projects', '/Users/me/Documents/Taxes', 'iCloud Drive')
    /// into a real folder inside scope, or a message saying why not.
    func resolveFolder(_ raw: String) -> Result<String, FolderError> {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = text.lowercased()
        let fm = FileManager.default
        var candidates: [String] = []
        switch lower {
        case "", "~", "home", "my mac", "mac", "computer", "everywhere", "anywhere": return .success(home)
        case "icloud", "icloud drive": candidates = cloudRoots.filter { $0.contains("CloudDocs") }
        case "downloads", "documents", "desktop", "pictures", "movies", "music", "public":
            candidates = [home + "/" + lower.prefix(1).uppercased() + lower.dropFirst()]
        default:
            if text.hasPrefix("~/") { candidates = [home + String(text.dropFirst(1))] }
            else if text.hasPrefix("/") { candidates = [text] }
            else { candidates = [home + "/" + text, home + "/Documents/" + text, home + "/Downloads/" + text, home + "/Desktop/" + text] }
        }
        for candidate in candidates {
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: candidate, isDirectory: &isDir), isDir.boolValue else { continue }
            let resolved = URL(fileURLWithPath: candidate).resolvingSymlinksInPath().path
            if resolved == home { return .success(home) }
            switch verdictResolving(resolved) {
            case .allowed: return .success(resolved)
            case .outOfScope: return .failure(.message("'\(Fmt.clean(text, 60))' is outside the places Smol searches (your home folder and iCloud Drive)."))
            case .skipped(let reason): return .failure(.message("'\(Fmt.clean(text, 60))' is not searched: \(reason.rawValue)."))
            }
        }
        return .failure(.message("No folder named '\(Fmt.clean(text, 60))' was found. Try Downloads, Documents, Desktop, a folder name, or leave folder out to search everywhere."))
    }
}
