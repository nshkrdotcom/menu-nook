"""Local tests for the test harness itself; do not claim sensor qualification."""
import http.client
import json
from pathlib import Path
import tempfile
import sqlite3
import threading
import io
import contextlib
import unittest
from unittest import mock
import zipfile

import importlib.util

_spec = importlib.util.spec_from_file_location("qualification", Path(__file__).with_name("qualification.py"))
q = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(q)


def payload(body):
    return {'resourceLogs': [{'scopeLogs': [{'logRecords': [{'body': body}]}]}]}


class QualificationTests(unittest.TestCase):
    def test_pins(self):
        self.assertEqual(q.asset_name('otel', True), 'otelcol-contrib_0.167.0_windows_amd64.tar.gz')
        self.assertEqual(q.asset_name('tetragon', False), 'tetragon-v1.8.0-amd64.tar.gz')
        with self.assertRaises(q.QualificationError):
            q.asset_name('tetragon', True)

    def test_fixture_ids(self):
        ident = 'a' * 32
        value = {'kvlistValue': {'values': [{'key': 'fixture_id', 'value': {'stringValue': ident}}]}}
        self.assertEqual(q.fixture_ids(payload(value)), [ident])
        with self.assertRaises(q.QualificationError):
            q.fixture_ids(payload({'stringValue': '{"fixture_id":"bad"}'}))

    def test_event_ids(self):
        body = {'channel': 'Microsoft-Windows-Sysmon/Operational', 'event_id': {'id': 1},
                'event_data': {'Image': 'C:\\fixture.exe'}, 'record_id': 123}
        p = payload({'stringValue': json.dumps(body)})
        self.assertEqual(q.event_ids(p, 'c:\\FIXTURE.EXE'), ['123'])
        with self.assertRaises(q.QualificationError):
            q.event_ids(p, 'C:\\other.exe')
        body['event_id']['id'] = 11
        with self.assertRaises(q.QualificationError):
            q.event_ids(payload({'stringValue': json.dumps(body)}), 'C:\\fixture.exe')

    def test_path_tags(self):
        e = {'tags': [{'kind': 'source', 'source': 'filesystem'}, {'kind': 'fs', 'simple': 'rename'},
                      {'kind': 'path', 'absolute': '/fixture/a'}, {'kind': 'path', 'absolute': '/fixture/b'}]}
        self.assertEqual(q.path_tags(e), (['rename'], ['/fixture/a', '/fixture/b']))

    def test_watchexec_structured_renames(self):
        for mode in ('From', 'To', 'Both', 'Any', 'Other'):
            event = {'tags': [{'kind': 'path', 'absolute': '/fixture/a.txt'},
                              {'kind': 'fs', 'simple': 'modify', 'full': f'Modify(Name({mode}))'}]}
            self.assertEqual(q.path_tags(event), (['rename'], ['/fixture/a.txt']))
        event['tags'][1]['full'] = 'Modify(Data(Content))'
        self.assertEqual(q.path_tags(event)[0], ['modify'])

    def test_readiness_retains_delayed_probe(self):
        # Fake time advances without sleeping: the first pair is emitted only
        # after several other probes, and must not be forgotten.
        now = [0.0]
        probes = []
        def probe():
            probes.append(len(probes) + 1)
            return probes[-1]
        def match(pid):
            return pid == 1 and now[0] >= 8
        with mock.patch.object(q.time, 'monotonic', side_effect=lambda: now[0]), \
             mock.patch.object(q.time, 'sleep', side_effect=lambda n: now.__setitem__(0, now[0] + n)):
            self.assertEqual(q.wait_for_lifecycle(probe, match, lambda: True, timeout=12), 1)
        self.assertGreaterEqual(len(probes), 3)

    def test_tetragon_diagnostics_never_print_content(self):
        with tempfile.TemporaryDirectory() as d:
            base = Path(d)
            (base / 'events.jsonl').write_text(json.dumps({'process_exec': {'process': {'pid': 4, 'arguments': 'PRIVATE_MARKER'}}})+'\n')
            (base / 'tetragon.stderr').write_text('failed to attach PRIVATE_MARKER\n')
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                q.tetragon_diagnostics(base, mock.Mock(poll=lambda: 1))
            self.assertIn('starts=1 exits=0', out.getvalue())
            self.assertIn('attach-or-load-failure', out.getvalue())
            self.assertNotIn('PRIVATE_MARKER', out.getvalue())

    def test_archive_rejects_escape(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            for name in ('../escape', '/etc/passwd', 'C:/escape', 'a\\escape'):
                with self.assertRaises(q.QualificationError):
                    q.archive_path(root, name)
            z = root / 'bad.zip'
            with zipfile.ZipFile(z, 'w') as f:
                f.writestr('../escape', 'bad')
            with self.assertRaises(q.QualificationError):
                q.unpack(z, root / 'out')
            self.assertFalse((root / 'escape').exists())

    def test_archive_regular_file(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            z = root / 'fixture.zip'
            with zipfile.ZipFile(z, 'w') as f:
                f.writestr('a/b.txt', 'fixture')
            q.unpack(z, root / 'out')
            self.assertEqual((root / 'out/a/b.txt').read_text(), 'fixture')

    def test_receiver_recovery_and_dedup(self):
        ident = 'a' * 32
        # Keep strong references: garbage collection must not be responsible
        # for releasing SQLite handles before TemporaryDirectory cleanup.
        connections = []
        connect = sqlite3.connect

        def tracked_connect(*args, **kwargs):
            kwargs['check_same_thread'] = False
            conn = connect(*args, **kwargs)
            connections.append(conn)
            return conn

        with tempfile.TemporaryDirectory() as d, mock.patch.object(sqlite3, 'connect', side_effect=tracked_connect):
            server = q.Receiver(Path(d) / 'test.sqlite3', {ident})
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            body = json.dumps(payload({'stringValue': json.dumps({'fixture_id': ident})}))
            def send(key=server.key):
                conn = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=5)
                try:
                    conn.request('POST', '/v1/logs', body, {'Authorization': 'Bearer ' + key})
                    return conn.getresponse().status
                finally:
                    conn.close()
            try:
                self.assertEqual(send(), 503)
                self.assertEqual(server.accepted(), set())
                server.ready = True
                with self.assertRaises(http.client.RemoteDisconnected):
                    send()
                self.assertEqual(server.accepted(), {ident})
                self.assertEqual(send(), 200)
                self.assertEqual(server.duplicates, 1)
                self.assertEqual(send('wrong'), 400)
                self.assertEqual(server.accepted(), {ident})
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=5)
                try:
                    self.assertFalse(thread.is_alive())
                    self.assertGreaterEqual(len(connections), 3)
                    for conn in connections:
                        with self.assertRaises(sqlite3.ProgrammingError):
                            conn.execute("SELECT 1")
                finally:
                    for conn in connections:
                        conn.close()


if __name__ == '__main__':
    unittest.main()
