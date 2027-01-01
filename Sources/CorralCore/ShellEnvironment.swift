import Foundation

/// Variables from the user's login shell that an app opened from Finder doesn't get (launchd hands it a
/// minimal PATH and none of the rc files' exports): PATH (to find `claude` and the `node` an npm shim
/// runs), CLAUDE_CONFIG_DIR and XDG_*. Read through `$SHELL -lic`, cached for the next launch, and used
/// only where Corral looks things up itself. Never exported: terminals start login shells of their own.
public enum ShellEnvironment {
    public static let keys = ["PATH", "CLAUDE_CONFIG_DIR", "CODEX_HOME", "XDG_CONFIG_HOME", "XDG_DATA_HOME", "XDG_STATE_HOME", "XDG_CACHE_HOME",
                              "SSH_AUTH_SOCK", "PI_CODING_AGENT_DIR", "PI_CODING_AGENT_SESSION_DIR"]

    /// This process' environment with the login shell's PATH.
    public static var full: [String: String] {
        ProcessInfo.processInfo.environment.merging(["PATH": value("PATH") ?? ""]) { $1.isEmpty ? $0 : $1 }
    }

    private static let lock = NSLock()
    private static var values: [String: String] = [:]

    /// What the login shell reported (set once at launch by `ManagerEnvironment.app()`).
    public static var shell: [String: String] {
        get { lock.lock(); defer { lock.unlock() }; return values }
        set { lock.lock(); values = newValue; lock.unlock() }
    }

    /// The value Corral uses for `key`: its own environment's, else the shell's. PATH is the shell's
    /// (an app's own PATH is launchd's /usr/bin:/bin:/usr/sbin:/sbin), and so is SSH_AUTH_SOCK (rc files
    /// point it at 1Password's or Secretive's agent; the app has launchd's).
    public static func value(_ key: String, process: [String: String] = ProcessInfo.processInfo.environment,
                             shell: [String: String] = ShellEnvironment.shell) -> String? {
        if key == "PATH" { return nonEmpty(shell[key]) ?? nonEmpty(process[key]) }
        // The cache is from the last launch: launchd's socket changes with every boot.
        if key == "SSH_AUTH_SOCK", let s = nonEmpty(shell[key]), isSocket(s) { return s }
        return nonEmpty(process[key]) ?? nonEmpty(shell[key])
    }

    private static func isSocket(_ path: String) -> Bool {
        var st = stat()
        return stat(path, &st) == 0 && st.st_mode & S_IFMT == S_IFSOCK
    }

    /// Environment for a CLI Corral runs (`claude agents`): its own, with the shell's PATH and variables,
    /// and `first` (the CLI's own folder: `node` usually sits next to an npm shim) leading PATH.
    public static func childEnvironment(first: String? = nil, process: [String: String] = ProcessInfo.processInfo.environment,
                                        shell: [String: String] = ShellEnvironment.shell) -> [String: String] {
        var env = process
        for key in keys { if let v = value(key, process: process, shell: shell) { env[key] = v } }
        if let first, !first.isEmpty {
            env["PATH"] = ([first] + (env["PATH"] ?? "").split(separator: ":").map(String.init).filter { $0 != first })
                .joined(separator: ":")
        }
        return env
    }

    /// The values for this launch: the cache, refreshed in the background for the next one. Without a
    /// cache (first launch) a probe, waited for at most `wait`; a slower shell still finishes in the
    /// background and fills the cache for next time (empty when it failed: later launches then never
    /// wait, and the background refresh keeps trying).
    public static func resolve(shell path: String, cache: URL, wait: TimeInterval = 3, cap: TimeInterval = 10,
                               environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String] {
        if let cached = load(cache) {
            DispatchQueue.global(qos: .utility).async {
                if let fresh = probe(shell: path, timeout: cap, environment: environment), fresh != cached { save(fresh, to: cache) }
            }
            return cached
        }
        let done = DispatchSemaphore(value: 0)
        let box = Box()
        DispatchQueue.global(qos: .userInitiated).async {
            let fresh = probe(shell: path, timeout: cap, environment: environment)
            save(fresh ?? [:], to: cache)
            box.set(fresh)
            done.signal()
        }
        guard done.wait(timeout: .now() + wait) == .success else { return [:] }
        return box.get() ?? [:]
    }

    private final class Box {
        private let lock = NSLock()
        private var value: [String: String]?
        func set(_ v: [String: String]?) { lock.lock(); value = v; lock.unlock() }
        func get() -> [String: String]? { lock.lock(); defer { lock.unlock() }; return value }
    }

