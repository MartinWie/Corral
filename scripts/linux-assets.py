"""Package Linux host installs beside the app. Only their SHA-256 pins go inside; a developer build, which no
GitHub release has the archives of, carries them too. `fresh <arch>` tells whether dist/linux-<arch> is current."""
import argparse
import gzip
import hashlib
import io
import json
import os
from pathlib import Path
import plistlib
import shutil
import subprocess
import sys
import tarfile
import tempfile

MACHINES = {'aarch64': 183, 'x86_64': 62}
PROGRAMS = ('corral-server', 'corral-hook')
SHELL = 'share/ghostty/shell-integration/'
TERM = 'share/terminfo/'
MIB = 1024 * 1024


def require(ok, message):
    if not ok:
        raise ValueError(message)


def elf(header, arch):
    require(len(header) >= 64 and header[:7] == b'\x7fELF\x02\x01\x01' and
            int.from_bytes(header[16:18], 'little') in (2, 3) and
            int.from_bytes(header[18:20], 'little') == MACHINES[arch], f'expected {arch} ELF executable')


def fresh_inputs(arch):
    # Not Package.resolved: Linux resolves no packages, and the Mac build beside it may rewrite the file.
    files = [Path(p) for p in ('Package.swift', 'scripts/build-linux.sh',
                               'patches/ghostty-corral.patch', f'vendor/ghostty-out-linux-{arch}/lib/libghostty-vt.a')]
    roots = [Path('Sources') / t for t in (*PROGRAMS, 'CorralServer', 'CorralCore', 'CorralWire', 'CorralSys', 'CorralNative')]
    roots.append(Path('vendor/ghostty/include/ghostty'))
    for root in roots:
        files.append(root)
        files.extend(root.rglob('*'))
    return max(p.stat().st_mtime_ns for p in files)


def fresh(arch):
    newest = fresh_inputs(arch)
    return all((Path(f'dist/linux-{arch}') / p).stat().st_mtime_ns >= newest for p in PROGRAMS)


def payload(resources, arch, manifest):
    # Values are bytes or a path; never archive filesystem metadata or symlinks.
    files = {'bin/VERSION': json.dumps(manifest).encode()}
    newest = fresh_inputs(arch)
    for name in PROGRAMS:
        p = Path(f'dist/linux-{arch}') / name
        require(p.stat().st_mtime_ns >= newest, f'{p} is stale')
        require(os.access(p, os.X_OK), f'{p} not executable')
        with p.open('rb') as f:
            elf(f.read(64), arch)
        files['bin/' + name] = p
    base = resources / 'ghostty/shell-integration'
    for p in base.rglob('*'):
        if p.is_file():
            require(not p.is_symlink(), f'unexpected symlink: {p}')
            files[SHELL + p.relative_to(base).as_posix()] = p
    for d, name in [('78', 'xterm-ghostty'), ('67', 'ghostty')]:
        for key in (d, name[0]):
            files[TERM + key + '/' + name] = resources / 'terminfo' / d / name
    return files


def pack(dest, files):
    with dest.open('wb') as out, gzip.GzipFile(filename='', fileobj=out, mode='wb', mtime=0, compresslevel=6) as gz, \
            tarfile.open(fileobj=gz, mode='w|', format=tarfile.USTAR_FORMAT) as tar:
        for name, src in sorted(files.items()):
            entry = tarfile.TarInfo(name)
            entry.mode = 0o755 if name in {'bin/' + p for p in PROGRAMS} else 0o644
            entry.size = len(src) if isinstance(src, bytes) else src.stat().st_size
            with (io.BytesIO(src) if isinstance(src, bytes) else src.open('rb')) as f:
                tar.addfile(entry, f)


