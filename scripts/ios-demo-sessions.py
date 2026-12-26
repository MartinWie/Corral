#!/usr/bin/env python3
"""Fills a sandbox corral-server (scripts/ios-demo.sh) with demo sessions: made-up agent screens,
names and folders (meta), and statuses through its hook socket; with MEDIA, the iOS app session's folder
gets those images and videos (the phone's media view). Usage: ios-demo-sessions.py SOCKET mac|server [MEDIA]"""
import json, os, shutil, socket, struct, sys, time, uuid

sock_path, profile = sys.argv[1], sys.argv[2]
media = sys.argv[3] if len(sys.argv) > 3 else None
hook_path = os.path.join(os.path.dirname(sock_path), os.path.splitext(os.path.basename(sock_path))[0] + "-hooks.sock")

E = "\x1b["
def c(code, text): return f"{E}{code}m{text}{E}0m"
B, DIM, G, R, Y, BL, M, CY = "1", "2", "32", "31", "33", "34", "35", "36"

def agent_screen(title, steps, tail):
    out = [c(DIM, f"╭─ {title} " + "─" * max(0, 40 - len(title)) + "╮"), ""]
    for s in steps: out.append(s)
    out.append("")
    out.extend(tail)
    return "\r\n".join(out)

SCREENS = {
    "login": agent_screen("web-app", [
        c(B, "● ") + "Read " + c(CY, "src/auth/redirect.ts"),
        c(DIM, "  ⎿  Read 48 lines"),
        c(B, "● ") + "The redirect drops the " + c(Y, "next") + " parameter when the",
        "  session has expired. Fixing it:",
        "",
        c(B, "● ") + "Update " + c(CY, "src/auth/redirect.ts"),
        c(DIM, "  ⎿  ") + c(R, "- if (!session) return redirect(\"/login\")"),
        c(DIM, "     ") + c(G, "+ if (!session?.valid)"),
        c(DIM, "     ") + c(G, "+   return redirect(`/login?next=${encodeURIComponent(path)}`)"),
        "",
        c(B, "● ") + "Now running the auth tests.",
    ], [c(Y, "  Bash: npm test -- auth"), c(DIM, "  Allow this command?")]),
    "dark": agent_screen("ios-app", [
        c(B, "● ") + "Search " + c(CY, "Color(") + c(DIM, " in Settings/"),
        c(DIM, "  ⎿  Found 23 matches in 6 files"),
        c(B, "● ") + "Replacing fixed colors with semantic ones so the",
        "  settings screens follow light and dark mode.",
        "",
        c(B, "● ") + "Update " + c(CY, "Settings/ProfileView.swift"),
        c(DIM, "  ⎿  ") + c(R, "- .background(Color.white)"),
        c(DIM, "     ") + c(G, "+ .background(.background)"),
        c(B, "● ") + "Update " + c(CY, "Settings/AboutView.swift"),
        c(DIM, "  ⎿  ") + c(G, "+ .foregroundStyle(.secondary)"),
    ], [c(M, "  ✻ Working… ") + c(DIM, "(42s · esc to interrupt)")]),
    "notes": agent_screen("web-app", [
        c(B, "● ") + "Wrote " + c(CY, "CHANGELOG.md"),
        "",
        c(B, "## 0.4.0"),
        "- Login keeps the page you came from",
        "- Faster search on large projects",
        "- Settings follow light and dark mode",
        "",
        c(G, "✓ ") + "Release notes are ready for review.",
    ], [c(DIM, "> ")]),
    "shell": "\r\n".join([
        c(G, "~/web-app") + " " + c(DIM, "main") + " $ git status --short",
        c(Y, " M") + " src/auth/redirect.ts",
        c(Y, " M") + " src/auth/redirect.test.ts",
        c(R, "??") + " notes/release-0.4.md",
        c(G, "~/web-app") + " " + c(DIM, "main") + " $ ",
    ]),
    "bench": agent_screen("perf", [
        c(B, "● ") + "Running the nightly benchmarks.",
        "",
        c(B, "  benchmark           before     after    change"),
        "  cold start          412 ms    388 ms   " + c(G, "  -5.8%"),
        "  search (10k docs)    38 ms     21 ms   " + c(G, " -44.7%"),
        "  sync, 500 items     920 ms    905 ms   " + c(G, "  -1.6%"),
        "  memory, idle        84 MB     86 MB   " + c(R, "  +2.4%"),
        "",
        c(B, "● ") + "Profiling the memory change next.",
    ], [c(M, "  ✻ Working… ") + c(DIM, "(3m 12s · esc to interrupt)")]),
    "migrate": agent_screen("api", [
        c(B, "● ") + "The migration adds " + c(CY, "orders.archived_at") + ".",
        "  Existing rows need a value. Options:",
        "",
        "  " + c(B, "1.") + " Leave them empty (NULL)",
        "  " + c(B, "2.") + " Set them to the order's last update",
        "  " + c(B, "3.") + " Archive orders older than a year",
        "",
        c(DIM, "  Which one should I use?"),
    ], [c(DIM, "> ")]),
}

