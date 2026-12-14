import Foundation

// Privacy is enforced at INGEST: collectors ask this filter before anything touches the DB,
// so excluded content is never stored and cannot leak through a query or a summary.
//
// Built-in defaults live in code and cannot be removed by editing privacy.json; the file only
// ADDS to them (extra* keys) and lists the project roots to watch.

struct PrivacyConfig: Codable {
    var note: String? = "Edit the extra* lists to exclude more. Built-in defaults always apply."
    var extraExcludedBundles: [String] = []
    var extraExcludedAppNames: [String] = []
    var extraDomainDenylist: [String] = []
    var extraTitlePatterns: [String] = []
    var watchedRoots: [String] = PrivacyConfig.defaultRoots

    /// Folders whose immediate children are projects. Matched as plain strings (no disk access),
    /// so roots that don't exist cost nothing.
    static let defaultRoots = [
        "~/Downloads/Projects", "~/Documents/GitHub", "~/Developer", "~/code", "~/src", "~/dev", "~/projects", "~/repos",
    ]

    init() {}
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        note = try c.decodeIfPresent(String.self, forKey: .note)
        extraExcludedBundles = try c.decodeIfPresent([String].self, forKey: .extraExcludedBundles) ?? []
        extraExcludedAppNames = try c.decodeIfPresent([String].self, forKey: .extraExcludedAppNames) ?? []
        extraDomainDenylist = try c.decodeIfPresent([String].self, forKey: .extraDomainDenylist) ?? []
        extraTitlePatterns = try c.decodeIfPresent([String].self, forKey: .extraTitlePatterns) ?? []
        watchedRoots = try c.decodeIfPresent([String].self, forKey: .watchedRoots) ?? PrivacyConfig.defaultRoots
    }
}

final class PrivacyFilter: @unchecked Sendable {
    enum Verdict: Equatable {
        case allow
        case exclude(String)
    }

    // MARK: Defaults

    static let defaultBundles: Set<String> = [
        "com.1password.1password", "com.1password.1password7", "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx", "com.bitwarden.desktop", "org.keepassxc.keepassxc",
        "com.dashlane.dashlane", "com.lastpass.lastpass", "com.apple.keychainaccess",
        "com.apple.passwords", "com.apple.loginwindow", "local.smol.assistant",
    ]
    /// Matched case-insensitively against the app's display name (covers unbundled processes).
    static let defaultAppNameFragments = ["1password", "bitwarden", "keepass", "dashlane", "lastpass", "keychain access"]
    static let defaultDomains = [
        "chase.com", "bankofamerica.com", "wellsfargo.com", "citi.com", "citibank.com", "capitalone.com",
        "americanexpress.com", "usbank.com", "discover.com", "ally.com", "schwab.com", "fidelity.com",
        "vanguard.com", "etrade.com", "robinhood.com", "coinbase.com", "paypal.com", "venmo.com",
        "wise.com", "irs.gov", "ssa.gov", "turbotax.intuit.com", "mychart.com", "healthcare.gov",
        "1password.com", "lastpass.com", "bitwarden.com", "dashlane.com",
        "accounts.google.com", "login.microsoftonline.com", "appleid.apple.com", "id.apple.com",
    ]
    static let defaultTitlePatterns = [
        "incognito", "inprivate", "private browsing", "private window", "\\(private\\)",
    ]
    /// A command whose first word is one of these is never recorded (they print or handle secrets).
    static let skippedCommands: Set<String> = [
        "pass", "op", "security", "gpg", "gpg2", "vault", "aws-vault", "printenv", "env", "export",
        "history", "ssh-add", "age", "sops",
    ]
    static let sensitivePathParts = [
        "/.ssh", "/.aws", "/.gnupg", "/.kube", "/library/keychains", "/.config/gh", "/.netrc",
        "/.docker/config.json",
    ]

    // MARK: Compiled patterns