def inspect(path, arch, manifest):
    require(path.stat().st_size <= 32 * MIB, f'{path} exceeds 32 MiB')
    required = {'bin/' + p for p in (*PROGRAMS, 'VERSION')}
    required.update(SHELL + p for p in ('zsh/.zshenv', 'zsh/ghostty-integration', 'bash/ghostty.bash',
                                         'fish/vendor_conf.d/ghostty-shell-integration.fish'))
    terms = {TERM + d + '/' + n for d, n in [('78', 'xterm-ghostty'), ('x', 'xterm-ghostty'),
                                              ('67', 'ghostty'), ('g', 'ghostty')]}
    seen = set()
    total = 0
    with tarfile.open(path, 'r|gz') as tar:
        for e in tar:
            name = e.name
            require(e.isfile() and name not in seen and not {'', '.', '..'}.intersection(name.split('/'))
                    and (name in required | terms or name.startswith(SHELL)), f'invalid member: {name}')
            seen.add(name)
            total += e.size
            require(e.size > 0 and total <= 100 * MIB, 'invalid payload size')
            if name in {'bin/' + p for p in PROGRAMS}:
                require(e.mode == 0o755, f'{name} not executable')
                elf(tar.extractfile(e).read(64), arch)
            elif name == 'bin/VERSION':
                require(e.size < 1024 and json.load(tar.extractfile(e)) == manifest, 'wrong bin/VERSION')
    require(required | terms <= seen, f'missing members: {(required | terms) - seen}')


def run(mode, app):
    resources = app / 'Contents/Resources'
    info = plistlib.loads((app / 'Contents/Info.plist').read_bytes())
    manifest = dict(build=int(info['CFBundleVersion']), version=info['CFBundleShortVersionString'])
    if mode == 'check':
        require(sum(p.stat().st_size for p in app.rglob('*') if not p.is_symlink() and p.is_file()) <= 64 * MIB,
                'Corral.app exceeds 64 MiB (embedded host payload?)')
        require({p.name for p in resources.glob('linux-*')} == {f'linux-{a}.sha256' for a in MACHINES},
                'app must contain Linux pins only')
    inside = resources / 'linux-servers'
    if mode != 'check':
        shutil.rmtree(inside, ignore_errors=True)
    for arch in MACHINES:
        dest = app.parent / f'Corral-linux-{arch}.tar.gz'
        pin = resources / f'linux-{arch}.sha256'
        if mode == 'check':
            require(dest.stat().st_size <= 32 * MIB, f'{dest} exceeds 32 MiB')
            digest = hashlib.sha256(dest.read_bytes()).hexdigest().encode()
            require(pin.read_bytes() in (digest, digest + b'\n'), f'{dest} does not match signed pin')
            inspect(dest, arch, manifest)
            continue
        pin.unlink(missing_ok=True)
        try:
            files = payload(resources, arch, manifest)
            if mode == 'release':
                subprocess.run(['scripts/leak-scan.py', '--skip-xattrs', *(str(files['bin/' + p]) for p in PROGRAMS)], check=True)
            with tempfile.TemporaryDirectory(dir=dest.parent) as temp:
                tmp = Path(temp) / dest.name
                pack(tmp, files)
                inspect(tmp, arch, manifest)
                digest = hashlib.sha256(tmp.read_bytes()).hexdigest()
                tmp.replace(dest)
                pin.write_text(digest + '\n')
            if mode == 'developer':
                inside.mkdir(exist_ok=True)
                shutil.copyfile(dest, inside / dest.name)
        except (ValueError, OSError, tarfile.TarError) as exc:
            if mode != 'developer':
                raise
            print(f'warning: no {arch} Linux pin: {exc}; run ARCH={arch} scripts/build-linux.sh', file=sys.stderr)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('mode', choices=('check', 'developer', 'release', 'fresh'))
    parser.add_argument('app', type=Path, help='the app; for fresh the architecture')
    args = parser.parse_args()
    if args.mode == 'fresh':
        try:
            sys.exit(0 if fresh(str(args.app)) else 1)
        except OSError:
            sys.exit(1)
    try:
        run(args.mode, args.app)
    except (ValueError, OSError, tarfile.TarError) as error:
        sys.exit(str(error))