    /// Runs `shell` as an interactive login shell and returns `keys` from its environment, or nil
    /// (unknown shell, error, or slower than `timeout`). In a session of its own (no controlling
    /// terminal: an interactive zsh started from a terminal would stop on SIGTTOU), with none of
    /// Corral's open files and a clean signal mask (daemons an rc file starts live on), output on
    /// /dev/null; its process group is killed once it is done or out of time.
    public static func probe(shell: String, timeout: TimeInterval,
                             environment: [String: String] = ProcessInfo.processInfo.environment) -> [String: String]? {
        report(shell: shell, timeout: timeout, environment: environment).map(parse)
    }

    /// What the shell wrote: `keys` only, as NUL-separated `KEY=value`. Into an open file as its stdin: a pipe
    /// would stay open with a daemon, rc files print to stdout, and umask and noclobber don't matter.
    static func report(shell: String, timeout: TimeInterval, environment: [String: String]) -> Data? {
        guard ["zsh", "bash", "sh", "ksh", "dash", "fish"].contains(URL(fileURLWithPath: shell).lastPathComponent),
              let fd = privateFile() else { return nil }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var env = environment
        env["TERM"] = "dumb"
        // A plain `sh` writes them, so every login shell (fish too) gets the same line: no single quotes or double backslashes in it.
        let write = keys.map { "if [ -n \"${\($0)+x}\" ]; then printf \"\($0)=%s\\0\" \"$\($0)\" || exit 1; fi;" }.joined(separator: " ")
        guard let pid = spawn(shell, ["-l", "-i", "-c", "/bin/sh -c '\(write)' >&0"], env, stdin: fd),
              wait(pid, timeout: timeout) == 0, (try? file.seek(toOffset: 0)) != nil,
              let data = try? file.readToEnd(), !data.isEmpty else { return nil }
        return data
    }

    /// An open file only the user can read, without a name: nothing stays behind however this process ends.
    static func privateFile(in folder: URL = FileManager.default.temporaryDirectory) -> Int32? {
        let path = folder.appendingPathComponent("corral-\(UUID().uuidString)").path
        let fd = open(path, O_RDWR | O_CREAT | O_EXCL | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return nil }
        unlink(path)
        return fd
    }

    /// In a new session (an interactive zsh with a controlling tty stops on SIGTTOU), output on /dev/null.
    private static func spawn(_ path: String, _ args: [String], _ env: [String: String], stdin: Int32) -> pid_t? {
        try? Spawn.run(path, args, env: env, stdio: (.fd(stdin), .null, .null), newSession: true)
    }

    /// The exit status, or nil when out of time (or killed by a signal). The shell leads its own process
    /// group: whatever its rc files left running in it goes too, while the exited shell isn't reaped
    /// yet (so its group id can't belong to anyone else).
    private static func wait(_ pid: pid_t, timeout: TimeInterval) -> Int32? {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        var exited = false
        while !exited {
            var info = siginfo_t()
            let r = waitid(P_PID, id_t(pid), &info, WEXITED | WNOHANG | WNOWAIT)
            if r == 0, Sys.pid(info) == pid {
                exited = true
            } else if (r == -1 && errno != EINTR) || ProcessInfo.processInfo.systemUptime >= deadline {
                break
            } else {
                usleep(10_000)
            }
        }
        kill(-pid, SIGKILL)
        var status: Int32 = 0
        while waitpid(pid, &status, 0) == -1, errno == EINTR {}
        // WIFEXITED / WEXITSTATUS.
        return exited && status & 0x7F == 0 ? (status >> 8) & 0xFF : nil
    }

    /// NUL-separated `KEY=value`, only `keys` kept.
    public static func parse(_ data: Data) -> [String: String] {
        var out: [String: String] = [:]
        for entry in data.split(separator: 0) {
            guard let s = String(data: Data(entry), encoding: .utf8), let eq = s.firstIndex(of: "=") else { continue }
            let key = String(s[..<eq])
            if keys.contains(key) { out[key] = String(s[s.index(after: eq)...]) }
        }
        return out
    }

    private struct Cache: Codable {
        let keys: [String]
        let values: [String: String]
    }

    static func load(_ url: URL) -> [String: String]? {
        guard let data = try? Data(contentsOf: url),
              let cache = try? JSONDecoder().decode(Cache.self, from: data), cache.keys == keys else { return nil }
        return cache.values
    }

    static func save(_ values: [String: String], to url: URL) {
        try? FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(Cache(keys: keys, values: values)).write(to: url, options: .atomic)
    }

    private static func nonEmpty(_ s: String?) -> String? {
        guard let s, !s.isEmpty else { return nil }
        return s
    }
}
