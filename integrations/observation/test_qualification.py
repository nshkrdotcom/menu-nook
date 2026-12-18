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
import xml.etree.ElementTree as ET

import importlib.util

_spec = importlib.util.spec_from_file_location("qualification", Path(__file__).with_name("qualification.py"))
q = importlib.util.module_from_spec(_spec)
_spec.loader.exec_module(q)


def payload(body):
    return {'resourceLogs': [{'scopeLogs': [{'logRecords': [{'body': body}]}]}]}


def native_xml(channel, kind, record, fields):
    root = ET.Element('Event', xmlns=q.WINDOWS_EVENT_NS['w'])
    system = ET.SubElement(root, 'System')
    for name, value in [('EventID', kind), ('EventRecordID', record), ('Channel', channel)]:
        ET.SubElement(system, name).text = str(value)
    data = ET.SubElement(root, 'EventData')
    for name, value in fields.items():
        ET.SubElement(data, 'Data', Name=name).text = value
    return ET.tostring(root, encoding='unicode')



class QualificationTests(unittest.TestCase):
    def test_pins(self):
        self.assertEqual(q.asset_name('otel', True), 'otelcol-contrib_0.167.0_windows_amd64.tar.gz')
        self.assertEqual(q.asset_name('tetragon', False), 'tetragon-v1.8.0-amd64.tar.gz')
        with self.assertRaises(q.QualificationError):
            q.asset_name('tetragon', True)

    def test_pinned_cache_does_not_need_network(self):
        with tempfile.TemporaryDirectory() as d:
            root = Path(d)
            path = root / q.asset_name('otel', True)
            path.write_bytes(b'fixture-cache')
            with mock.patch.dict(q.PIN_DIGESTS, {('otel', True): q.sha256(path)}), \
                 mock.patch.object(q, 'request', side_effect=AssertionError('unexpected network request')), \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(q.download('otel', root, True), (path, q.sha256(path)))
                path.write_bytes(b'changed')
                with self.assertRaises(q.QualificationError):
                    q.download('otel', root, True)

    def test_fixture_ids(self):
        ident = 'a' * 32
        value = {'kvlistValue': {'values': [{'key': 'fixture_id', 'value': {'stringValue': ident}}]}}
        self.assertEqual(q.fixture_ids(payload(value)), [ident])
        with self.assertRaises(q.QualificationError):
            q.fixture_ids(payload({'stringValue': '{"fixture_id":"bad"}'}))

    def test_event_ids(self):
        # Native Windows Event XML from the documented namespace, with escaped
        # field values and an unrelated field that must not affect the identity.
        image = r'C:\fixture & work\fixture.exe'
        raw = native_xml(q.SYSMON_CHANNEL, 1, 123, {'Image': image, 'CommandLine': 'PRIVATE_MARKER'})
        p = payload({'stringValue': raw})
        self.assertEqual(q.event_ids(p, image.upper()), ['microsoft-windows-sysmon/operational:123'])
        with self.assertRaises(q.QualificationError):
            q.event_ids(p, r'C:\other.exe')
        with self.assertRaises(q.QualificationError):
            q.event_ids(payload({'stringValue': native_xml(q.SYSMON_CHANNEL, 11, 123, {'Image': image})}), image)
        for malformed in ('{"event_id":1}', '<Event/>', '<!DOCTYPE Event><Event/>', '<broken>'):
            with self.assertRaises(q.QualificationError):
                q.event_ids(payload({'stringValue': malformed}), image)
        with self.assertRaises(q.QualificationError):
            q.event_ids(payload({'kvlistValue': {'values': []}}), image)

    def test_query_only_receivers_and_channel_identity(self):
        import xml.etree.ElementTree as ET
        image = 'C:\\fixture\\jarvis-fixture-' + 'a' * 32 + '.exe'
        receivers, expected = q.windows_event_receivers(image, ['123', '124'], '123')
        self.assertEqual(expected, {'microsoft-windows-sysmon/operational:123',
                                   'microsoft-windows-sysmon/operational:124', 'security:123'})
        self.assertEqual(len(receivers), 2)
        for name, receiver in receivers.items():
            self.assertNotIn('channel', receiver)
            self.assertIn('storage', receiver)
            self.assertIs(receiver['raw'], True)
            self.assertNotIn('event_data_format', receiver)
            selection = ET.fromstring(receiver['query']).find('./Query/Select')
            self.assertIn(image, selection.text)
            self.assertIn('EventRecordID=123', selection.text)
            if name.endswith('/exit'):
                self.assertEqual(selection.attrib['Path'], 'Security')
                self.assertIn('EventID=4689', selection.text)
            else:
                self.assertEqual(selection.attrib['Path'], q.SYSMON_CHANNEL)
        for status in ('0x25', '37'):
            raw = native_xml('Security', 4689, 123, {'ProcessName': image, 'Status': status})
            self.assertEqual(q.event_ids(payload({'stringValue': raw}), image), ['security:123'])
        raw = native_xml('Security', 4689, 123, {'ProcessName': image, 'Status': '0x0'})
        with self.assertRaises(q.QualificationError):
            q.event_ids(payload({'stringValue': raw}), image)
        with self.assertRaises(q.QualificationError):
            q.windows_event_receivers(image, ['123', '123'])
        with self.assertRaises(q.QualificationError):
            q.windows_event_receivers(image, ['123', '124'], '123 or 1=1')

    def test_native_receiver_accepts_exact_xml_and_rejects_wrong_image(self):
        image = r'C:\fixture.exe'
        ident = 'security:123'
        with tempfile.TemporaryDirectory() as d:
            server = q.Receiver(Path(d) / 'test.sqlite3', {ident}, lambda p: q.event_ids(p, image))
            thread = threading.Thread(target=server.serve_forever, daemon=True)
            thread.start()
            def send(fields):
                raw = native_xml('Security', 4689, 123, fields)
                body = json.dumps(payload({'stringValue': raw}))
                conn = http.client.HTTPConnection('127.0.0.1', server.server_port, timeout=5)
                try:
                    conn.request('POST', '/v1/logs', body, {'Authorization': 'Bearer ' + server.key})
                    response = conn.getresponse()
                    response.read()
                    return response.status
                finally:
                    conn.close()
            try:
                valid = {'ProcessName': image, 'Status': '0x25'}
                self.assertEqual(send(valid), 503)
                self.assertFalse(server.error)
                server.ready = True
                with self.assertRaises(http.client.RemoteDisconnected):
                    send(valid)
                self.assertEqual(server.accepted(), {ident})
                self.assertEqual(send(valid), 200)
                self.assertEqual(server.duplicates, 1)
                self.assertEqual(send({'ProcessName': 'PRIVATE_MARKER', 'Status': '0x25'}), 400)
                self.assertTrue(server.error)
                self.assertEqual(server.error_reason, 'non-fixture Security event')
            finally:
                server.shutdown()
                server.server_close()
                thread.join(timeout=5)

    def test_tetragon_native_identity_not_local_pid(self):
        marker = 'jarvis-run-' + 'a' * 32
        p = {'pid': 7812, 'exec_id': 'source-execution', 'binary': '/fixture/probe',
             'cwd': '/fixture/', 'arguments': '--noprofile -c "exit 37" ' + marker,
             'parent_exec_id': 'parent'}
        # Another process may use the same host PID later. Even an earlier
        # unrelated exit with that PID cannot satisfy the stable-ID join.
        other = dict(p, exec_id='unrelated', arguments='unrelated')
        a = {'process': p}
        b = {'process': dict(p, arguments=''), 'status': 37}
        records = [{'process_exit': {'process': other, 'status': 37}}, {'process_exec': a}]
        self.assertIsNone(q.tetragon_pair(records, marker, '/fixture/probe', '/fixture', 37))
        self.assertIsNone(q.tetragon_pair(records, marker[:-1] + 'b', '/fixture/probe', '/fixture', 37))
        # Out-of-order arrival is allowed; the same native execution ID is required.
        records.insert(0, {'process_exit': b})
        self.assertEqual(q.tetragon_pair(records, marker, '/fixture/probe', '/fixture', 37), (a, b))
        with self.assertRaises(q.QualificationError):
            q.tetragon_pair(records, marker, '/fixture/probe', '/fixture', 1)
        b.pop('status')
        self.assertEqual(q.tetragon_pair(records, marker, '/fixture/probe', '/fixture', 0), (a, b))
        b['signal'] = 'SIGTERM'
        self.assertEqual(q.tetragon_pair(records, marker, '/fixture/probe', '/fixture', sig='SIGTERM'), (a, b))
        with self.assertRaises(q.QualificationError):
            q.tetragon_pair(records, marker, '/fixture/probe', '/fixture', 0)
        b['process']['pid'] = 112
        with self.assertRaises(q.QualificationError):
            q.tetragon_pair(records, marker, '/fixture/probe', '/fixture', sig='SIGTERM')

    def test_collector_diagnostics_no_raw_content(self):
        with tempfile.TemporaryDirectory() as d:
            file = Path(d) / 'error.log'
            file.write_text('either channel or query must be set, but not both PRIVATE_MARKER')
            out = io.StringIO()
            with contextlib.redirect_stdout(out):
                q.collector_diagnostics(file)
            self.assertIn('channel-query-conflict', out.getvalue())
            self.assertNotIn('PRIVATE_MARKER', out.getvalue())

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
