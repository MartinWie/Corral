"""Opt-in real Pi lifecycle smoke test; no model call, installed hook or live Corral socket needed."""
import asyncio
import json
import os
from pathlib import Path
import shutil
import tempfile
import uuid

ROOT = Path(__file__).resolve().parents[1]
PI = shutil.which('pi') or str(Path.home() / '.pi/agent/bin/pi')

async def check(tmp):
    swift = (ROOT / 'Sources/CorralCore/Integrations.swift').read_text()
    lines = swift.split('public static let piExtension = #"""\n', 1)[1].split('\n    """#', 1)[0].splitlines()
    hook = tmp / 'corral.ts'
    hook.write_text('\n'.join(line.removeprefix('    ') for line in lines))
    fixture = tmp / 'fixture.ts'
    fixture.write_text('''export default function(pi) { pi.registerCommand("probe-corral", {description:"probe", handler:async(_,ctx)=>{
      if (!pi.getActiveTools().includes("corral_spawn_watch")) throw Error("missing Corral tool");
      await ctx.ui.confirm("Test decision", "Synthetic dialog only");
    }}); }''')
    received = asyncio.Queue()
    async def receive(reader, writer):
        try: await received.put(json.loads(await reader.readline()))
        finally: writer.close(); await writer.wait_closed()
    path = str(tmp / 's')
    server = await asyncio.start_unix_server(receive, path)
    sid = str(uuid.uuid4())
    env = dict(os.environ, CORRAL_SESSION=sid, CORRAL_SURFACE_ID=sid, CORRAL_SOCKET=path,
               PI_CODING_AGENT_DIR=str(tmp / 'pi'), PI_OFFLINE='1', PI_SKIP_VERSION_CHECK='1')
    try:
        p = await asyncio.create_subprocess_exec(PI, '--no-session','--no-extensions','--no-mcp','--no-skills',
            '--no-prompt-templates','--mode','rpc','-e',str(hook),'-e',str(fixture),env=env,cwd=tmp,
            stdin=asyncio.subprocess.PIPE,stdout=asyncio.subprocess.PIPE,stderr=asyncio.subprocess.DEVNULL)
        try:
            assert (await received.get())['event'] == 'session_start'
            p.stdin.write(b'{"type":"prompt","message":"/probe-corral"}\n'); await p.stdin.drain()
            while True:
                raw = await p.stdout.readline()
                if not raw: raise RuntimeError('Pi exited before the dialog')
                obj = json.loads(raw)
                if obj.get('type') == 'extension_ui_request' and obj.get('method') == 'confirm': break
            start = await received.get()
            assert start['event'] == 'needs_input' and start['payload']['message'] == 'Test decision', start
            p.stdin.write((json.dumps({'type':'extension_ui_response','id':obj['id'],'confirmed':False})+'\n').encode()); await p.stdin.drain()
            assert (await received.get())['event'] == 'session_start'
        finally:
            if p.returncode is None: p.kill()
            await p.wait()
    finally: server.close(); await server.wait_closed()

if __name__ == '__main__':
    (ROOT/'dist/test').mkdir(parents=True,exist_ok=True)
    with tempfile.TemporaryDirectory(dir=ROOT/'dist/test',prefix='pi-') as tmp:
        asyncio.run(asyncio.wait_for(check(Path(tmp)),30))
    print('Real Pi: bundled tool registered, confirm reported, denial restored previous status.')
