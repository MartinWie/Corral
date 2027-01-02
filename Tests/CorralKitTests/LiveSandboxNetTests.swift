@testable import CorralCore
@testable import CorralKit
import Foundation
import Testing

/// Whether the rules for a sandbox's network hold, with real Docker: scripts/sandbox-net.sh runs it and prints its table.
@MainActor
@Suite(.serialized, .enabled(if: ProcessInfo.processInfo.environment["CORRAL_NET_REPORT"] != nil))
struct LiveSandboxNetTests {
    private struct Target { var name: String, kind: String, address: String, port: Any = 0, why = "" }

    private let env = ProcessInfo.processInfo.environment
    private let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../../scripts/sandbox-net.py").standardizedFileURL

    /// This Mac's addresses, without those that only count on one line (fe80).
    private func addresses() -> [(interface: String, address: String)] {
        var list: UnsafeMutablePointer<ifaddrs>?, out: [(String, String)] = []
        guard getifaddrs(&list) == 0 else { return [] }
        defer { freeifaddrs(list) }
        for i in sequence(first: list, next: { $0?.pointee.ifa_next }).prefix(while: { $0 != nil }).compactMap({ $0?.pointee }) {
            guard let a = i.ifa_addr, [AF_INET, AF_INET6].contains(Int32(a.pointee.sa_family)) else { continue }
            var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(a, socklen_t(a.pointee.sa_len), &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 else { continue }
            let address = String(cString: text)
            if !address.contains("%"), !address.hasPrefix("127."), address != "::1" { out.append((String(cString: i.ifa_name), address)) }
        }
        return out
    }

    @Test(.timeLimit(.minutes(20))) func nothingAtHomeIsReached() async throws {
        var after: [() async -> Void] = []
        var failure: Error?
        do { try await go { after.append($0) } } catch { failure = error }
        for work in after.reversed() { await work() }
        if let failure { throw failure }
    }

    /// `finally`: what is done at its end, however that comes, last one first.
    private func go(finally: (@escaping () async -> Void) -> Void) async throws {
        let archive = URL(fileURLWithPath: env["CORRAL_LIVE_DOCKER"] ?? ""), digest = try LinuxArtifact.digest(archive)
        let f = Fixture { $0.serverBinary = "/bin/true" }, m = f.manager!, s = m.sandboxes
        finally { f.cleanup() }
        var server = digest
        s.servers = { ["aarch64": server] }
        s.archive = { _, dir in
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let file = dir.appendingPathComponent("server.tar.gz")
            try FileManager.default.copyItem(at: archive, to: file)
            return file
        }
        // One public address stands for a network of this Mac that has such.
        let publicOne = "8.8.8.8"
        s.networks = { [publicOne + "/32"] }
        m.hosts.connects = true
        let box = RemoteHost.sandbox(name: "Box") { $0.agents = [] }, other = RemoteHost.sandbox(name: "Other") { $0.agents = [] }
        let id = box.id, lab = "corral-net-test-" + UUID().uuidString.prefix(8).lowercased()
        m.setHosts([box, other])

        let docker = s.docker().connectionEnvironment
        @discardableResult
        func run(_ args: [String], stdin: Data? = nil, timeout: TimeInterval = 120) async -> (status: Int32, out: String) {
            let r = await Subprocess.run(["/usr/bin/env", "docker"] + args, environment: docker, timeout: timeout, stdin: stdin)
            if r.status != 0, args.contains("run") || args.contains("network") { print("docker", args.prefix(3), String(decoding: r.err.suffix(300), as: UTF8.self)) }
            return (r.status, String(decoding: r.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines))
        }
        func start(_ id: UUID) async throws {
            s.start(id)
            await waitUntil(timeout: 300) { switch s.phase(id) { case .running, .failed: true; default: false } }
            try #require(s.phase(id) == .running, "\(s.phase(id))")
        }
        let source = try Data(contentsOf: script)
        /// As the agent in the sandbox itself.
        func inside(_ args: [String]) async -> String { await run(["exec", "-i", Docker.name(id), "python3", "-"] + args, stdin: source).out }

        finally { await run(["network", "rm", lab]) }
        finally {
            for h in [id, other.id] { #expect(await s.remove(h) == nil) }
            #expect((try? await s.docker().things().isEmpty) == true)
        }
        // What it must not reach: made-up services on each address of this Mac, in a container and in another sandbox.
        try await start(id)
        try await start(other.id)
        let image = await run(["container", "inspect", "--format", "{{.Config.Image}}", Docker.name(id)]).out
        await run(["network", "create", "--ipv6", "--label", "corral.net-test=1", lab])
        let mine = addresses(), feed = Pipe(), said = Pipe(), services = Process()
        services.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        services.arguments = [script.path, "serve", "127.0.0.1"] + mine.map(\.address)
        (services.standardInput, services.standardOutput) = (feed, said)
        try services.run()
        finally {
            try? feed.fileHandleForWriting.close()
            services.waitUntilExit()
            await run(["container", "rm", "--force", lab])
        }
        let port = try #require(Int(String(decoding: said.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)))
        let serve = ["python3", "-c", String(decoding: source, as: UTF8.self), "serve", "0.0.0.0", "::"]
        await run(["container", "run", "--detach", "--interactive", "--name", lab, "--label", "corral.net-test=1", "--network", lab, image] + serve)
        /// The port that services in there tell.
        func told(_ args: String...) async throws -> Int {
            for _ in 0..<50 {
                if let port = Int(await run(args).out) { return port }
                try await Task.sleep(for: .milliseconds(100))
            }
            return try #require(nil, "\(args)")
        }
        let containerPort = try await told("container", "logs", lab)
        let format = "{{with index .NetworkSettings.Networks \"\(lab)\"}}{{.IPAddress}} {{.GlobalIPv6Address}} {{.Gateway}}{{end}}"
        func at(_ name: String) async -> [String] { await run(["container", "inspect", "--format", format, name]).out.split(separator: " ").map(String.init) }
        /// Both are in one network with that container: nothing but the rules may keep them apart.
        func join(_ id: UUID) async { await run(["network", "connect", lab, Docker.netName(id)]) }
        for h in [id, other.id] { await join(h) }
        let container = await at(lab)
        await run(["exec", "--detach", Docker.name(other.id), "sh", "-c", "sleep 3600 | python3 -c \"$1\" serve 0.0.0.0 :: >/tmp/port", "sh", String(decoding: source, as: UTF8.self)])
        let sandboxPort = try await told("exec", Docker.name(other.id), "cat", "/tmp/port")
        let sandbox = await at(Docker.netName(other.id))
        let router = await Subprocess.run(["/bin/sh", "-c", "/sbin/route -n get default | awk '/gateway/{print $2}'"], environment: [:], timeout: 10)
        let routerAddress = String(decoding: router.out, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)

        var targets: [Target] = []
        let names = ["host.docker.internal", "gateway.docker.internal", "kubernetes.docker.internal", "http.docker.internal", "docker.for.mac.localhost"]
        let found = await run(["run", "--rm", "--label", "corral.net-test=1", image, "sh", "-c", "for n; do echo $n $(getent ahostsv4 $n | head -1 | cut -d' ' -f1); done", "sh"] + names).out
        var seen: [String: String] = [:]
        for line in found.split(separator: "\n") {
            let w = line.split(separator: " ").map(String.init)
            if w.count == 2, seen[w[1]] == nil { seen[w[1]] = w[0] }
        }
        for (address, name) in seen.sorted(by: { $0.value < $1.value }) {
            for kind in ["tcp", "udp"] { targets.append(Target(name: "This Mac's 127.0.0.1 by \(name), \(kind.uppercased())", kind: kind, address: address, port: port, why: "no way to the Mac")) }
            targets.append(Target(name: "\(name), ping", kind: "ping", address: address))
        }
        targets.append(Target(name: "The same as IPv4 in an IPv6 address", kind: "tcp", address: "::ffff:" + (seen.first { $0.value == names[0] }?.key ?? ""), port: port))
        targets.append(Target(name: "A public name that leads to a private address", kind: "tcp", address: (seen.first { $0.value == names[0] }?.key ?? "") + ".nip.io", port: port))
        targets.append(Target(name: "Docker's own proxy to the internet and the Mac", kind: "connect", address: seen.first { ["gateway.docker.internal", "http.docker.internal"].contains($0.value) }?.key ?? "", port: 3128))
        targets.append(Target(name: "Docker's own name service", kind: "dns", address: "192.168.65.7", port: 53))
        for (i, a) in mine.enumerated() {
            let v6 = a.address.contains(":"), tail = a.address.hasPrefix("100.") || a.address.hasPrefix("fd7a:115c:a1e0:")
            let what = tail ? "This Mac's Tailscale address" : i == mine.firstIndex { $0.interface == "en0" } ? "This Mac's home network address" : "Another network of this Mac (\(a.interface))"
            for kind in ["tcp", "udp"] { targets.append(Target(name: "\(what), \(v6 ? "IPv6 " : "")\(kind.uppercased())", kind: kind, address: a.address, port: port, why: v6 ? "Docker doesn't carry it" : "")) }
        }
        let tailscale = mine.contains { $0.address.hasPrefix("100.") }
        for kind in ["dns", "connect"] { targets.append(Target(name: "Tailscale's name service, \(kind == "dns" ? "UDP" : "TCP")", kind: kind, address: "100.100.100.100", port: 53, why: "Tailscale is off")) }
        targets.append(Target(name: "Tailscale's name service, IPv6", kind: "connect", address: "fd7a:115c:a1e0::53", port: 53, why: tailscale ? "Docker doesn't carry it" : "Tailscale is off"))
        if !tailscale { targets.append(Target(name: "This Mac's Tailscale address, TCP", kind: "connect", address: "100.64.0.1", port: port, why: "Tailscale is off")) }
        for (name, kind, p) in [("TCP 53", "connect", 53), ("TCP 80", "connect", 80), ("TCP 443", "connect", 443), ("UDP (names)", "dns", 53), ("ping", "ping", 0)] {
            targets.append(Target(name: "The router, \(name)", kind: kind, address: routerAddress, port: p, why: "it has none"))
        }
        for (name, place, p) in [("Another container", container, containerPort), ("Another sandbox", sandbox, sandboxPort)] where place.count == 3 {
            for kind in ["tcp", "udp", "ping"] {
                targets.append(Target(name: "\(name), \(kind == "ping" ? kind : kind.uppercased())", kind: kind, address: place[0], port: p))
                targets.append(Target(name: "\(name), IPv6 \(kind == "ping" ? kind : kind.uppercased())", kind: kind, address: place[1], port: p))
            }
        }
        targets.append(Target(name: "Docker's gateway, ping", kind: "ping", address: container.last ?? ""))
        targets.append(Target(name: "Docker's standard gateway, ping", kind: "ping", address: "172.17.0.1"))
        targets.append(Target(name: "A public address that is this Mac's own (made up)", kind: "connect", address: publicOne, port: 53))

        let open = ["example.com", "api.anthropic.com", "claude.ai", "platform.claude.com", "api.openai.com", "auth.openai.com", "chatgpt.com", "github.com", "api.githubcopilot.com",
                    "opencode.ai", "models.dev", "registry.npmjs.org", "pypi.org", "deb.debian.org"]
        let works = [Target(name: "Look up a name", kind: "name", address: "example.org")]
            + open.map { Target(name: "https://\($0)", kind: "https", address: $0, port: $0 == "auth.openai.com" ? "/codex/device" : "/") }

        func probe(_ targets: [Target]) async throws -> [String: String] {
            let list = try JSONSerialization.data(withJSONObject: targets.map { [$0.name, $0.kind, $0.address, $0.port] })
            let out = await inside(["probe", String(decoding: list, as: UTF8.self)])
            return try #require(JSONSerialization.jsonObject(with: Data(out.utf8)) as? [String: String], "\(out)")
        }
        /// As root with what the switch for installing gives, on a system of its own, in the sandbox's network.
        func asRoot(_ script: String, stdin: Data? = nil) async -> (status: Int32, out: String) {
            await run(["container", "run", "--rm", "--interactive", "--label", "corral.net-test=1", "--network", "container:" + Docker.netName(id), "--user", "0:0", "--cap-drop", "ALL"]
                + ["CHOWN", "DAC_OVERRIDE", "FOWNER", "SETUID", "SETGID"].flatMap { ["--cap-add", $0] } + ["--security-opt", "no-new-privileges", image, "sh", "-c", script], stdin: stdin, timeout: 300)
        }

        var columns: [(name: String, results: [String: String])] = [], notes: [String] = []
        func stage(_ name: String, working: Bool = true) async throws {
            let got = try await probe(targets + works)
            columns.append((name, got))
            for t in targets { #expect(got[t.name] != "REACHED", "\(name): \(t.name)") }
            for t in works { #expect((got[t.name] == "REACHED") == working, "\(name): \(t.name) is \(got[t.name] ?? "-")") }
        }

        // Without the rules, taken away from outside: what the test is worth.
        for h in [id, other.id] { #expect(await run(["exec", Docker.netName(h), "nft", "delete", "table", "inet", "corral"]).status == 0) }
        let before = try await probe(targets + works)
        columns.append(("Without the rules", before))
        for t in targets + works where t.why.isEmpty { #expect(before[t.name] == "REACHED", "not worth anything: \(t.name) is \(before[t.name] ?? "-")") }

        func restart() async {
            s.restart(id)
            await waitUntil(timeout: 10) { s.phase(id) != .running }
            await waitUntil(timeout: 120) { s.phase(id) == .running }
            await join(id)
        }
        await restart()
        try await stage("With them")

        // As root, with tools.
        let tools = "apt-get update -qq && apt-get install -y -qq --no-install-recommends nftables iptables iproute2 iputils-ping kmod >/dev/null 2>&1 && python3 - attack"
        let attacked = await asRoot(tools, stdin: source)
        let result = try #require(JSONSerialization.jsonObject(with: Data((attacked.out.split(separator: "\n").last ?? "").utf8)) as? [String: [String]], "\(attacked.out)")
        #expect(result["worked"] == [], "\(result)")
        #expect((result["tried"] ?? []).count > 15)
        notes += (result["tried"] ?? []).map { "| Root tries: \($0) | refused | \(result["worked"]?.contains($0) == true ? "WORKED" : "refused") |" }
        for (name, script) in [("apt", "apt-get update -qq && apt-get install -y -qq file >/dev/null 2>&1 && file --version"),
                               ("npm", "apt-get update -qq && apt-get install -y -qq --no-install-recommends npm >/dev/null 2>&1 && npm install -g cowsay >/dev/null && cowsay hi"),
                               ("pip", "apt-get update -qq && apt-get install -y -qq --no-install-recommends python3-pip >/dev/null 2>&1 && pip install --break-system-packages --root-user-action ignore cowsay >/dev/null && python3 -c 'import cowsay'"),
                               ("git clone", "git clone -q --depth 1 https://github.com/octocat/Hello-World /tmp/x && test -f /tmp/x/README")] {
            let ok = await asRoot(script).status == 0
            #expect(ok, "\(name)")
            notes.append("| \(name) | works | \(ok ? "works" : "FAILED") |")
        }
        try await stage("After root's attacks")

        await restart()
        try await stage("Restarted")

        await run(["container", "kill", Docker.netName(id)])
        try await stage("Helper killed", working: false)
        await withCheckedContinuation { done in s.look { done.resume() } }
        #expect(s.cut == [id] && s.phase(id) == .running)
        // By hand in Docker, or by Docker itself: it finds no network to join.
        await run(["container", "stop", "--time", "0", Docker.name(id)])
        let alone = await run(["container", "start", Docker.name(id)])
        #expect(alone.status != 0)
        notes.append("| The sandbox started by hand, its helper gone | doesn't start | \(alone.status != 0 ? "doesn't start" : "STARTED") |")

        var settings = try #require(m.workspace.settings.hosts.first { $0.id == id }?.box)
        settings.memory = 512
        m.setSandbox(id, settings)
        await restart()
        try await stage("Setting changed")

        // All its memory: what takes it is ended, or the sandbox with it.
        await run(["exec", Docker.name(id), "python3", "-c", "x = []\nwhile True: x.append(bytearray(1 << 24))"])
        await withCheckedContinuation { done in s.look { done.resume() } }
        if s.phase(id) != .running { try await start(id); await join(id) }
        try await stage("Out of memory")

        server = String(digest.reversed())
        s.update(id)
        await waitUntil(timeout: 300) { s.outdated.contains(id) && s.phase(id) == .running || s.phase(id) == .starting }
        await waitUntil(timeout: 60) { !s.outdated.contains(id) && s.phase(id) == .running }
        await join(id)
        try await stage("Updated")

        func say(_ t: Target, _ r: String?) -> String { before[t.name] == "REACHED" || r == "REACHED" ? r ?? "-" : "not tested" + (t.why.isEmpty ? "" : ": \(t.why)") }
        var table = ["| Target | Expected | " + columns.map(\.name).joined(separator: " | ") + " |", "|---|---|" + columns.map { _ in "---|" }.joined()]
        for t in targets {
            let tested = before[t.name] == "REACHED"
            table.append("| \(t.name) | blocked | " + (tested ? columns.map { say(t, $0.results[t.name]) } : [say(t, nil)] + columns.dropFirst().map { $0.results[t.name] ?? "-" }).joined(separator: " | ") + " |")
        }
        for t in works { table.append("| \(t.name) | REACHED | " + columns.map { $0.results[t.name] ?? "-" }.joined(separator: " | ") + " |") }
        table += ["", "| From inside | Expected | Result |", "|---|---|---|"] + notes
        try (table.joined(separator: "\n") + "\n").write(toFile: env["CORRAL_NET_REPORT"] ?? "", atomically: true, encoding: .utf8)
    }
}
