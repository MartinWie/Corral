@testable import CorralCore
import Foundation

/// A made-up `docker`: keeps what is made in files, writes down each command, and fails as the test says.
struct FakeDocker {
    let dir: URL

    private static let script = #"""
    #!/usr/bin/python3 -IS
    import json, os, re, sys
    d, a = os.path.dirname(os.path.realpath(__file__)), sys.argv[1:]
    with open(d + "/log", "a") as f: f.write(json.dumps(a) + "\n")
    def out(s): sys.stdout.write(s + "\n")
    def fail(s, n=1): sys.stderr.write(s + "\n"); sys.exit(n)
    def path(kind, name): return "%s/%s/%s" % (d, kind, name.replace("/", "_"))
    def load(kind, name):
        for n in os.listdir(d + "/" + kind):
            o = json.load(open(path(kind, n)))
            if name in (n, o.get("Id")): return o
        fail("Error response from daemon: " + ("network %s not found" % name if kind == "network" else "No such %s: %s" % (kind, name)))
    def save(kind, name, o):
        with open(path(kind, name) + ".new", "w") as f: json.dump(o, f)
        os.rename(path(kind, name) + ".new", path(kind, name))
    def labels(): return dict(a[i + 1].split("=", 1) for i, x in enumerate(a) if x == "--label")
    def value(flag): return a[a.index(flag) + 1]
    word = a[0] if a[0] not in ("container", "network", "volume", "image", "system") else a[0] + " " + a[1]
    try: wrong = json.load(open(d + "/fail"))
    except OSError: wrong = {}
    for k in (word, "*"):
        if k in wrong: fail(wrong[k])
    if word == "info": out("4 8000000000")
    elif word == "version": out("arm64")
    elif word == "build":
        sys.stderr.write("#5 [1/2] FROM debian\n#6 [2/2] RUN x\n"); sys.stderr.flush()
        if os.path.exists(d + "/slow"):
            import time; time.sleep(30)
        save("image", value("--tag"), {"Id": "sha256:" + value("--tag"), "Config": {"Labels": labels()}})
    elif word.endswith(" inspect"): out(json.dumps(load(a[0], a[-1])))
    elif word.endswith(" ls"):
        f = [a[i + 1][6:].split("=", 1) for i, x in enumerate(a) if x == "--filter"]
        for n in sorted(os.listdir(d + "/" + a[0])):
            o = json.load(open(path(a[0], n)))
            l = o.get("Labels") or o.get("Config", {}).get("Labels") or {}
            if a[0] == "container" and "--all" not in a and not o["State"]["Running"]: continue
            if all(k[0] in l and (len(k) < 2 or l[k[0]] == k[1]) for k in f):
                line = re.sub(r"\{\{\.Label \"(.*?)\"\}\}", lambda m: l.get(m[1], ""), value("--format"))
                out(line.replace("{{.Names}}", n).replace("{{.Name}}", n).replace("{{.Repository}}:{{.Tag}}", n)
                    .replace("{{.State}}", "running" if "State" in o and o["State"]["Running"] else "exited"))
    elif word in ("container create", "container run"):
        name, id, net = value("--name"), "id" + str(len(open(d + "/log").readlines())), value("--network")
        if net.startswith("container:") and not any(o["Id"] == net[10:] and o["State"]["Running"] for o in (json.load(open(path("container", n))) for n in os.listdir(d + "/container"))):
            fail("Error response from daemon: No such container: " + net[10:])
        save("container", name, {"Id": id, "Config": {"Labels": labels()}, "HostConfig": {"NetworkMode": net}, "State": {"Running": word.endswith("run"), "OOMKilled": False}})
        out(id)
    elif word == "network create": save("network", a[-1], {"Name": a[-1], "Labels": labels()})
    elif word == "volume create": save("volume", a[-1], {"Name": a[-1], "Labels": labels()})
    elif word in ("container start", "container stop"):
        for n in os.listdir(d + "/container"):
            o = json.load(open(path("container", n)))
            if o["Id"] == a[-1]: o["State"]["Running"] = word.endswith("start"); save("container", n, o)
    elif word.endswith(" rm"):
        for n in os.listdir(d + "/" + a[0]):
            if a[-1] in (n, json.load(open(path(a[0], n))).get("Id")): os.remove(path(a[0], n))
    elif word == "stats": out("\n".join(n + "\t256MiB / 1GiB" for n in a[4:]))
    elif word == "system df": out("\n".join(n + "\t1.5GB" for n in os.listdir(d + "/volume")))
    elif word == "container exec" and a[3].startswith("/corral/"): sys.exit(1 if os.path.exists(d + "/open") else 0)
    elif word == "container exec": sys.stdin.buffer.read() if "-i" in a else sys.exit(1)
    elif word == "exec":
        if not load("container", a[2])["State"]["Running"]: fail("Error response from daemon: container is not running")
        os.execv("/bin/sh", ["/bin/sh", "-c", open(d + "/host").read(), "fake"])
    else: fail("unknown command " + word, 64)
    """#

    init(in parent: URL) throws {
        dir = parent.appendingPathComponent("fake-docker")
        for k in ["container", "network", "volume", "image"] { try FileManager.default.createDirectory(at: dir.appendingPathComponent(k), withIntermediateDirectories: true) }
        try Self.script.write(to: file, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        // Its sandboxes' server.
        try (FakeHost(in: dir).host.via ?? "").write(to: dir.appendingPathComponent("host"), atomically: true, encoding: .utf8)
    }

    private var file: URL { dir.appendingPathComponent("docker") }

    func docker(_ support: URL) -> Docker { Docker(support: support, environment: ["PATH": "/usr/bin:/bin", "HOME": dir.path], places: [dir.path]) }

    /// Each command it got.
    var log: [[String]] {
        ((try? String(contentsOf: dir.appendingPathComponent("log"), encoding: .utf8)) ?? "").split(separator: "\n")
            .compactMap { try? JSONDecoder().decode([String].self, from: Data($0.utf8)) }
    }
    func got(_ words: String...) -> [[String]] { log.filter { $0.starts(with: words) } }
    func clear() { try? FileManager.default.removeItem(at: dir.appendingPathComponent("log")) }

    /// `command` (or "*") fails with `why` from now on; nil: all work again.
    func fail(_ command: String = "*", _ why: String?) throws {
        try JSONEncoder().encode(why.map { [command: $0] } ?? [:]).write(to: dir.appendingPathComponent("fail"))
    }

    func slowBuild(_ on: Bool) throws { try mark("slow", on) }
    /// The rules for the networks don't hold.
    func open(_ on: Bool) throws { try mark("open", on) }

    private func mark(_ name: String, _ on: Bool) throws {
        let f = dir.appendingPathComponent(name)
        if on { try Data().write(to: f) } else { try FileManager.default.removeItem(at: f) }
    }

    func names(_ kind: Docker.Thing.Kind) -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: dir.appendingPathComponent(kind.rawValue).path)) ?? []).sorted() }

    /// Something the user has, or that another Corral made.
    func put(_ kind: Docker.Thing.Kind, _ name: String, labels: [String: String] = [:], running: Bool = true) throws {
        let object: [String: Any] = ["Id": "foreign-\(name)", "Name": name, "Labels": labels, "Config": ["Labels": labels], "State": ["Running": running, "OOMKilled": false]]
        try JSONSerialization.data(withJSONObject: object).write(to: dir.appendingPathComponent(kind.rawValue).appendingPathComponent(name))
    }

    func ends(_ sandbox: UUID, name: String? = nil, outOfMemory: Bool = false) throws {
        let f = dir.appendingPathComponent("container/\(name ?? Docker.name(sandbox))")
        var o = try JSONSerialization.jsonObject(with: Data(contentsOf: f)) as? [String: Any] ?? [:]
        o["State"] = ["Running": false, "OOMKilled": outOfMemory]
        try JSONSerialization.data(withJSONObject: o).write(to: f)
    }
}