PLANS = {
    "mac": [
        ("login", "Fix login redirect", "Web app", "permission"),
        ("dark", "Dark mode for settings", "iOS app", "working"),
        ("notes", "Release notes 0.4", "Web app", "done"),
        ("shell", "web-app", "Web app", "shell"),
    ],
    "server": [
        ("bench", "Nightly benchmarks", "Performance", "working"),
        ("migrate", "Archive old orders", "API", "input"),
    ],
}

class Client:
    def __init__(self, path):
        self.s = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.s.connect(path)
        self.buf = b""
        self.n = 0

    def request(self, msg):
        self.n += 1
        msg = dict(msg, id=self.n)
        p = json.dumps(msg).encode()
        self.s.sendall(struct.pack(">I", len(p) + 1) + b"\x01" + p)
        while True:
            while len(self.buf) >= 4:
                n = struct.unpack(">I", self.buf[:4])[0]
                if len(self.buf) < 4 + n: break
                kind, body = self.buf[4], self.buf[5:4 + n]
                self.buf = self.buf[4 + n:]
                if kind == 1:
                    m = json.loads(body)
                    if m.get("id") == self.n: return m
            chunk = self.s.recv(65536)
            if not chunk: raise SystemExit("server closed")
            self.buf += chunk

def hook(session, event, payload=None):
    line = json.dumps({"surface": session, "agent": "claude", "event": event, "payload": payload or {}}) + "\n"
    h = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    h.connect(hook_path)
    h.sendall(line.encode())
    h.close()

def conversation(sid, messages=600):
    """A long Claude transcript for the session, several pages of it: the last one is what was just said."""
    folder = os.path.join(os.path.dirname(sock_path), "home", ".claude", "projects", "-work-ios-app")
    os.makedirs(folder, exist_ok=True)
    path, now = os.path.join(folder, sid.lower() + ".jsonl"), time.time() - messages * 20
    def line(role, content, i):
        ts = time.strftime("%Y-%m-%dT%H:%M:%S.000Z", time.gmtime(now + i * 20))
        return json.dumps({"type": role, "timestamp": ts, "message": {"role": role, "content": content}}) + "\n"
    with open(path, "w") as f:
        for i in range(1, messages):
            if i % 12 == 1: f.write(line("user", f"Request {i}: go on with the next settings screen.", i))
            elif i % 3 == 0:
                f.write(line("assistant", [{"type": "tool_use", "id": f"t{i}", "name": "Bash", "input": {"command": f"rg -n Color Settings/Screen{i}.swift"}}], i))
                f.write(line("user", [{"type": "tool_result", "tool_use_id": f"t{i}", "content": "Color(.white)\n" * 900}], i))
            else: f.write(line("assistant", [{"type": "text", "text": f"Step {i}: this screen uses fixed colors.\n\n" + "Replacing them with semantic ones, so it follows light and dark mode. " * (1 + i % 7)}], i))
        f.write(line("assistant", [{"type": "text", "text": "The profile screen is done. Next is the about screen."}], messages))
    return path

client = Client(sock_path)
# Start over: a tour answers prompts, the next one needs them up again.
old = [x["session"] for x in client.request({"t": "list"}).get("sessions", [])]
if old:
    client.request({"t": "close", "sessions": old})
    time.sleep(0.3)
metas = []
for key, name, folder, state in PLANS[profile]:
    script = "printf '%s'; exec sleep 86400" % SCREENS[key].replace("'", "'\\''").replace("%", "%%")
    cwd = "/"
    if key == "dark" and media:
        cwd = os.path.join(os.path.dirname(sock_path), "work", "ios-app")
        shutil.rmtree(cwd, ignore_errors=True)
        os.makedirs(cwd + "/screenshots")
    r = client.request({"t": "spawn", "path": "/bin/sh", "args": ["-c", script], "env": {"PATH": "/usr/bin:/bin"},
                        "cwd": cwd, "cols": 58, "rows": 18})
    sid = r["session"]
    if cwd != "/":
        # Made after the session started (the media view lists only those), in name order.
        time.sleep(0.3)
        start = time.time() - 0.25
        for i, f in enumerate(sorted(os.listdir(media))):
            shutil.copy(os.path.join(media, f), os.path.join(cwd, "screenshots", f))
            os.utime(os.path.join(cwd, "screenshots", f), (start + i * 0.05, start + i * 0.05))
    agent = "" if state == "shell" else "claude"
    metas.append({"session": sid, "name": name, "folder": folder, "agent": agent})
    if state != "shell":
        about = {"session_id": sid.lower(), "transcript_path": conversation(sid)} if key == "dark" else {}
        hook(sid, "UserPromptSubmit", about)
    if state == "permission":
        hook(sid, "PermissionRequest", {"tool_name": "Bash", "tool_input": {"command": "npm test -- auth"}})
    elif state == "input":
        hook(sid, "Notification", {"notification_type": "question", "message": "Which value for existing rows?"})
    elif state == "done":
        hook(sid, "Stop")
client.request({"t": "meta", "sessions": metas})
time.sleep(0.5)
print(f"{len(metas)} demo sessions")
