import Foundation

/// Executable path and argv of a process, used to tell which agent runs in a terminal.
public enum ProcessInspector {
    #if os(Linux)
    public static func executablePath(pid: pid_t) -> String? {
        guard let exe = try? FileManager.default.destinationOfSymbolicLink(atPath: "/proc/\(pid)/exe") else { return nil }
        // Under an emulator (Rosetta, qemu-user) exe is the emulator: the program is its argv[0].
        if Self.isEmulator(exe), let program = arguments(pid: pid).first, !program.isEmpty { return program }
        return exe
    }

    static func isEmulator(_ path: String) -> Bool {
        let leaf = (path as NSString).lastPathComponent
        return leaf == "rosetta" || leaf.hasPrefix("qemu-")
    }

    public static func arguments(pid: pid_t) -> [String] {
        guard let data = FileManager.default.contents(atPath: "/proc/\(pid)/cmdline") else { return [] }
        var parts = data.split(separator: 0, omittingEmptySubsequences: false)
        // NUL-terminated unless the process rewrote its title.
        if parts.last?.isEmpty == true { parts.removeLast() }
        return parts.map { String(decoding: $0, as: UTF8.self) }
    }

    /// Direct children of `pid` (from each thread's `children` list).
    public static func children(of pid: pid_t) -> [pid_t] {
        guard pid > 0, let tasks = try? FileManager.default.contentsOfDirectory(atPath: "/proc/\(pid)/task") else { return [] }
        return tasks.flatMap { tid in
            (try? String(contentsOfFile: "/proc/\(pid)/task/\(tid)/children", encoding: .utf8))?
                .split(separator: " ").compactMap { pid_t($0.trimmingCharacters(in: .whitespacesAndNewlines)) } ?? []
        }
    }

    public static func parent(of pid: pid_t) -> pid_t? { origin(pid)?.parent }

    private static func origin(_ pid: pid_t) -> (parent: pid_t, terminal: Int?)? {
        guard pid > 0, let stat = try? String(contentsOfFile: "/proc/\(pid)/stat", encoding: .utf8),
              let close = stat.lastIndex(of: ")") else { return nil }
        // After "pid (comm)": state, parent, group, session, terminal (0: none).
        let fields = stat[stat.index(after: close)...].split(separator: " ")
        guard fields.count > 4, let parent = pid_t(fields[1]) else { return nil }
        return (parent, Int(fields[4]).flatMap { $0 == 0 ? nil : $0 })
    }
    #else
    public static func parent(of pid: pid_t) -> pid_t? {
        guard pid > 0 else { return nil }
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return pid_t(info.pbi_ppid)
    }

    /// Also of another user's process (`login` above a terminal's shell), which `proc_pidinfo` refuses.
    private static func origin(_ pid: pid_t) -> (parent: pid_t, terminal: Int?)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard pid > 0, sysctl(&mib, 4, &info, &size, nil, 0) == 0, size > 0 else { return nil }
        let terminal = info.kp_eproc.e_tdev
        return (info.kp_eproc.e_ppid, terminal == -1 ? nil : Int(terminal))
    }

    public static func executablePath(pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(cString: buf)
    }

    public static func arguments(pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return [] }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = MemoryLayout<Int32>.size
        // Skip the executable path and the NUL padding after it.
        while i < size, buf[i] != 0 { i += 1 }
        while i < size, buf[i] == 0 { i += 1 }
        var args: [String] = []
        while args.count < argc, i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            args.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return args
    }

    /// Direct children of `pid`.
    public static func children(of pid: pid_t) -> [pid_t] {
        guard pid > 0 else { return [] }
        var buf = [pid_t](repeating: 0, count: 256)
        let bytes = proc_listpids(UInt32(PROC_PPID_ONLY), UInt32(pid), &buf, Int32(buf.count * MemoryLayout<pid_t>.size))
        guard bytes > 0 else { return [] }
        return buf.prefix(Int(bytes) / MemoryLayout<pid_t>.size).filter { $0 > 0 }
    }
    #endif

    /// `pid` is `ancestor` or runs under it (at most `depth` levels down).
    public static func descends(_ pid: pid_t, from ancestor: pid_t, depth: Int = 32) -> Bool {
        var p = pid
        for _ in 0...depth {
            if p == ancestor { return true }
            guard let up = parent(of: p), up > 1, up != p else { return false }
            p = up
        }
        return false
    }

    /// The terminal that controls `pid` (its device number); nil: none.
    public static func terminal(of pid: pid_t) -> Int? { origin(pid)?.terminal }

    /// The terminals of `pid` and of what it runs under, nearest first. One that left its terminal (`setsid`) is
    /// still found through its parents; one whose parents are gone isn't.
    public static func terminals(above pid: pid_t) -> [Int] {
        var found: [Int] = [], p = pid
        for _ in 0..<256 {
            guard p > 1, let o = origin(p) else { break }
            if let t = o.terminal, found.last != t { found.append(t) }
            p = o.parent
        }
        return found
    }

    /// Commands Claude Code still runs in the background under the agent process `pid`: its Bash tool's
    /// shells, started from Claude's shell snapshot. Foreground tool calls end before the turn does, so
    /// any left when a turn ends run in the background (and Claude goes on once they finish).
    public static func claudeBackgroundShells(agent pid: pid_t) -> [pid_t] {
        children(of: pid).filter { child in arguments(pid: child).contains { $0.contains("/shell-snapshots/snapshot-") } }
    }

    public static func agent(pid: pid_t) -> AgentKind? {
        guard pid > 0, let path = executablePath(pid: pid) else { return nil }
        return AgentDetector.detect(path: path, args: arguments(pid: pid))
    }
}
