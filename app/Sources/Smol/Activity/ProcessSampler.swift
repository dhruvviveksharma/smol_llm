import Darwin
import Foundation

/// What is running in the user's terminal tabs right now, from the kernel process table.
/// Needs no permission: it only looks at the user's own processes, and reads each one's
/// command line (never its environment) and working directory.
struct ForegroundCommand: Equatable {
    var tty: String
    var pid: Int32
    var name: String
    var commandLine: String
    var cwd: String?
}

enum ProcessSampler {
    /// Idle prompts and multiplexers are not "doing something".
    static let shells: Set<String> = [
        "zsh", "bash", "fish", "sh", "dash", "ksh", "tcsh", "csh", "login", "tmux", "screen", "-zsh", "-bash",
    ]

    /// One foreground command per terminal device, excluding idle shells.
    static func foregroundCommands() -> [ForegroundCommand] {
        let uid = getuid()
        var leaderByTTY: [Int32: kinfo_proc] = [:]  // tty device -> best foreground process
        for p in allProcesses() {
            let dev = p.kp_eproc.e_tdev
            guard dev != -1,                                   // has a controlling terminal
                  p.kp_eproc.e_pgid == p.kp_eproc.e_tpgid,     // in the terminal's foreground group
                  p.kp_proc.p_stat != 5,                       // not a zombie
                  p.kp_eproc.e_ucred.cr_uid == uid else { continue }
            if let current = leaderByTTY[dev] {
                // Prefer the group leader (first stage of a pipeline), else the lowest pid.
                let currentIsLeader = current.kp_proc.p_pid == current.kp_eproc.e_pgid
                let candidateIsLeader = p.kp_proc.p_pid == p.kp_eproc.e_pgid
                if currentIsLeader && !candidateIsLeader { continue }
                if currentIsLeader == candidateIsLeader && current.kp_proc.p_pid < p.kp_proc.p_pid { continue }
            }
            leaderByTTY[dev] = p
        }

        var out: [ForegroundCommand] = []
        for (dev, p) in leaderByTTY {
            let pid = p.kp_proc.p_pid
            let args = arguments(pid: pid)
            let comm = commName(p)
            let exe = args.first.map { ($0 as NSString).lastPathComponent } ?? comm
            if shells.contains(exe) || shells.contains(comm) { continue }
            let line = ([exe] + args.dropFirst()).joined(separator: " ")
                .replacingOccurrences(of: NSHomeDirectory(), with: "~")
            let tty = devname(dev, mode_t(S_IFCHR)).map { String(cString: $0) } ?? "tty\(dev)"
            out.append(ForegroundCommand(tty: tty, pid: pid, name: exe, commandLine: line, cwd: cwd(pid: pid)))
        }
        return out.sorted { $0.tty < $1.tty }
    }

    // MARK: kernel queries

    private static func allProcesses() -> [kinfo_proc] {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return [] }
        // Slack: processes can be spawned between the size query and the read.
        let capacity = size / MemoryLayout<kinfo_proc>.stride + 32
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: capacity)
        size = capacity * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &procs, &size, nil, 0) == 0 else { return [] }
        return Array(procs.prefix(size / MemoryLayout<kinfo_proc>.stride))
    }

    private static func commName(_ p: kinfo_proc) -> String {
        var comm = p.kp_proc.p_comm
        return withUnsafePointer(to: &comm) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXCOMLEN) + 1) { String(cString: $0) }
        }
    }

    /// argv of a process (KERN_PROCARGS2). Stops after `argc` strings: the environment that
    /// follows in the same buffer is never read.
    static func arguments(pid: Int32) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 8 else { return [] }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0, size > 8 else { return [] }
        let argc = Int(buffer.withUnsafeBytes { $0.load(as: Int32.self) })
        var i = 4
        while i < size, buffer[i] != 0 { i += 1 }   // executable path
        while i < size, buffer[i] == 0 { i += 1 }   // padding
        var args: [String] = []
        while args.count < min(argc, 64), i < size {
            var j = i
            while j < size, buffer[j] != 0 { j += 1 }
            args.append(String(decoding: buffer[i..<j], as: UTF8.self))
            i = j + 1
        }
        return args
    }

    /// Working directory of a same-user process.
    static func cwd(pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let want = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, want) == want else { return nil }
        return withUnsafePointer(to: &info.pvi_cdir.vip_path) {
            $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
    }
}
