"""Exercise real release archives through the stdio transport, offline with already-cached build images."""
import base64
import hashlib
import json
from pathlib import Path
import struct
import subprocess
import uuid

ROOT = Path(__file__).resolve().parents[1]
for arch, platform, digest in [
    ('aarch64','arm64','6289c5303f8dfb894828fcdd004056201e2a4bc8643d17967ae17b95645f2537'),
    ('x86_64','amd64','6257929ee2aa73b6a2dbfffb0518522964194fb9885455c131c4aaafcb805a17')]:
    asset = ROOT / f'dist/Corral-linux-{arch}.tar.gz'
    pin = ROOT / f'dist/Corral.app/Contents/Resources/linux-{arch}.sha256'
    assert hashlib.sha256(asset.read_bytes()).hexdigest() == pin.read_text().strip()
    chan = str(uuid.uuid4()); data = bytes(range(256))*256
    def op(name, **fields): return dict(t='remote-io',channel=chan,op=name,**fields)
    put = op('put',path='/tmp/copy',leaf='copy')
    msgs = [dict(t='hello'),dict(t='subscribe'),put] + [op('write',data=base64.b64encode(data).decode())]*16 + [op('commit'),put]
    # Do not pipeline operations: commit and its following open must see ordered replies.
    cmd = ['docker','run','--pull=never','--rm','-i','--read-only','--tmpfs','/tmp:exec','--network','none','--platform','linux/'+platform,
           '-v',f'{asset}:/asset.tar.gz:ro','swift@sha256:'+digest,'sh','-ec',
           'export HOME=/tmp; cd /tmp; tar -xzf /asset.tar.gz; exec bin/corral-server stdio --socket /tmp/server.sock']
    with subprocess.Popen(cmd,stdin=subprocess.PIPE,stdout=subprocess.PIPE) as proc:
        try:
            marker = b'\0CORRAL-STDIO-1\0'; assert proc.stdout.read(len(marker)) == marker
            def request(msg):
                payload = b'\1'+json.dumps(msg).encode(); proc.stdin.write(struct.pack('>I',len(payload))+payload); proc.stdin.flush()
                n, = struct.unpack('>I',proc.stdout.read(4)); assert 1 < n <= 4 << 20
                return json.loads(proc.stdout.read(n)[1:])
            replies = [request(m) for m in msgs]; assert 'remote-io' in replies[0]['features'] and replies[1]['t']=='subscribed'
            assert all(a['ok'] for a in replies[2:-1]) and not replies[-1]['ok']
            assert request(op('get',path='/tmp/copy'))['ok']
            copied = bytearray()
            while len(copied) <= 1048576:
                chunk = base64.b64decode(request(op('read'))['data']); copied.extend(chunk)
                if not chunk: break
            assert copied == data*16
        finally: proc.stdin.close(); proc.wait(timeout=15)
    print(arch, 'verified packaged server: stdio, upload/download 1 MiB, overwrite refusal passed.')
