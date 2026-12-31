"""Exercise the bundle/release contract without Docker, Swift or a signing identity."""
import contextlib
import io
import os
from pathlib import Path
import plistlib
import runpy
import tempfile
import unittest
import unittest.mock

assets = runpy.run_path(str(Path(__file__).with_name('linux-assets.py')))
run = assets['run']


class Packaging(unittest.TestCase):
    def setUp(self):
        here = Path.cwd()
        temp = tempfile.TemporaryDirectory(dir=here)
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, here)
        os.chdir(temp.name)
        self.app = Path('custom-dist/Corral.app')
        self.res = self.app / 'Contents/Resources'
        self.res.mkdir(parents=True)
        (self.res.parent / 'Info.plist').write_bytes(plistlib.dumps(dict(CFBundleVersion='7', CFBundleShortVersionString='1.2')))
        for p in ('Package.swift', 'Package.resolved', 'scripts/build-linux.sh', 'patches/ghostty-corral.patch',
                  'vendor/ghostty/include/ghostty/vt.h', *(f'Sources/{t}/src' for t in
                  ('corral-hook', 'corral-server', 'CorralCore', 'CorralWire', 'CorralSys', 'CorralNative', 'CorralServer'))):
            self.file(p)
        for name in ('zsh/.zshenv', 'zsh/ghostty-integration', 'bash/ghostty.bash',
                     'fish/vendor_conf.d/ghostty-shell-integration.fish'):
            self.file(self.res / 'ghostty/shell-integration' / name)
        for name in ('78/xterm-ghostty', '67/ghostty'):
            self.file(self.res / 'terminfo' / name)
        for arch, machine in assets['MACHINES'].items():
            self.file(f'vendor/ghostty-out-linux-{arch}/lib/libghostty-vt.a')
            for name in assets['PROGRAMS']:
                header = b'\x7fELF\x02\x01\x01' + bytes(9) + b'\x03\0' + machine.to_bytes(2, 'little') + bytes(44)
                self.file(f'dist/linux-{arch}/{name}', header).chmod(0o755)

    def file(self, name, data=b'ok'):
        p = Path(name)
        p.parent.mkdir(parents=True, exist_ok=True)
        p.write_bytes(data)
        return p

    def test_developer_builds_carry_their_servers(self):
        run('developer', self.app)
        for arch in assets['MACHINES']:
            name = f'Corral-linux-{arch}.tar.gz'
            self.assertEqual((self.res / 'linux-servers' / name).read_bytes(), (self.app.parent / name).read_bytes())
            self.assertTrue(assets['fresh'](arch))
        later = Path('dist/linux-aarch64/corral-hook').stat().st_mtime + 60
        os.utime('Package.resolved', (later, later))
        self.assertTrue(assets['fresh']('aarch64'))
        with self.assertRaisesRegex(ValueError, 'pins only'):
            run('check', self.app)
        self.release()
        self.assertFalse((self.res / 'linux-servers').exists())
        os.utime('dist/linux-aarch64/corral-hook', (1, 1))
        self.assertFalse(assets['fresh']('aarch64'))

    def release(self):
        # The leak scan is another script's.
        with unittest.mock.patch('subprocess.run'):
            run('release', self.app)

    def test_pins_manifest_arch_and_size(self):
        self.release()
        run('check', self.app)
        archive = self.app.parent / 'Corral-linux-x86_64.tar.gz'
        with self.assertRaisesRegex(ValueError, 'wrong bin/VERSION'):
            assets['inspect'](archive, 'x86_64', {'build': 8, 'version': '1.2'})
        with self.assertRaisesRegex(ValueError, 'expected aarch64'):
            assets['inspect'](archive, 'aarch64', {'build': 7, 'version': '1.2'})
        with archive.open('ab') as f:
            f.write(b'changed')
        with self.assertRaisesRegex(ValueError, 'signed pin'):
            run('check', self.app)
        with (self.res / 'unexpected').open('wb') as f:
            f.truncate(64 * assets['MIB'])
        with self.assertRaisesRegex(ValueError, 'app exceeds'):
            run('check', self.app)

    def test_unusable_builds(self):
        run('developer', self.app)
        binary = Path('dist/linux-aarch64/corral-hook')
        os.utime(binary, (1, 1))
        for reason in ('stale', 'expected aarch64', 'No such file'):
            with self.subTest(reason=reason):
                with self.assertRaisesRegex((ValueError, OSError), reason):
                    run('release', self.app)
                with contextlib.redirect_stderr(io.StringIO()) as warning:
                    run('developer', self.app)
                self.assertIn(reason, warning.getvalue())
                self.assertFalse((self.res / 'linux-aarch64.sha256').exists())
            if reason == 'stale':
                binary.write_bytes(Path('dist/linux-x86_64/corral-hook').read_bytes())
            elif reason == 'expected aarch64':
                binary.unlink()


if __name__ == '__main__':
    unittest.main()
