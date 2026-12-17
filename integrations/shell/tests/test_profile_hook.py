"""Synthetic profile edits and real Bash startup execution, never owner files."""
import codecs
import importlib.util
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent.parent
spec = importlib.util.spec_from_file_location('profile_hook', HERE / 'profile_hook.py')
hook = importlib.util.module_from_spec(spec)
spec.loader.exec_module(hook)


class ProfileEdit(unittest.TestCase):
    def test_byte_exact_round_trip(self):
        for kind, raw, path in (
                ('powershell', b'Write-Host test\r\n# \xe9', r"C:\owner's folder\start.ps1"),
                ('powershell', codecs.BOM_UTF8 + '# hello \u00e9\n'.encode(), r'C:\work\start.ps1'),
                ('powershell', codecs.BOM_UTF16_LE + '# \u03a9\r\n'.encode('utf-16-le'), r'C:\work\start.ps1'),
                ('powershell', codecs.BOM_UTF16_BE + '# \u03a9\r\n'.encode('utf-16-be'), r'C:\work\start.ps1'),
                ('bash', b'# user setup\nexport X=1', "/home/owner's folder/start.bash"),
                ('bash', b'', '/home/test/start.bash')):
            with self.subTest(kind=kind, raw=raw):
                changed = hook.edit(raw, kind, path)
                self.assertEqual(hook.edit(changed, kind, path), changed)
                self.assertEqual(hook.edit(changed, kind, path, True), raw)
                self.assertEqual(hook.edit(raw, kind, path, True), raw)

    def test_preserve_code_added_after_hook(self):
        raw = b'# original\n'
        path = '/home/test/start.bash'
        changed = hook.edit(raw, 'bash', path) + b'export EXTRA=1\n'
        self.assertEqual(hook.edit(changed, 'bash', path, True), raw + b'export EXTRA=1\n')

    def test_refuse_edited_or_duplicate_block(self):
        path = '/home/test/start.bash'
        changed = hook.edit(b'', 'bash', path)
        for invalid in (changed + changed, changed.replace(b'case $-', b'case "$-"'),
                        hook.START.encode(), hook.END.encode()):
            for remove in (True, False):
                with self.assertRaises(ValueError):
                    hook.edit(invalid, 'bash', path, remove)

    def test_refuse_unsupported_encoding_and_path(self):
        for raw in (codecs.BOM_UTF32_LE + b'\0\0\0\0', b'x\0y'):
            with self.assertRaises(ValueError):
                hook.edit(raw, 'powershell', r'C:\work\start.ps1')
        with self.assertRaises(ValueError):
            hook.edit(codecs.BOM_UTF8 + b'# test', 'bash', '/home/test/start.bash')
        with self.assertRaises(ValueError):
            hook.edit(b'', 'bash', '/home/test/start\nbash')
        with self.assertRaises(ValueError):
            hook.edit(b'x' * (hook.MAX_BYTES + 1), 'bash', '/home/test/start.bash')

    def test_plan_all_before_writing(self):
        with tempfile.TemporaryDirectory() as d:
            first, second = Path(d) / 'first', Path(d) / 'second'
            first.write_bytes(b'# first\n')
            second.write_bytes(hook.START.encode())
            with self.assertRaises(ValueError):
                hook.plan([first, second], 'bash', '/home/test/start.bash', False)
            self.assertEqual(first.read_bytes(), b'# first\n')

    def test_write_and_remove_preserves_unrelated_bytes(self):
        with tempfile.TemporaryDirectory() as d:
            profile = Path(d) / 'profile'
            original = b'# owner\n'
            profile.write_bytes(original)
            if os.name != 'nt':
                profile.chmod(0o640)
            for remove in (False, True):
                changes = hook.plan([profile], 'powershell', r'C:\work\start.ps1', remove)
                self.assertEqual(len(changes), 1)
                hook.apply_change(*changes[0])
                if os.name != 'nt':
                    self.assertEqual(profile.stat().st_mode & 0o777, 0o640)
            self.assertEqual(profile.read_bytes(), original)

    def test_create_missing_profile_and_directory(self):
        with tempfile.TemporaryDirectory() as d:
            profile = Path(d) / 'new' / 'profile'
            changes = hook.plan([profile], 'powershell', r'C:\work\start.ps1', False)
            hook.apply_change(*changes[0])
            self.assertIn(hook.START.encode(), profile.read_bytes())
            self.assertFalse(hook.plan([profile], 'powershell', r'C:\work\start.ps1', False))

    def test_concurrent_edit_refused(self):
        with tempfile.TemporaryDirectory() as d:
            profile = Path(d) / 'profile'
            profile.write_bytes(b'# initial')
            changes = hook.plan([profile], 'bash', '/home/test/start.bash', False)
            profile.write_bytes(b'# user changed it')
            with self.assertRaises(ValueError):
                hook.apply_change(*changes[0])
            self.assertEqual(profile.read_bytes(), b'# user changed it')

    def test_hardlink_refused(self):
        with tempfile.TemporaryDirectory() as d:
            first, second = Path(d) / 'first', Path(d) / 'second'
            first.write_bytes(b'# owner')
            try:
                os.link(first, second)
            except OSError:
                self.skipTest('filesystem does not allow hard links')
            with self.assertRaises(ValueError):
                hook.plan([second], 'bash', '/home/test/start.bash', False)
            self.assertEqual(first.read_bytes(), b'# owner')

    @unittest.skipIf(os.name == 'nt', 'symlink fixture requires ordinary Linux permissions')
    def test_symlink_and_linked_parent_refused(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            original, link = base / 'original', base / 'link'
            original.write_bytes(b'# owner')
            link.symlink_to(original)
            with self.assertRaises(ValueError):
                hook.plan([link], 'bash', '/home/test/start.bash', False)
            (base / 'directory').mkdir()
            (base / 'alias').symlink_to(base / 'directory', target_is_directory=True)
            with self.assertRaises(ValueError):
                hook.plan([base / 'alias' / 'profile'], 'bash', '/home/test/start.bash', False)
            self.assertEqual(original.read_bytes(), b'# owner')

    def test_login_selection_does_not_shadow_profile(self):
        with tempfile.TemporaryDirectory() as d:
            home = Path(d)
            self.assertEqual(hook.bash_profiles(home), [home / '.bashrc', home / '.profile'])
            (home / '.profile').touch()
            self.assertEqual(hook.bash_profiles(home), [home / '.bashrc', home / '.profile'])
            (home / '.bash_login').touch()
            self.assertEqual(hook.bash_profiles(home), [home / '.bashrc', home / '.bash_login'])
            self.assertIn(home / '.profile', hook.bash_profiles(home, True))


@unittest.skipIf(os.name == 'nt', 'real Bash fixture runs in Linux')
class BashStartup(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='jarvis-profile-', dir=Path.home())
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.rc = self.base / 'rc'
        self.profile = self.base / 'recording'
        self.profile.mkdir()
        (self.profile / 'profile.json').write_text('{}')
        self.publisher = self.base / 'publisher'
        self.publisher.touch()
        self.bin = self.base / 'bin'
        self.bin.mkdir()
        (self.bin / 'wslpath').write_text('#!/bin/bash\nprintf "%s\\n" "$2"\n')
        (self.bin / 'powershell.exe').write_text(
            '#!/bin/bash\nprintf x >> "$MOCK_CALLS"\n'
            'if [[ ${MOCK_FAIL:-} == 1 ]]; then exit 1; fi\n'
            'printf "%s\\r\\n" "$MOCK_PROFILE" "C:\\fixture\\profile" "$MOCK_PUBLISHER"\n')
        for file in self.bin.iterdir():
            file.chmod(0o700)
        self.calls = self.base / 'calls'
        self.env = dict(os.environ, WSL_DISTRO_NAME='fixture-distro',
                        PATH=str(self.bin) + ':' + os.environ['PATH'],
                        MOCK_CALLS=str(self.calls), MOCK_PROFILE=str(self.profile), MOCK_PUBLISHER=str(self.publisher))
        startup = str(HERE.parent / 'bash' / 'jarvis-startup.bash')
        self.rc.write_bytes(hook.edit(b'# owner startup\n', 'bash', startup))

    def run_bash(self, args, **env):
        return subprocess.run(['/bin/bash', '--noprofile', '--rcfile', str(self.rc)] + args,
                              env=dict(self.env, **env), cwd=self.base, input='', text=True,
                              capture_output=True, timeout=15)

    def test_actual_interactive_startup_and_duplicate_guard(self):
        result = self.run_bash(['-ic', 'source "$1"; [[ $_jarvis_tools_active == 1 ]]; '
                                'printf "%s" "$_jarvis_tools_publisher"', 'fixture', str(self.rc)])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, str(self.publisher))
        self.assertEqual(self.calls.read_text(), 'x')

    def test_new_shell_resolves_current_publisher(self):
        for name in ('second', 'third'):
            publisher = self.base / name
            publisher.touch()
            result = self.run_bash(['-ic', 'printf "%s" "$_jarvis_tools_publisher"'], MOCK_PUBLISHER=str(publisher))
            self.assertEqual(result.stdout, str(publisher))
        self.assertEqual(self.calls.read_text(), 'xx')

    def test_noninteractive_source_does_not_activate(self):
        result = self.run_bash(['-c', 'source "$1"; printf "%s" "${_jarvis_tools_active:-0}"', 'fixture', str(self.rc)])
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, '0')
        self.assertFalse(self.calls.exists())

    def test_posix_login_profile_guard(self):
        result = subprocess.run(['/bin/sh', '-c', '. "$1"; printf ok', 'fixture', str(self.rc)],
                                env=self.env, cwd=self.base, capture_output=True, text=True, timeout=10)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'ok')
        self.assertFalse(self.calls.exists())

    def test_resolver_failure_does_not_break_shell(self):
        result = self.run_bash(['-ic', 'printf "%s" "${_jarvis_tools_active:-0}"'], MOCK_FAIL='1')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, '0')
        self.assertIn('startup observation unavailable', result.stderr)


if __name__ == '__main__':
    unittest.main()
