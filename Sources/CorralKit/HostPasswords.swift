import CorralCore
import Darwin
import Foundation
import Security

/// Passwords of hosts that log in with one (`RemoteHost.password`), in the login Keychain under the
/// host's id. Only the running app reads them, for an ssh it started (`AskpassServer`).
enum HostPasswords {
    static let service = "Corral SSH password"

    /// Kept with the address it was typed for (`RemoteHost.binding`): state.json can be edited by anyone
    /// running as the user, the Keychain item only by Corral. Another address needs it typed again.
    static func save(_ password: String, for host: RemoteHost) {
        let query = base(host.id)
        let attrs: [CFString: Any] = [kSecValueData: Data(password.utf8), kSecAttrGeneric: Data(host.binding.utf8)]
        var status = SecItemUpdate(query as CFDictionary, attrs as CFDictionary)
        if status == errSecItemNotFound {
            var add = query.merging(attrs) { a, _ in a }
            add[kSecAttrLabel] = service
            status = SecItemAdd(add as CFDictionary, nil)
        }
        // Not silent: the next login would ask again without saying why.
        if status != errSecSuccess { Diag.log("Corral: couldn't save a server's password in the keychain (\(status))") }
    }

    /// The password, only while `host` still goes where it was saved for.
    static func password(for host: RemoteHost) -> String? {
        var query = base(host.id)
        query[kSecReturnData] = true
        query[kSecReturnAttributes] = true
        query[kSecMatchLimit] = kSecMatchLimitOne
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess, let item = out as? [CFString: Any],
              let data = item[kSecValueData] as? Data, let bound = item[kSecAttrGeneric] as? Data,
              String(decoding: bound, as: UTF8.self) == host.binding else { return nil }
        return String(decoding: data, as: UTF8.self)
    }

    static func remove(_ host: UUID) {
        SecItemDelete(base(host) as CFDictionary)
    }

    private static func base(_ host: UUID) -> [CFString: Any] {
        [kSecClass: kSecClassGenericPassword, kSecAttrService: service, kSecAttrAccount: host.uuidString]
    }

    /// ssh running the app as its askpass: hands the prompt to the running app (`AskpassServer`) and
    /// prints its answer. Reads no Keychain itself: anyone can run this binary with the variable set.
    /// nil when not run as askpass.
    static func askpass(arguments: [String], environment: [String: String]) -> Int32? {
        guard let socket = environment[RemoteHost.askpassSocketVariable] else { return nil }
        guard let fd = UnixSocket.connect(socket) else { return 1 }
        defer { close(fd) }
        var t = timeval(tv_sec: 30, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        let prompt = (arguments.first ?? "").replacingOccurrences(of: "\n", with: " ")
        guard UnixSocket.write(Data((prompt + "\n").utf8), to: fd) else { return 1 }
        var reply = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = read(fd, &buf, buf.count)
            if n <= 0 { break }
            reply.append(contentsOf: buf[..<n])
            if reply.count > 64 << 10 { return 1 }
        }
        // An empty reply is a refusal.
        guard !reply.isEmpty else { return 1 }
        FileHandle.standardOutput.write(reply)
        return 0
    }
}

/// For main.swift.
public func corralAskpass() -> Int32? {
    HostPasswords.askpass(arguments: Array(CommandLine.arguments.dropFirst()), environment: ProcessInfo.processInfo.environment)
}

/// Answers the askpass of ssh processes this app started for password hosts, through a socket only its
/// user can open. The caller is checked by the kernel's view of it, not by what it says: its parent is
/// an ssh this app launched for that host (`AskpassPids`, recorded at launch: a shell the app starts
/// can exec ssh too, so being its child proves nothing). Password hosts run ssh without the user's
/// config (`RemoteHost.ssh`), so no ProxyCommand child of that ssh can ask in its place.
final class AskpassServer {
    let path: String
    /// The saved hosts (main thread) and their passwords.
    private let hosts: () -> [RemoteHost]
    private let password: (RemoteHost) -> String?
    private let queue = DispatchQueue(label: "corral.askpass")
    private let listener: UnixListener

    init(path: String, hosts: @escaping () -> [RemoteHost], password: @escaping (RemoteHost) -> String? = HostPasswords.password) {
        self.path = path
        listener = UnixListener(path: path)
        self.hosts = hosts
        self.password = password
    }

    deinit { stop() }

    func start() throws {
        try listener.start(queue: queue, nonBlocking: false) { [weak self] fd in
            guard let self else { _ = close(fd); return }
            self.serve(fd)
        }
    }

    func stop() { listener.stop() }

    private func serve(_ fd: Int32) {
        var t = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &t, socklen_t(MemoryLayout<timeval>.size))
        // Blocking reads with a timeout, off the accept queue.
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            defer { close(fd) }
            guard let self, let prompt = Self.readLine(fd), let host = self.caller(fd),
                  RemoteHost.askpassAnswers(prompt) else { return }
            let answer = DispatchQueue.main.sync { () -> String? in
                guard let h = self.hosts().first(where: { $0.askpassHost == host }) else { return nil }
                return self.password(h)
            }
            if let answer { UnixSocket.write(Data((answer + "\n").utf8), to: fd) }
        }
    }

    /// The host whose ssh (launched by this app for it) runs the askpass at the other end of `fd`.
    private func caller(_ fd: Int32) -> UUID? {
        var peer: pid_t = 0
        var len = socklen_t(MemoryLayout<pid_t>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &peer, &len) == 0, peer > 0,
              let ssh = Self.parent(of: peer), ssh > 1, let host = AskpassPids.host(of: ssh),
              Self.parent(of: ssh) == getpid(), ProcessInspector.executablePath(pid: ssh) == "/usr/bin/ssh" else { return nil }
        return host
    }

    static func parent(of pid: pid_t) -> pid_t? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        return proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size ? pid_t(info.pbi_ppid) : nil
    }

    private static func readLine(_ fd: Int32) -> String? {
        var data = Data()
        var byte: UInt8 = 0
        while data.count < 1024 {
            guard read(fd, &byte, 1) == 1 else { return nil }
            if byte == 10 { return String(decoding: data, as: UTF8.self) }
            data.append(byte)
        }
        return nil
    }
}
