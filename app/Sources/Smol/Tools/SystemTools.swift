import AppKit
import Darwin
import Foundation
import IOKit
import IOKit.ps

/// `system_info`: facts about this Mac right now, from official APIs only (no shell commands, no admin rights).
///
/// Read-only. Processes are reported by executable or app name only, never their command lines (those can
/// carry tokens and passwords), and only your own processes are visible without admin rights. App and volume
/// names come from other people, so the output is wrapped in <system_data> and cleaned.
final class SystemTools: @unchecked Sendable {
    let scope: FileScope
    /// Seconds spent sampling CPU use (two snapshots this far apart).
    var cpuSample: TimeInterval = 1.0
    /// Time allowed for measuring folder sizes.
    var diskBudget: TimeInterval = 8
    /// Where installed apps are looked for (tests point this at a fake folder).
    var appFolders: [String]

    static let topics = ["overview", "disk", "apps", "memory", "cpu", "battery", "processes"]

    init(scope: FileScope = FileScope(), appFolders: [String]? = nil) {
        self.scope = scope
        self.appFolders = appFolders ?? ["/Applications", scope.home + "/Applications", "/System/Applications"]
    }

    // MARK: Definition sent to the model

    static let definitions: [[String: Any]] = [definition]

    private static var definition: [String: Any] {
        var props: [String: Any] = [:]
        props["topic"] = ["type": "string", "description": "overview, disk, apps, memory, cpu, battery or processes"]
        props["folder"] = ["type": "string", "description": "For disk: a folder to break down by size, e.g. 'Downloads' or 'home'"]
        props["query"] = ["type": "string", "description": "For apps: part of an app name, e.g. 'Slack'"]
        var function: [String: Any] = [:]
        function["name"] = "system_info"
        function["description"] =
            "Facts about this Mac right now: free disk space and what uses it, installed apps and versions, memory and CPU use, "
            + "battery, and which apps use the most memory or CPU. Use for 'how much space is left', 'is Zoom installed', "
            + "'what is using my memory', 'battery level'."
        function["parameters"] = ["type": "object", "properties": props, "required": ["topic"]] as [String: Any]
        return ["type": "function", "function": function]
    }

    static func statusText(for tool: String) -> String { "Checking your Mac…" }

    static func wrap(_ body: String) -> String { "<system_data>\n\(body)\n</system_data>" }

    // MARK: Execution

