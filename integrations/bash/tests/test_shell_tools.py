"""Synthetic producer tests; actual Windows publisher admission is separate."""
import json
import os
from pathlib import Path
import subprocess
import tempfile
import unittest

HERE = Path(__file__).resolve().parent.parent
SID = 'a' * 32
NESTED = 'b' * 32


class ShellTools(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix='jarvis-shell-test-', dir=Path.home())
        self.addCleanup(self.tmp.cleanup)
        self.base = Path(self.tmp.name)
        self.root = self.base / 'work'
        self.nested = self.root / 'nested'
        self.nested.mkdir(parents=True)
        self.outside = self.base / 'work-other'
        self.outside.mkdir()
        self.profile = self.base / 'profile'
        (self.profile / 'delivery').mkdir(parents=True)
        self.bin = self.base / 'bin'
        self.bin.mkdir()
        self.log = self.base / 'reports.jsonl'
        self.publisher = self.bin / 'publisher'
        self.publisher.write_text('#!/usr/bin/python3\n'
                                  'import json, os, sys\n'
                                  'if os.getenv("MOCK_FAIL"): sys.exit(1)\n'
                                  'row = dict(source=sys.argv[3], report=json.load(sys.stdin))\n'
                                  'with open(os.environ["MOCK_LOG"], "a") as f: f.write(json.dumps(row)+"\\n")\n')
        self.publisher.chmod(0o700)
        tool = self.bin / 'git'
        tool.write_text('#!/bin/bash\nprintf "%s|" "$1"\ncat\n'
                        'if [[ -n ${MOCK_REVOKE:-} ]]; then rm -- "$MOCK_REVOKE"; fi\n'
                        'exit "${MOCK_RC:-0}"\n')
        tool.chmod(0o700)
        self.env = dict(os.environ, WSL_DISTRO_NAME='test-distro',
                        PATH=str(self.bin) + ':' + os.environ['PATH'], MOCK_LOG=str(self.log))
        self.selections = []
        self.add_scope(self.root, SID)

    def add_scope(self, root, sid, distro='test-distro'):
        self.selections.append(dict(kind='bash', id=sid, binding='c' * 32,
                                    target=dict(environment='wsl', distribution=distro, root=str(root))))
        (self.profile / 'profile.json').write_text(json.dumps(dict(continuous_sources=self.selections)))
        (self.profile / 'delivery' / ('publication-' + sid + '.page')).write_text('{}')

    def run_shell(self, body, cwd=None, **env):
        setup = 'source "$1"\njarvis_tools_enable "$2" "C:\\test\\profile" "$3" >/dev/null\n'
        result = subprocess.run(['/bin/bash', '--noprofile', '--norc', '-uc', setup + body,
                                 'fixture', str(HERE / 'jarvis-tools.bash'), str(self.profile), str(self.publisher)],
                                cwd=cwd or self.root, env=dict(self.env, **env), input='input\n',
                                capture_output=True, text=True, timeout=25)
        return result

    def rows(self):
        return [json.loads(row) for row in self.log.read_text().splitlines()] if self.log.exists() else []

    def test_ordinary_invocation_preserves_io_and_status_without_arguments(self):
        result = self.run_shell('git "synthetic-secret-argument"; rc=$?; exit "$rc"', MOCK_RC='9')
        self.assertEqual(result.returncode, 9)
        self.assertEqual(result.stdout, 'synthetic-secret-argument|input\n')
        rows = self.rows()
        self.assertEqual(len(rows), 2)
        start, end = [row['report'] for row in rows]
        self.assertEqual(start['session'], end['session'])
        self.assertEqual(start['data']['run'], end['data']['run'])
        self.assertEqual(start['data']['operation'], 'start')
        self.assertEqual(end['data']['exit_code'], 9)
        self.assertEqual(set(start['data']), {'operation', 'tool', 'run'})
        self.assertEqual(set(end['data']), {'operation', 'tool', 'run', 'exit_code'})
        self.assertNotIn('synthetic-secret-argument', self.log.read_text())
        self.assertNotIn('input', self.log.read_text())

    def test_dynamic_root_and_longest_match(self):
        self.add_scope(self.nested, NESTED)
        result = self.run_shell('git first </dev/null; cd nested; git second </dev/null')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual([r['source'] for r in self.rows()], [SID, SID, NESTED, NESTED])

    def test_outside_scope_and_pause(self):
        result = self.run_shell('git outside', cwd=self.outside)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(self.rows(), [])
        (self.profile / 'guest-collection.paused').touch()
        self.assertEqual(self.run_shell('git paused').returncode, 0)
        self.assertEqual(self.rows(), [])

    def test_revocation_and_missing_capability(self):
        result = self.run_shell('git before </dev/null; rm "$2/delivery/publication-' + SID + '.page"; git after')
        self.assertEqual(result.returncode, 0)
        self.assertEqual(len(self.rows()), 2)

    def test_revoked_during_command_blocks_result(self):
        capability = self.profile / 'delivery' / ('publication-' + SID + '.page')
        result = self.run_shell('git revocation; exit "$?"', MOCK_REVOKE=str(capability), MOCK_RC='3')
        self.assertEqual(result.returncode, 3)
        self.assertEqual([r['report']['data']['operation'] for r in self.rows()], ['start'])
        self.assertIn('Jarvis: tool metadata delivery unavailable', result.stderr)

    def test_ambiguous_scope_fails_closed(self):
        self.add_scope(self.root, NESTED)
        self.assertEqual(self.run_shell('git ambiguous').returncode, 0)
        self.assertEqual(self.rows(), [])

    def test_publisher_failure_does_not_change_native_status(self):
        result = self.run_shell('git first </dev/null; git second; exit "$?"', MOCK_FAIL='1', MOCK_RC='7')
        self.assertEqual(result.returncode, 7)
        self.assertEqual(result.stderr.count('Jarvis: tool metadata delivery unavailable'), 1)
        self.assertEqual(self.rows(), [])

    def test_disable_does_not_remove_replacement_function(self):
        result = self.run_shell('git() { printf "owner function\\n"; }; jarvis_tools_disable >/dev/null; git')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'owner function\n')
        self.assertEqual(self.rows(), [])

    def test_disable_restores_direct_tool(self):
        result = self.run_shell('jarvis_tools_disable >/dev/null; git direct')
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'direct|input\n')
        self.assertEqual(self.rows(), [])

    def test_existing_alias_and_function_untouched(self):
        result = subprocess.run(['/bin/bash', '--noprofile', '--norc', '-uc',
                                 'shopt -s expand_aliases\nalias git="printf alias"\n'
                                 'node() { printf function; }\nsource "$1"\n'
                                 'jarvis_tools_enable "$2" dummy "$3" >/dev/null\n'
                                 'git\nnode\njarvis_tools_disable >/dev/null\n', 'fixture',
                                 str(HERE / 'jarvis-tools.bash'), str(self.profile), str(self.publisher)],
                                cwd=self.root, env=self.env, capture_output=True, text=True, timeout=20)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(result.stdout, 'aliasfunction')
        self.assertEqual(self.rows(), [])


if __name__ == '__main__':
    unittest.main()
