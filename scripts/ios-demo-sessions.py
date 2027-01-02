#!/usr/bin/env python3
"""Fills a sandbox corral-server (scripts/ios-demo.sh) with demo sessions: made-up agent screens,
names and folders (meta), and statuses through its hook socket; with MEDIA, the iOS app session's folder
gets those images and videos (the phone's media view). Usage: ios-demo-sessions.py SOCKET mac|server [MEDIA]"""
import base64, json, os, shutil, socket, struct, sys, time, uuid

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
    "search": agent_screen("web-app", [
        c(B, "● ") + "Profiling a search over 10,000 documents.",
        c(DIM, "  ⎿  ") + "212 ms, of it 170 ms in " + c(CY, "rankResults"),
        c(B, "● ") + "It sorts all hits. The best 50 are enough:",
        c(DIM, "  ⎿  ") + c(G, "+ const top = hits.takeBest(50)"),
    ], [c(M, "  ✻ Working… ") + c(DIM, "(18s · esc to interrupt)")]),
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
        ("search", "Speed up search", "Web app", "working", "pi"),
        ("notes", "Release notes 0.4", "Web app", "done"),
        ("shell", "web-app", "Web app", "shell"),
    ],
    "server": [
        ("bench", "Nightly benchmarks", "Performance", "working", "pi"),
        ("migrate", "Archive old orders", "API", "input", "pi"),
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

def hook(session, event, payload=None, agent="claude"):
    line = json.dumps({"surface": session, "agent": agent, "event": event, "payload": payload or {}}) + "\n"
    h = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
    h.connect(hook_path)
    h.sendall(line.encode())
    h.close()

def conversation(sid, shots, messages=600):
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
        # The media view lists what the conversation names.
        f.write(line("user", [{"type": "tool_result", "tool_use_id": "shots", "content": "\n".join("screenshots/" + s for s in shots)}], messages))
        f.write(line("assistant", [{"type": "text", "text": "The profile screen is done. Next is the about screen."}], messages))
    return path

client = Client(sock_path)
# Start over: a tour answers prompts, the next one needs them up again.
old = [x["session"] for x in client.request({"t": "list"}).get("sessions", [])]
if old:
    client.request({"t": "close", "sessions": old})
    time.sleep(0.3)
metas = []
for key, name, folder, state, *other in PLANS[profile]:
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
    agent = "" if state == "shell" else (other or ["claude"])[0]
    metas.append({"session": sid, "name": name, "folder": folder, "agent": agent})
    if agent == "pi":
        hook(sid, "agent_start", agent=agent)
        if state == "input": hook(sid, "needs_input", {"message": "Which value for existing rows?"}, agent)
    elif state != "shell":
        about = {"session_id": sid.lower(), "transcript_path": conversation(sid, sorted(os.listdir(media)) if media else [])} if key == "dark" else {}
        hook(sid, "UserPromptSubmit", about)
    if state == "permission":
        hook(sid, "PermissionRequest", {"tool_name": "Bash", "tool_input": {"command": "npm test -- auth"}})
    elif state == "input" and agent != "pi":
        hook(sid, "Notification", {"notification_type": "question", "message": "Which value for existing rows?"})
    elif state == "done":
        hook(sid, "Stop")
client.request({"t": "meta", "sessions": metas})

def bots_app():
    """Plays Corral on the Mac for the phone's Bots section: two bots and a channel that answer."""
    scout, helper, team, root = (str(uuid.uuid5(uuid.NAMESPACE_DNS, n)).upper() for n in ("scout", "helper", "team", "root"))
    art = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "Resources", "app", "avatars")
    now = time.time()
    faces = [{"id": scout, "name": "Scout", "picture": "art:octopus"}, {"id": helper, "name": "Harbor", "picture": "art:crab"}]
    def say(i, text, ago, **more): return dict({"id": i, "text": text, "ts": now - ago}, **more)
    def new(): return str(uuid.uuid4()).upper()
    shots = {"a1b2c3d4e5f6": "octopus", "b1b2c3d4e5f6": "crab"}
    def shot(i):
        with open(os.path.join(art, shots[i] + ".png"), "rb") as f: return f.read()
    sent = [{"file": i, "name": name + ".png", "size": len(shot(i))} for i, name in (("a1b2c3d4e5f6", "login-before"), ("b1b2c3d4e5f6", "login-after"))]
    sent.append({"file": "c1b2c3d4e5f6", "name": "report.pdf", "coming": True})
    rooms = {
        scout: [say(new(), "What came in overnight?", 900),
                say(new(), "Two things:\n\n- The nightly build is **green** again\n- One new issue about the login redirect", 860, bot=scout, name="Scout"),
                say(new(), "Every morning, 9:00", 600, trigger="Morning check"),
                say(new(), "Fixed the login page. Before and after:", 580, bot=scout, name="Scout", files=sent)],
        helper: [say(new(), "Clean up the old branches", 300)],
        team: [say(root, "Who can look at the search?", 500, replies=2),
               say(new(), "It got slow for me too.", 490, author="Kim"),
               say(new(), "I can. It slows down past 10k documents.", 480, bot=scout, name="Scout")],
    }
    threads = {root: [say(root, "Who can look at the search?", 500), say(new(), "Profile it first.", 450),
                      say(new(), "On it.", 440, bot=helper, name="Harbor")]}
    unread, work, n = {scout: 1}, {helper: [{"bot": helper, "state": "waiting", "prompt": "p1", "canAllow": True,
                                             "text": "Bash\ncommand: git branch -d old-login old-search"}]}, 0
    def answer(q, guest):
        nonlocal n
        cmd, room, thread = q.get("cmd"), q.get("room"), q.get("thread")
        lines = threads.setdefault(thread, []) if thread else rooms.get(room, [])
        if cmd == "bots":
            def row(i, kind, name, about, **more):
                last = [m for m in rooms[i] if not m.get("notice")][-1]
                busy = work.get(i)
                return dict({"id": i, "kind": kind, "name": name, "about": about, "unread": unread.get(i, 0),
                             "activity": "idle" if not busy else "needsInput" if busy[0]["state"] == "waiting" else "working",
                             "last": {"text": last["text"], "ts": last["ts"], "name": last.get("name", "You")}}, **more)
            listed = [
                row(scout, "bot", "Scout", "", picture="art:octopus"),
                row(helper, "bot", "Harbor", "", picture="art:crab"), row(team, "channel", "team", "Scout, Harbor")]
            # Shared with someone: the two bots only.
            return {"ok": True, "sessions": [], "rooms": [dict(r, about="", activity="working" if r["activity"] == "needsInput" else r["activity"]) for r in listed[:2]] if guest else listed}
        if cmd == "bot-picture":
            with open(os.path.join(art, q["picture"][4:] + ".png"), "rb") as f: return {"ok": True, "png": base64.b64encode(f.read()).decode()}
        if cmd == "bot-file":
            data = shot(q["file"])
            if "pixels" in q: return {"ok": True, "png": base64.b64encode(data).decode()}
            return {"ok": True, "size": len(data), "data": base64.b64encode(data[q["offset"]:q["offset"] + (256 << 10)]).decode()}
        if cmd == "bot-chat":
            unread.pop(room, None)
            now_work = work.get(room, [])
            if guest: now_work = [{"bot": w["bot"], "state": "owner", "text": "Alex"} if w["state"] == "waiting" else w for w in now_work]
            version = f"{n}-{len(lines)}-{room}-{thread}"
            if q.get("since") == version: return {"ok": True, "unchanged": True, "version": version}
            return {"ok": True, "version": version, "messages": lines, "more": False, "sessions": [],
                    "bots": faces if room == team else [f for f in faces if f["id"] == room], "work": [] if thread else now_work}
        n += 1
        if cmd == "bot-post":
            # Sent again after a lost answer: said once.
            if any(m["id"] == q.get("id") for m in lines): return {"ok": True}
            lines.append(say(q.get("id") or new(), q["text"], now - time.time()))
            if not thread: work[room] = [{"bot": helper if room == helper else scout, "state": "working"}]
            replies.append((time.time() + 3, room, thread))
        elif cmd == "bot-answer":
            work[room] = []
            lines.append(say(new(), "Done, both are gone." if q["allow"] else "Left them alone.", now - time.time(), bot=helper, name="Harbor"))
        elif cmd == "bot-stop":
            work[room] = []
            replies.clear()
            lines.append(say(new(), "Stopped.", now - time.time(), notice=True))
        return {"ok": True}
    replies = []
    # Corral is closed there while this file is there.
    closed = os.path.join(os.path.dirname(os.path.dirname(sock_path)), "closed")
    def opened():
        app = Client(sock_path)
        app.request({"t": "hello", "client": "app"})
        app.request({"t": "subscribe"})
        app.s.settimeout(0.5)
        return app
    app = opened()
    while True:
        if os.path.exists(closed):
            app.s.close()
            while os.path.exists(closed): time.sleep(0.2)
            app = opened()
        for r in [r for r in replies if r[0] < time.time()]:
            replies.remove(r)
            n += 1
            work[r[1]] = []
            (threads[r[2]] if r[2] else rooms[r[1]]).append(say(new(), "On it.", now - time.time(), bot=scout, name="Scout"))
        while len(app.buf) >= 4 and len(app.buf) >= 4 + struct.unpack(">I", app.buf[:4])[0]:
            size = struct.unpack(">I", app.buf[:4])[0]
            kind, body = app.buf[4], app.buf[5:4 + size]
            app.buf = app.buf[4 + size:]
            m = json.loads(body) if kind == 1 else {}
            if m.get("t") == "phone":
                p = json.dumps({"t": "phoneReply", "phone": m["phone"], "reply": answer(m["request"], m.get("reach") == "chats")}).encode()
                app.s.sendall(struct.pack(">I", len(p) + 1) + b"\x01" + p)
        try: chunk = app.s.recv(65536)
        except socket.timeout: continue
        if not chunk: return
        app.buf += chunk

# Until the sandbox's server ends, in the background.
if profile == "mac" and os.fork() == 0:
    os.setsid()
    null = os.open(os.devnull, os.O_RDWR)
    for fd in (0, 1, 2): os.dup2(null, fd)
    try: bots_app()
    finally: os._exit(0)
time.sleep(0.5)
print(f"{len(metas)} demo sessions")