    private static func re(_ pattern: String) -> NSRegularExpression {
        // swiftlint:disable:next force_try
        try! NSRegularExpression(pattern: pattern, options: [])
    }
    private static let authHeader = re(#"(?i)(authorization:\s*(?:bearer|basic|token)?\s*)[^\s"']+"#)
    private static let secretFlag = re(#"(?i)(--?(?:token|password|passwd|pass|pwd|secret|api[-_]?key|key|access[-_]?key|auth[-_]?token|bearer|credentials?)(?:=|\s+))[^\s"']+"#)
    private static let secretEnv = re(#"(?i)\b([A-Z0-9_]*(?:KEY|TOKEN|SECRET|PASSWORD|PASSWD|PWD|CREDENTIALS?)[A-Z0-9_]*)=("[^"]*"|'[^']*'|\S+)"#)
    private static let urlUserinfo = re(#"(://)[^/\s:@]+:[^/\s@]+@"#)
    private static let knownTokens = re(#"\b(?:(?:sk|pk|rk)[-_][A-Za-z0-9_\-]{16,}|gh[pousr]_[A-Za-z0-9]{20,}|xox[abprs]-[A-Za-z0-9\-]{10,}|AKIA[0-9A-Z]{16}|AIza[0-9A-Za-z_\-]{30,}|eyJ[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]{10,}\.[A-Za-z0-9_\-]*)"#)
    private static let longToken = re(#"(?=[A-Za-z0-9+_\-]*\d)(?=[A-Za-z0-9+_\-]*[A-Za-z])[A-Za-z0-9+_\-]{32,}"#)
    private static let tokenSegment = re(#"^(?=[A-Za-z0-9_\-]*\d)(?=[A-Za-z0-9_\-]*[A-Za-z])[A-Za-z0-9_\-]{32,}$"#)

    /// A path segment that is an id, token or encoded blob rather than a readable name.
    static func isOpaqueSegment(_ s: String) -> Bool {
        matches(tokenSegment, s) || s.contains("=") || s.contains("!")
    }

    // MARK: State

    private let bundles: Set<String>
    private let nameFragments: [String]
    private let domains: [String]
    private let titleRegexes: [NSRegularExpression]
    let watchedRoots: [String]

    init(config: PrivacyConfig = PrivacyConfig()) {
        bundles = Self.defaultBundles.union(config.extraExcludedBundles.map { $0.lowercased() })
        nameFragments = Self.defaultAppNameFragments + config.extraExcludedAppNames.map { $0.lowercased() }
        domains = (Self.defaultDomains + config.extraDomainDenylist).map { $0.lowercased() }
        titleRegexes = (Self.defaultTitlePatterns + config.extraTitlePatterns).compactMap {
            try? NSRegularExpression(pattern: $0, options: [.caseInsensitive])
        }
        watchedRoots = config.watchedRoots.map { ($0 as NSString).expandingTildeInPath }
    }

    static var configURL: URL { Config.supportDir.appendingPathComponent("privacy.json") }

    /// Loads privacy.json, writing a starter file the first time. Owner-only.
    static func load() -> PrivacyFilter {
        let url = configURL
        if let data = try? Data(contentsOf: url), let config = try? JSONDecoder().decode(PrivacyConfig.self, from: data) {
            return PrivacyFilter(config: config)
        }
        let config = PrivacyConfig()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if !FileManager.default.fileExists(atPath: url.path), let data = try? encoder.encode(config) {
            FileManager.default.createFile(atPath: url.path, contents: data, attributes: [.posixPermissions: 0o600])
        }
        return PrivacyFilter(config: config)
    }

    // MARK: Decisions

    /// Should a foreground app / window be recorded at all? Excluded means: store nothing about it.
    func verdict(bundle: String?, appName: String?, title: String?, url: String?) -> Verdict {
        if let b = bundle?.lowercased(), bundles.contains(b) { return .exclude("app") }
        if let n = appName?.lowercased(), nameFragments.contains(where: { n.contains($0) }) { return .exclude("app") }
        if let t = title, matchesTitle(t) { return .exclude("private-window") }
        if let u = url, isExcludedURL(u) { return .exclude("domain") }
        return .allow
    }

    func matchesTitle(_ title: String) -> Bool {
        let range = NSRange(title.startIndex..., in: title)
        return titleRegexes.contains { $0.firstMatch(in: title, range: range) != nil }
    }

    /// Sign-in and account pages that exist under many country domains.
    private static let deniedHostPrefixes = ["accounts.google.", "myaccount.google."]

    func isDeniedDomain(_ host: String) -> Bool {
        let h = host.lowercased()
        if Self.deniedHostPrefixes.contains(where: { h.hasPrefix($0) }) { return true }
        return domains.contains { h == $0 || h.hasSuffix("." + $0) }
    }

    func isExcludedURL(_ raw: String) -> Bool {
        guard let host = Self.host(of: raw) else { return false }
        return isDeniedDomain(host)
    }

    private static func host(of raw: String) -> String? {
        let withScheme = raw.contains("://") ? raw : "https://" + raw
        return URLComponents(string: withScheme)?.host?.lowercased()
    }

    // MARK: Sanitizers (return nil = do not store)

    /// http(s) only, reduced to host[:port]/path. Query, fragment and credentials are dropped,
    /// opaque path segments (reset links, session ids) are blanked.
    func sanitizeURL(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed), let scheme = comps.scheme?.lowercased(),
              scheme == "http" || scheme == "https", let host = comps.host?.lowercased(), !host.isEmpty,
              !isDeniedDomain(host) else { return nil }
        let segments = comps.path.split(separator: "/", omittingEmptySubsequences: true).map { seg -> String in
            let s = String(seg)
            return Self.isOpaqueSegment(s) ? "…" : s
        }
        var out = host
        if let port = comps.port { out += ":\(port)" }
        if !segments.isEmpty { out += "/" + segments.joined(separator: "/") }
        return String(out.prefix(300))
    }

    func sanitizeTitle(_ raw: String) -> String? {
        let t = Self.redactTokens(raw.trimmingCharacters(in: .whitespacesAndNewlines))
        return t.isEmpty ? nil : String(t.prefix(300))
    }

    /// Shell command with secrets masked; nil for commands that must never be stored.
    func sanitizeCommand(_ raw: String) -> String? {
        if raw.first == " " { return nil }  // leading space = "don't record" (HISTCONTROL convention)
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let first = trimmed.split(whereSeparator: { $0 == " " || $0 == "\t" }).first.map(String.init)?.lowercased() ?? ""
        if Self.skippedCommands.contains(first) { return nil }
        var s = trimmed
        s = Self.replace(Self.authHeader, in: s, with: "$1<redacted>")
        s = Self.replace(Self.secretFlag, in: s, with: "$1<redacted>")
        s = Self.replace(Self.secretEnv, in: s, with: "$1=<redacted>")
        s = Self.replace(Self.urlUserinfo, in: s, with: "$1<redacted>@")
        s = Self.redactTokens(s)
        return String(s.prefix(500))
    }

    /// Absolute path with the home folder shortened to ~; nil for credential locations.
    func sanitizePath(_ raw: String) -> String? {
        let lower = raw.lowercased()
        if Self.sensitivePathParts.contains(where: { lower.contains($0) }) { return nil }
        let home = NSHomeDirectory()
        if raw == home { return "~" }
        if raw.hasPrefix(home + "/") { return "~" + raw.dropFirst(home.count) }
        return raw
    }

    // MARK: Regex helpers

    static func redactTokens(_ s: String) -> String {
        replace(longToken, in: replace(knownTokens, in: s, with: "<redacted>"), with: "<redacted>")
    }

    private static func replace(_ regex: NSRegularExpression, in s: String, with template: String) -> String {
        regex.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: template)
    }

    private static func matches(_ regex: NSRegularExpression, _ s: String) -> Bool {
        regex.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
    }
}