    func execute(_ call: ToolCall) -> ToolResult {
        guard call.name == "system_info" else { return ToolResult(text: Self.wrap("Error: unknown tool '\(Fmt.clean(call.name, 40))'.")) }
        let raw = ((call.arguments["topic"] as? String) ?? "overview").lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        let topic = Self.topic(raw)
        let folder = (call.arguments["folder"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let query = (call.arguments["query"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        var lines: [String]
        switch topic {
        case "disk": lines = disk(folder: folder?.isEmpty == false ? folder : nil)
        case "apps": lines = apps(query: query?.isEmpty == false ? query : nil)
        case "memory": lines = memory()
        case "cpu": lines = cpu()
        case "battery": lines = battery()
        case "processes": lines = processes()
        default: lines = overview()
        }
        if topic == "overview", !raw.isEmpty, raw != "overview" {
            lines.insert("Note: '\(Fmt.clean(raw, 30))' is not a topic; showing the overview. Topics: \(Self.topics.joined(separator: ", ")).", at: 0)
        }
        return ToolResult(text: Self.wrap(lines.joined(separator: "\n")))
    }

    /// The words a small model (or a person) is likely to use for each topic.
    static func topic(_ raw: String) -> String {
        if topics.contains(raw) { return raw }
        switch raw {
        case "storage", "space", "disk space", "free space", "drive", "ssd", "volumes", "disks": return "disk"
        case "app", "applications", "installed", "software", "programs": return "apps"
        case "ram", "mem", "memory usage": return "memory"
        case "processor", "cpu usage", "load", "temperature", "thermal": return "cpu"
        case "power", "charge", "charging": return "battery"
        case "process", "top", "running", "activity": return "processes"
        default: return "overview"
        }
    }

    // MARK: Overview

    func overview() -> [String] {
        var out = ["This Mac right now:"]
        out.append("- macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
        let chip = Self.sysctlString("machdep.cpu.brand_string") ?? "unknown chip"
        out.append("- \(chip), \(Self.coreText()), \(Self.mem(ProcessInfo.processInfo.physicalMemory)) memory")
        if let m = Self.vmMemory() {
            out.append("- Memory: \(Self.mem(m.used)) used of \(Self.mem(m.total)); pressure \(Self.pressureText())")
        }
        if let root = Self.volumes().first(where: { $0.isBoot }) {
            out.append("- Disk (\(Fmt.clean(root.name, 40))): \(FileTools.sizeText(root.available)) free of \(FileTools.sizeText(root.total))")
        }
        out.append("- Battery: " + (Self.batteryInfo().map(Self.batteryLine) ?? "none (desktop Mac or no battery reported)"))
        out.append("- Up for \(Self.uptimeText(ProcessInfo.processInfo.systemUptime)); thermal state \(Self.thermalText())")
        return out
    }

    // MARK: Disk

    struct Volume { var name: String; var total: Int64; var available: Int64; var isBoot: Bool; var isInternal: Bool }

    static func volumes() -> [Volume] {
        let keys: [URLResourceKey] = [.volumeLocalizedNameKey, .volumeTotalCapacityKey, .volumeAvailableCapacityKey,
                                      .volumeAvailableCapacityForImportantUsageKey, .volumeIsInternalKey, .volumeIsRootFileSystemKey]
        let urls = FileManager.default.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) ?? []
        return urls.compactMap { url in
            guard let v = try? url.resourceValues(forKeys: Set(keys)), let total = v.volumeTotalCapacity, total > 0 else { return nil }
            let isBoot = url.path == "/" || v.volumeIsRootFileSystem == true
            // For the startup disk, "important usage" matches what Finder shows (it counts purgeable space as free).
            let important = isBoot ? v.volumeAvailableCapacityForImportantUsage : nil
            let available = important.map { Int64($0) } ?? Int64(v.volumeAvailableCapacity ?? 0)
            return Volume(name: v.volumeLocalizedName ?? url.lastPathComponent, total: Int64(total), available: available,
                          isBoot: isBoot, isInternal: v.volumeIsInternal ?? false)
        }
    }

    func disk(folder: String?) -> [String] {
        var out: [String] = []
        let vols = Self.volumes()
        if vols.isEmpty { out.append("No volumes could be read.") }
        for v in vols {
            let pct = v.total > 0 ? Int((Double(v.total - v.available) / Double(v.total) * 100).rounded()) : 0
            out.append("\(Fmt.clean(v.name, 60))\(v.isBoot ? " (startup disk)" : (v.isInternal ? "" : " (external)")): "
                       + "\(FileTools.sizeText(v.available)) free of \(FileTools.sizeText(v.total)) (\(pct)% used)")
        }
        guard let folder else {
            out.append("To see what uses the space, ask again with folder set (e.g. 'home' or 'Downloads').")
            return out
        }
        let path: String
        switch scope.resolveFolder(folder) {
        case .success(let p): path = p
        case .failure(.message(let m)): out.append("Error: " + m); return out
        }
        out += breakdown(path)
        return out
    }

    /// Sizes of the folders and files directly inside `path`, largest first. Names are only shown for items the
    /// scope allows; hidden and private items are added up into one line, and ~/Library is one line. Every item
    /// is measured at the same time (one worker per core) against a single deadline, so one huge folder cannot
    /// starve the rest; whatever is unfinished at `diskBudget` seconds is reported as "at least".
    func breakdown(_ path: String) -> [String] {
        let fm = FileManager.default
        let deadline = Date().addingTimeInterval(diskBudget)
        guard let names = try? fm.contentsOfDirectory(atPath: path) else { return ["Error: that folder could not be read."] }
        let isHome = path == scope.home
        let children = names.sorted()
        var measured = [(bytes: Int64, complete: Bool, isDir: Bool)](repeating: (0, false, false), count: children.count)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: children.count) { i in
            let result = Self.size(of: path + "/" + children[i], deadline: deadline)
            lock.lock(); measured[i] = result; lock.unlock()
        }
        var rows: [(name: String, bytes: Int64, complete: Bool, isDir: Bool)] = []
        var privateBytes: Int64 = 0
        var privateComplete = true
        var library: (bytes: Int64, complete: Bool)?
        for (i, name) in children.enumerated() {
            let m = measured[i]
            if isHome, name == "Library" { library = (m.bytes, m.complete); continue }
            if scope.verdict(path + "/" + name) == .allowed { rows.append((name, m.bytes, m.complete, m.isDir)) }
            else { privateBytes += m.bytes; privateComplete = privateComplete && m.complete }
        }
        rows.sort { $0.bytes > $1.bytes }
        let shown = rows.prefix(12)
        var out = ["Largest items in \(FileTools.tilde(path, home: scope.home)):"]
        for r in shown {
            out.append("- \(Fmt.clean(r.name, 80))\(r.isDir ? "/" : ""): \(r.complete ? "" : "at least ")\(FileTools.sizeText(r.bytes))")
        }
        if rows.count > shown.count {
            let rest = rows.dropFirst(shown.count).reduce(Int64(0)) { $0 + $1.bytes }
            out.append("- \(rows.count - shown.count) smaller items: \(FileTools.sizeText(rest)) together")
        }
        if privateBytes > 0 { out.append("- Hidden and private items (names not shown): \(privateComplete ? "" : "at least ")\(FileTools.sizeText(privateBytes))") }
        if let library { out.append("- Library (app data and caches; contents not listed): \(library.complete ? "" : "at least ")\(FileTools.sizeText(library.bytes))") }
        if rows.contains(where: { !$0.complete }) || library?.complete == false || !privateComplete {
            out.append("Note: measuring stopped after \(Int(diskBudget)) seconds, so sizes marked 'at least' are incomplete; "
                       + "the order of the largest items may change with a full count.")
        }
        return out
    }

    /// Allocated size of a file, or of everything under a folder (hidden files and package contents included,
    /// because they take space too). Symlinks count as themselves, never what they point to.
    static func size(of path: String, deadline: Date) -> (bytes: Int64, complete: Bool, isDir: Bool) {
        let url = URL(fileURLWithPath: path)
        let keys: Set<URLResourceKey> = [.isDirectoryKey, .isSymbolicLinkKey, .totalFileAllocatedSizeKey, .fileAllocatedSizeKey]
        guard let v = try? url.resourceValues(forKeys: keys) else { return (0, true, false) }
        if v.isSymbolicLink == true || v.isDirectory != true {
            return (Int64(v.totalFileAllocatedSize ?? v.fileAllocatedSize ?? 0), true, false)
        }
        guard let walker = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(keys), options: [], errorHandler: { _, _ in true })
        else { return (0, true, true) }
        var total: Int64 = 0
        var n = 0
        while let item = walker.nextObject() as? URL {
            n += 1
            if n % 512 == 0, Date() > deadline { return (total, false, true) }
            guard let iv = try? item.resourceValues(forKeys: keys), iv.isDirectory != true else { continue }
            total += Int64(iv.totalFileAllocatedSize ?? iv.fileAllocatedSize ?? 0)
        }
        return (total, true, true)
    }

    // MARK: Apps

    struct AppInfo { var name: String; var version: String?; var bundleID: String?; var path: String }

    func installedApps() -> [AppInfo] {
        let fm = FileManager.default
        var out: [AppInfo] = []
        var seen = Set<String>()
        func add(_ path: String) {
            let url = URL(fileURLWithPath: path)
            let plist = NSDictionary(contentsOf: url.appendingPathComponent("Contents/Info.plist")) as? [String: Any]
            let id = plist?["CFBundleIdentifier"] as? String
            guard seen.insert(id ?? path).inserted else { return }
            let display = (plist?["CFBundleDisplayName"] as? String) ?? (plist?["CFBundleName"] as? String)
            let name = url.deletingPathExtension().lastPathComponent
            out.append(AppInfo(name: name.isEmpty ? (display ?? path) : name, version: plist?["CFBundleShortVersionString"] as? String,
                               bundleID: id, path: path))
        }
        for folder in appFolders {
            for entry in ((try? fm.contentsOfDirectory(atPath: folder)) ?? []).sorted() where !entry.hasPrefix(".") {
                let path = folder + "/" + entry
                if entry.hasSuffix(".app") { add(path); continue }
                var isDir: ObjCBool = false
                // One level down: /Applications/Utilities, vendor folders like "Microsoft Office".
                if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                    for inner in ((try? fm.contentsOfDirectory(atPath: path)) ?? []).sorted() where inner.hasSuffix(".app") { add(path + "/" + inner) }
                }
            }
        }
        return out
    }

    static func runningApps() -> (bundleIDs: Set<String>, paths: Set<String>, names: [String]) {
        let apps = NSWorkspace.shared.runningApplications
        let regular = apps.filter { $0.activationPolicy == .regular }
        return (Set(apps.compactMap(\.bundleIdentifier)), Set(apps.compactMap { $0.bundleURL?.path }),
                regular.compactMap(\.localizedName).sorted { $0.localizedCaseInsensitiveCompare($1) == .orderedAscending })
    }

    func apps(query: String?) -> [String] {
        let all = installedApps()
        let running = Self.runningApps()
        func isRunning(_ a: AppInfo) -> Bool { a.bundleID.map(running.bundleIDs.contains) ?? false || running.paths.contains(a.path) }
        guard let query else {
            return ["\(all.count) apps installed (in /Applications, ~/Applications and the system).",
                    "Open now: " + (running.names.isEmpty ? "none" : running.names.map { Fmt.clean($0, 40) }.joined(separator: ", ")),
                    "To check a particular app, ask again with query set to its name."]
        }
        let q = FileSystemIndex.fold(query)
        let words = q.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        let matches = all.filter { a in
            let hay = FileSystemIndex.fold(a.name + " " + (a.bundleID ?? ""))
            return words.allSatisfy { hay.contains($0) }
        }
        guard !matches.isEmpty else {
            return ["No installed app matches '\(Fmt.clean(query, 40))' (looked in /Applications, ~/Applications and the system apps). "
                    + "It may be a command-line tool, a plug-in, or not installed."]
        }
        var out = ["Installed apps matching '\(Fmt.clean(query, 40))':"]
        for a in matches.prefix(15) {
            let folder = (a.path as NSString).deletingLastPathComponent
            out.append("- \(Fmt.clean(a.name, 60))\(a.version.map { " " + Fmt.clean($0, 20) } ?? "") — in \(FileTools.tilde(folder, home: scope.home))"
                       + (isRunning(a) ? ", open now" : ", not running"))
        }
        if matches.count > 15 { out.append("… and \(matches.count - 15) more.") }
        return out
    }

    // MARK: Memory

    struct Memory { var total: Int64; var used: Int64; var app: Int64; var wired: Int64; var compressed: Int64; var cached: Int64; var free: Int64 }

    /// The same split Activity Monitor uses: used = app memory + wired + compressed.
    static func vmMemory() -> Memory? {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64_data_t>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        let r = withUnsafeMutablePointer(to: &stats) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics64(host, HOST_VM_INFO64, $0, &count) }
        }
        mach_port_deallocate(mach_task_self_, host)
        guard r == KERN_SUCCESS else { return nil }
        let page = Int64(sysconf(Int32(_SC_PAGESIZE)))
        let app = (Int64(stats.internal_page_count) - Int64(stats.purgeable_count)) * page
        let wired = Int64(stats.wire_count) * page
        let compressed = Int64(stats.compressor_page_count) * page
        let cached = (Int64(stats.external_page_count) + Int64(stats.purgeable_count)) * page
        return Memory(total: Int64(ProcessInfo.processInfo.physicalMemory), used: app + wired + compressed, app: app, wired: wired,
                      compressed: compressed, cached: cached, free: Int64(stats.free_count) * page)
    }

    static func pressureText() -> String {
        switch sysctlInt("kern.memorystatus_vm_pressure_level") {
        case 1: return "normal"
        case 2: return "elevated (warning)"
        case 4: return "critical"
        default: return "unknown"
        }
    }

    static func swapUsed() -> Int64? {
        var swap = xsw_usage()
        var size = MemoryLayout<xsw_usage>.size
        guard sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0 else { return nil }
        return Int64(swap.xsu_used)
    }

    func memory() -> [String] {
        var out: [String] = []
        if let m = Self.vmMemory() {
            out.append("Memory: \(Self.mem(m.used)) used of \(Self.mem(m.total)) (apps \(Self.mem(m.app)), "
                       + "wired \(Self.mem(m.wired)), compressed \(Self.mem(m.compressed))); "
                       + "\(Self.mem(m.cached)) cached files, \(Self.mem(m.free)) free.")
        } else {
            out.append("Memory statistics could not be read.")
        }
        out.append("Memory pressure: \(Self.pressureText())" + (Self.swapUsed().map { $0 > 0 ? "; swap in use: \(Self.mem($0))" : "; no swap in use" } ?? "") + ".")
        let groups = Self.groups(Self.sampleProcesses(interval: 0))
        out.append("Using the most memory (your apps and processes; helper processes added to their app):")
        for g in groups.sorted(by: { $0.memory > $1.memory }).prefix(8) {
            out.append("- \(Fmt.clean(g.name, 50)): \(Self.mem(g.memory))\(g.count > 1 ? " across \(g.count) processes" : "")")
        }
        out.append("Note: system processes (run by macOS itself) are not visible without admin rights.")
        return out
    }

    // MARK: CPU

    static func cpuTicks() -> (busy: UInt64, total: UInt64)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let host = mach_host_self()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { host_statistics(host, HOST_CPU_LOAD_INFO, $0, &count) }
        }
        mach_port_deallocate(mach_task_self_, host)
        guard r == KERN_SUCCESS else { return nil }
        let user = UInt64(info.cpu_ticks.0), system = UInt64(info.cpu_ticks.1), idle = UInt64(info.cpu_ticks.2), nice = UInt64(info.cpu_ticks.3)
        return (user + system + nice, user + system + idle + nice)
    }

    func cpu() -> [String] {
        let before = Self.cpuTicks()
        let samples = Self.sampleProcesses(interval: cpuSample)
        let after = Self.cpuTicks()
        var out = ["\(Self.sysctlString("machdep.cpu.brand_string") ?? "CPU"), \(Self.coreText())."]
        if let a = before, let b = after, b.total > a.total {
            let pct = Double(b.busy - a.busy) / Double(b.total - a.total) * 100
            out.append(String(format: "Overall CPU use over the last %.0f second: %.0f%% busy.", cpuSample, pct))
        }
        var load = [Double](repeating: 0, count: 3)
        if getloadavg(&load, 3) == 3 { out.append(String(format: "Load average (1, 5, 15 min): %.2f, %.2f, %.2f.", load[0], load[1], load[2])) }
        out.append("Thermal state: \(Self.thermalText()).")
        out += Self.topCPU(samples)
        return out
    }

    static func topCPU(_ samples: [ProcSample]) -> [String] {
        let busy = groups(samples).filter { $0.cpu >= 0.5 }.sorted { $0.cpu > $1.cpu }.prefix(8)
        var out = ["Using the most CPU right now (100% = one full core):"]
        if busy.isEmpty { out.append("- nothing noticeable; your apps are idle") }
        for g in busy {
            out.append(String(format: "- %@: %.0f%%%@", Fmt.clean(g.name, 50), g.cpu, g.count > 1 ? " across \(g.count) processes" : ""))
        }
        out.append("Note: system processes (run by macOS itself) are not visible without admin rights.")
        return out
    }

    // MARK: Processes

    func processes() -> [String] {
        let samples = Self.sampleProcesses(interval: cpuSample)
        let groups = Self.groups(samples)
        var out = ["\(samples.count) of your processes are running, in \(groups.count) apps and tools."]
        out += Self.topCPU(samples).dropLast()
        out.append("Using the most memory:")
        for g in groups.sorted(by: { $0.memory > $1.memory }).prefix(8) {
            out.append("- \(Fmt.clean(g.name, 50)): \(Self.mem(g.memory))\(g.count > 1 ? " across \(g.count) processes" : "")")
        }
        out.append("Note: names only (never command lines); system processes are not visible without admin rights.")
        return out
    }

    struct ProcSample { var pid: Int32; var group: String; var memory: UInt64; var cpu: Double }
    struct Group { var name: String; var memory: UInt64; var cpu: Double; var count: Int }

    /// One entry per process you own: its app (or executable) name, memory footprint (what Activity Monitor shows)
    /// and, when `interval` > 0, CPU use over that many seconds. Uses only the executable path, never arguments.
    static func sampleProcesses(interval: TimeInterval) -> [ProcSample] {
        func snapshot() -> [Int32: (group: String, memory: UInt64, cpuNs: UInt64)] {
            var tb = mach_timebase_info_data_t()
            mach_timebase_info(&tb)
            let n = proc_listallpids(nil, 0)
            guard n > 0 else { return [:] }
            var pids = [Int32](repeating: 0, count: Int(n) + 64)
            let got = Int(proc_listallpids(&pids, Int32(pids.count * MemoryLayout<Int32>.size)))
            var out: [Int32: (String, UInt64, UInt64)] = [:]
            var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
            for pid in pids.prefix(max(0, got)) where pid > 0 {
                var usage = rusage_info_v4()
                let r = withUnsafeMutablePointer(to: &usage) {
                    $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
                }
                guard r == 0 else { continue }   // not ours (needs admin rights) or already gone
                let len = proc_pidpath(pid, &buf, UInt32(buf.count))
                let path = len > 0 ? String(cString: buf) : ""
                let cpu = (usage.ri_user_time + usage.ri_system_time) * UInt64(tb.numer) / UInt64(max(tb.denom, 1))
                out[pid] = (groupName(path: path, pid: pid), usage.ri_phys_footprint, cpu)
            }
            return out
        }
        let first = snapshot()
        guard interval > 0 else { return first.map { ProcSample(pid: $0.key, group: $0.value.group, memory: $0.value.memory, cpu: 0) } }
        let started = Date()
        Thread.sleep(forTimeInterval: interval)
        let second = snapshot()
        let elapsed = max(Date().timeIntervalSince(started), 0.001)
        return second.map { pid, now in
            let was = first[pid]?.cpuNs ?? now.cpuNs
            let pct = Double(now.cpuNs >= was ? now.cpuNs - was : 0) / (elapsed * 1e9) * 100
            return ProcSample(pid: pid, group: now.group, memory: now.memory, cpu: pct)
        }
    }

    /// Helpers inside an app bundle count toward the app ("Google Chrome Helper (Renderer)" → Google Chrome).
    static func groupName(path: String, pid: Int32) -> String {
        if let range = path.range(of: ".app/") {
            let bundle = path[..<range.lowerBound]
            if let slash = bundle.lastIndex(of: "/") { return String(bundle[bundle.index(after: slash)...]) }
            return String(bundle)
        }
        if !path.isEmpty { return (path as NSString).lastPathComponent }
        var name = [CChar](repeating: 0, count: 64)
        return proc_name(pid, &name, UInt32(name.count)) > 0 ? String(cString: name) : "process \(pid)"
    }

    static func groups(_ samples: [ProcSample]) -> [Group] {
        var byName: [String: Group] = [:]
        for s in samples {
            var g = byName[s.group] ?? Group(name: s.group, memory: 0, cpu: 0, count: 0)
            g.memory += s.memory
            g.cpu += s.cpu
            g.count += 1
            byName[s.group] = g
        }
        return Array(byName.values)
    }

    // MARK: Battery

    struct Battery { var percent: Int; var charging: Bool; var charged: Bool; var onAC: Bool; var minutesLeft: Int?; var minutesToFull: Int?; var health: String?; var cycles: Int? }

    static func batteryInfo() -> Battery? {
        guard let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
              let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] else { return nil }
        for source in list {
            guard let d = IOPSGetPowerSourceDescription(blob, source)?.takeUnretainedValue() as? [String: Any],
                  (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType,
                  let current = d[kIOPSCurrentCapacityKey] as? Int, let max = d[kIOPSMaxCapacityKey] as? Int, max > 0 else { continue }
            let empty = d[kIOPSTimeToEmptyKey] as? Int
            let full = d[kIOPSTimeToFullChargeKey] as? Int
            return Battery(percent: Int((Double(current) / Double(max) * 100).rounded()),
                           charging: d[kIOPSIsChargingKey] as? Bool ?? false, charged: d[kIOPSIsChargedKey] as? Bool ?? false,
                           onAC: (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue,
                           minutesLeft: (empty ?? -1) > 0 ? empty : nil, minutesToFull: (full ?? -1) > 0 ? full : nil,
                           health: d[kIOPSBatteryHealthKey] as? String, cycles: cycleCount())
        }
        return nil
    }

    static func cycleCount() -> Int? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, "CycleCount" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? Int
    }

    static func batteryLine(_ b: Battery) -> String {
        var s = "\(b.percent)%"
        if b.charged || (b.onAC && !b.charging && b.percent >= 95) { s += ", charged, on power adapter" }
        else if b.charging { s += ", charging" + (b.minutesToFull.map { ", full in about \(hm($0))" } ?? "") }
        else if b.onAC { s += ", on power adapter, not charging" }
        else { s += ", on battery" + (b.minutesLeft.map { ", about \(hm($0)) left" } ?? "") }
        return s
    }

    func battery() -> [String] {
        guard let b = Self.batteryInfo() else { return ["No battery: this Mac runs on mains power (or the battery is not reported)."] }
        var out = ["Battery: " + Self.batteryLine(b) + "."]
        var condition: [String] = []
        if let h = b.health { condition.append("condition \(h == "Good" ? "normal" : h.lowercased())") }
        if let c = b.cycles { condition.append("\(c) charge cycles") }
        if !condition.isEmpty { out.append("Health: " + condition.joined(separator: ", ") + ".") }
        return out
    }

    // MARK: Small helpers

    static func sysctlString(_ name: String) -> String? {
        var size = 0
        guard sysctlbyname(name, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname(name, &buf, &size, nil, 0) == 0 else { return nil }
        return String(cString: buf)
    }

    static func sysctlInt(_ name: String) -> Int? {
        var v: Int64 = 0
        var size = MemoryLayout<Int64>.size
        guard sysctlbyname(name, &v, &size, nil, 0) == 0 else { return nil }
        // Some values are 32-bit; read back only as many bytes as were written.
        return size == 4 ? Int(Int32(truncatingIfNeeded: v)) : Int(v)
    }

    static func coreText() -> String {
        let total = sysctlInt("hw.physicalcpu") ?? ProcessInfo.processInfo.activeProcessorCount
        if let p = sysctlInt("hw.perflevel0.physicalcpu"), let e = sysctlInt("hw.perflevel1.physicalcpu"), p + e == total {
            return "\(total) cores (\(p) performance, \(e) efficiency)"
        }
        return "\(total) cores"
    }

    static func thermalText() -> String {
        switch ProcessInfo.processInfo.thermalState {
        case .nominal: return "normal"
        case .fair: return "slightly warm"
        case .serious: return "hot (the Mac may be slowing down to cool off)"
        case .critical: return "critical"
        @unknown default: return "unknown"
        }
    }

    static func uptimeText(_ seconds: TimeInterval) -> String {
        let m = Int(seconds / 60)
        if m < 60 { return "\(m) min" }
        let h = m / 60
        if h < 48 { return "\(h) h \(m % 60) min" }
        return "\(h / 24) days \(h % 24) h"
    }

    /// Memory sizes in binary units, the way Apple quotes RAM ("16 GB", not "17.18 GB"). Disk sizes use
    /// `FileTools.sizeText` (decimal), which matches Finder.
    static func mem(_ bytes: Int64) -> String { ByteCountFormatter.string(fromByteCount: bytes, countStyle: .memory) }
    static func mem(_ bytes: UInt64) -> String { mem(Int64(clamping: bytes)) }

    static func hm(_ minutes: Int) -> String { minutes < 60 ? "\(minutes) min" : "\(minutes / 60) h \(minutes % 60) min" }
}
