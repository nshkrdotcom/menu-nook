#!/usr/bin/env python3
"""Upstream qualification only. Synthetic fixtures; never reads personal configuration.

Downloads are version-pinned GitHub release assets, verified against the publisher's
release digest. This harness does not install agents or persist their services.
"""
import argparse
import contextlib
import hashlib
import http.server
import json
import os
from pathlib import Path, PurePosixPath
import platform
import re
import shutil
import signal
import sqlite3
import subprocess
import tarfile
import tempfile
import threading
import time
import urllib.request
import uuid
import zipfile
import xml.etree.ElementTree as ET

PINS = {
    'otel': ('open-telemetry/opentelemetry-collector-releases', 'v0.167.0'),
    'watchexec': ('watchexec/watchexec', 'v2.8.0'),
    'tetragon': ('cilium/tetragon', 'v1.8.0'),
}
# Published release-asset digests observed and verified at the workstation gate.
# Reusing the checked cache must not depend on another GitHub API round trip.
PIN_DIGESTS = {
    ('otel', True): 'ef35fd842f49c3627c3b252a4ff59842114753160fd97fdac877b3dc218dd51a',
    ('otel', False): 'd18d46290e760f6bdd3bed1a5d867e3431609532f429976d70082f37418872b8',
    ('watchexec', True): '0c872fc18c8e801f21614c6daf2504a5826d5c705bb67f7a583d879f5410d9ea',
    ('watchexec', False): '21839e9840ef592b4d571885ccbd692f54ae5bd4231f3caf29fcf31fa7723afe',
    ('tetragon', False): 'e88691c5f05a2a61aba58974a080603050b924c7f13ecc06f3d05172feb05f59',
}
MAX_ARCHIVE = 512 * 1024 * 1024
MAX_EXPANDED = 1024 * 1024 * 1024


class QualificationError(Exception):
    pass


def require(condition, reason):
    if not condition:
        raise QualificationError(reason)


def sha256(path):
    digest = hashlib.sha256()
    with path.open('rb') as stream:
        for block in iter(lambda: stream.read(1024 * 1024), b''):
            digest.update(block)
    return digest.hexdigest()


def asset_name(component, windows):
    if component == 'otel':
        return 'otelcol-contrib_0.167.0_' + ('windows' if windows else 'linux') + '_amd64.tar.gz'
    if component == 'watchexec':
        return 'watchexec-2.8.0-' + ('x86_64-pc-windows-msvc.zip' if windows else 'x86_64-unknown-linux-gnu.tar.xz')
    if component == 'tetragon' and not windows:
        return 'tetragon-v1.8.0-amd64.tar.gz'
    raise QualificationError('unsupported component/platform')


def request(url):
    return urllib.request.urlopen(urllib.request.Request(url, headers={
        'User-Agent': 'Menu-Nook-upstream-qualification', 'Accept': 'application/vnd.github+json'
    }), timeout=60)


def download(component, cache, windows):
    repo, tag = PINS[component]
    name = asset_name(component, windows)
    expected = PIN_DIGESTS[component, windows]
    target = cache / name
    if target.exists() or target.is_symlink():
        require(target.is_file() and not target.is_symlink(), 'invalid cache path')
        require(sha256(target) == expected, 'cached release digest mismatch')
        print(f'DEPENDENCY {component} {tag} {name} SHA256={expected} (verified cache)', flush=True)
        return target, expected
    with request(f'https://api.github.com/repos/{repo}/releases/tags/{tag}') as response:
        release = json.load(response)
    require(release.get('tag_name') == tag and not release.get('draft'), 'unexpected release')
    assets = [a for a in release['assets'] if a['name'] == name]
    if not assets:
        # Large release sets may be truncated in the release object. Use the
        # documented paginated release-assets endpoint for exact selection.
        release_id = int(release['id'])
        for page in range(1, 21):
            with request(f'https://api.github.com/repos/{repo}/releases/{release_id}/assets?per_page=100&page={page}') as response:
                batch = json.load(response)
            assets.extend(a for a in batch if a['name'] == name)
            if assets or len(batch) < 100:
                break
    require(len(assets) == 1, 'pinned release asset unavailable: ' + name)
    a = assets[0]
    digest = a.get('digest') or ''
    require(re.fullmatch(r'sha256:[0-9a-f]{64}', digest) is not None, 'upstream release digest missing')
    require(digest.split(':')[1] == expected, 'upstream release digest changed from pinned asset')
    url = f'https://github.com/{repo}/releases/download/{tag}/{name}'
    require(a['browser_download_url'] == url and 0 < a['size'] <= MAX_ARCHIVE, 'invalid release metadata')
    if target.exists() or target.is_symlink():
        require(target.is_file() and not target.is_symlink(), 'invalid cache path')
        require(sha256(target) == expected, 'cached release digest mismatch')
    else:
        temporary = cache / (name + '.' + uuid.uuid4().hex + '.part')
        try:
            with request(url) as response, temporary.open('xb') as stream:
                size = 0
                while True:
                    block = response.read(1024 * 1024)
                    if not block:
                        break
                    size += len(block)
                    require(size <= a['size'], 'download exceeded upstream size')
                    stream.write(block)
            require(size == a['size'] and sha256(temporary) == expected, 'release digest mismatch')
            temporary.replace(target)
        finally:
            temporary.unlink(missing_ok=True)
    print(f'DEPENDENCY {component} {tag} {name} SHA256={expected}', flush=True)
    return target, expected


def archive_path(root, name):
    path = PurePosixPath(name)
    require(not path.is_absolute() and not any(p in ('..', '') or ':' in p or '\\' in p for p in path.parts),
            'unsafe archive member')
    require(path.parts, 'empty archive member')
    return root.joinpath(*path.parts)


def unpack(archive, root):
    """Extract only ordinary files/dirs into a new private directory, no links."""
    root.mkdir()
    size = 0
    seen = set()
    if archive.name.endswith('.zip'):
        with zipfile.ZipFile(archive) as z:
            for item in z.infolist():
                if item.filename in ('.', './'):
                    continue
                path = archive_path(root, item.filename)
                mode = (item.external_attr >> 16) & 0o170000
                require(mode in (0, 0o100000, 0o040000), 'non-regular zip entry')
                key = str(path).casefold() if os.name == 'nt' else str(path)
                require(key not in seen, 'duplicate archive entry')
                seen.add(key)
                if item.is_dir():
                    path.mkdir(parents=True, exist_ok=True)
                    continue
                size += item.file_size
                require(size <= MAX_EXPANDED, 'archive expanded size limit')
                path.parent.mkdir(parents=True, exist_ok=True)
                with z.open(item) as src, path.open('xb') as dst:
                    shutil.copyfileobj(src, dst)
    else:
        with tarfile.open(archive, 'r:*') as z:
            for item in z:
                if item.name in ('.', './'):
                    continue
                path = archive_path(root, item.name)
                key = str(path).casefold() if os.name == 'nt' else str(path)
                require(key not in seen, 'duplicate archive entry')
                seen.add(key)
                if item.isdir():
                    path.mkdir(parents=True, exist_ok=True)
                    continue
                require(item.isfile(), 'non-regular tar entry')
                size += item.size
                require(size <= MAX_EXPANDED, 'archive expanded size limit')
                path.parent.mkdir(parents=True, exist_ok=True)
                with z.extractfile(item) as src, path.open('xb') as dst:
                    shutil.copyfileobj(src, dst)
                if os.name != 'nt':
                    path.chmod(0o700 if item.mode & 0o111 else 0o600)


def unique_file(root, name):
    paths = [p for p in root.rglob(name) if p.is_file()]
    require(len(paths) == 1, 'expected one executable: ' + name)
    return paths[0]


def eventually(predicate, timeout=25):
    end = time.monotonic() + timeout
    while time.monotonic() < end:
        result = predicate()
        if result:
            return result
        time.sleep(0.15)
    return None


@contextlib.contextmanager
def child(argv, cwd, name, graceful=False, stdout=None):
    # No inherited shell, startup, or arbitrary process-output collection.
    with (cwd / (name + '.stderr')).open('wb') as err:
        p = subprocess.Popen([str(v) for v in argv], cwd=cwd, stdin=subprocess.DEVNULL,
                             stdout=stdout if stdout is not None else subprocess.DEVNULL, stderr=err)
        try:
            yield p
        finally:
            if p.poll() is None:
                if graceful:
                    p.terminate()
                    try:
                        p.wait(timeout=20)
                    except subprocess.TimeoutExpired:
                        p.kill()
                else:
                    p.kill()
            p.wait(timeout=10)


def lines(path):
    if not path.exists():
        return []
    # A concurrently-written last line is not complete yet.
    data = path.read_bytes()
    require(len(data) <= 16 * 1024 * 1024, 'fixture log too large')
    return [json.loads(s) for s in data.split(b'\n')[:-1] if s.strip()]


def path_tags(event):
    tags = event.get('tags', [])
    # Watchexec v2.8.0 serializes Notify renames as simple=modify and
    # full=Modify(Name(From|To|Both|Any|Other)). Decode the documented
    # structured tag rather than confusing it with the deprecated text mode.
    kinds = []
    for tag in tags:
        if tag.get('kind') != 'fs':
            continue
        full = tag.get('full', '')
        if isinstance(full, str) and re.fullmatch(r'Modify\(Name\((?:From|To|Both|Any|Other)\)\)', full):
            kinds.append('rename')
        else:
            kinds.append(tag.get('simple'))
    return kinds, [t.get('absolute') for t in tags if t.get('kind') == 'path']


def watch_fixture(exe, base):
    base.mkdir()
    watched = base / 'watched'
    watched.mkdir()
    events = base / 'events.jsonl'
    a = watched / 'a.txt'
    b = watched / 'b.txt'
    def normalized(path):
        if os.name == 'nt' and path.startswith('\\\\?\\'):
            path = path[4:]
        return os.path.normcase(os.path.normpath(path))
    def seen(kind, path, after=0):
        for event in lines(events)[after:]:
            kinds, paths = path_tags(event)
            if kind in kinds and any(isinstance(p, str) and normalized(p) == normalized(str(path)) for p in paths):
                return True
        return False
    with events.open('wb') as output, child([exe, '--watch', watched, '--only-emit-events',
            '--emit-events-to=json-stdio', '--no-discover-ignore', '--no-global-ignore',
            '--no-follow-symlinks', '--postpone'], base, 'watch', stdout=output) as proc:
        # Create uniquely named probes until the watcher has registered. A fixed
        # sleep alone can misdiagnose slow startup as lost filesystem events.
        def ready():
            require(proc.poll() is None, 'watchexec exited during startup')
            probe = watched / ('ready-' + uuid.uuid4().hex + '.txt')
            probe.write_text('synthetic', encoding='utf-8')
            time.sleep(.4)
            return any(path_tags(e)[0] for e in lines(events))
        require(eventually(ready, 15), 'watcher readiness not observed')
        a.write_text('create', encoding='utf-8')
        require(eventually(lambda: seen('create', a)), 'create not observed')
        # Separate each operation from the previous debounced event batch.
        time.sleep(.5)
        after = len(lines(events))
        a.write_text('modify', encoding='utf-8')
        require(eventually(lambda: seen('modify', a, after)), 'modify not observed')
        time.sleep(.5)
        after = len(lines(events))
        a.rename(b)
        # Native watcher semantics can report a paired rename, two half-renames,
        # or remove/create. Require evidence of both paths, not invented pairing.
        if not eventually(lambda: any(seen(k, a, after) for k in ('rename', 'remove')) and
                                    any(seen(k, b, after) for k in ('rename', 'create'))):
            # Only controlled fixture path labels and known categories, never raw logs.
            for label, path in [('old', a), ('new', b)]:
                observed = [k for k in ('create', 'modify', 'rename', 'remove', 'access', 'other') if seen(k, path, after)]
                print(f'CHECK Watchexec rename {label}: {",".join(observed) or "none"}', flush=True)
            raise QualificationError('rename paths not observed')
        time.sleep(.5)
        after = len(lines(events))
        b.unlink()
        require(eventually(lambda: seen('remove', b, after)), 'remove not observed')
    print('PASS Watchexec: scoped create, modify, rename path evidence, remove', flush=True)


def any_value(v):
    if 'stringValue' in v:
        return v['stringValue']
    if 'kvlistValue' in v:
        return {item['key']: any_value(item['value']) for item in v['kvlistValue']['values']}
    if 'intValue' in v:
        return int(v['intValue'])
    if 'boolValue' in v:
        return v['boolValue']
    if 'arrayValue' in v:
        return [any_value(x) for x in v['arrayValue'].get('values', [])]
    if 'doubleValue' in v:
        return v['doubleValue']
    if 'bytesValue' in v:
        return v['bytesValue']
    if not v:
        return None
    raise QualificationError('unsupported fixture OTLP value')


def log_bodies(payload):
    for resource in payload['resourceLogs']:
        for scope in resource['scopeLogs']:
            for record in scope['logRecords']:
                yield any_value(record['body'])


def bodies(payload):
    for body in log_bodies(payload):
        yield json.loads(body) if isinstance(body, str) else body


def fixture_ids(payload):
    ids = []
    for body in bodies(payload):
        value = body['fixture_id']
        require(isinstance(value, str) and re.fullmatch(r'[a-f0-9]{32}', value), 'invalid fixture identity')
        ids.append(value)
    require(ids, 'empty OTLP fixture batch')
    return ids


SYSMON_CHANNEL = 'Microsoft-Windows-Sysmon/Operational'
SECURITY_CHANNEL = 'Security'


def native_uint(value):
    if type(value) is int:
        n = value
    elif isinstance(value, str) and re.fullmatch(r'(?:0[xX][0-9a-fA-F]+|[0-9]+)', value):
        n = int(value, 16 if value.lower().startswith('0x') else 10)
    else:
        raise QualificationError('invalid native unsigned integer')
    require(0 <= n <= 0xffffffffffffffff, 'native unsigned integer out of range')
    return n


WINDOWS_EVENT_NS = {'w': 'http://schemas.microsoft.com/win/2004/08/events/event'}


def event_ids(payload, image):
    # Qualify the documented raw mode against exactly the same native XML
    # inspected by Get-WinEvent. Do not depend on how a particular receiver
    # build renders EventData, status codes, or display messages.
    ids = []
    for body in log_bodies(payload):
        require(isinstance(body, str), 'native body is not a string')
        require(0 < len(body) <= 256 * 1024, 'native body size invalid')
        require('<!DOCTYPE' not in body and '<!ENTITY' not in body, 'native XML declarations forbidden')
        try:
            event = ET.fromstring(body)
        except ET.ParseError:
            raise QualificationError('native XML parse failed') from None
        require(event.tag == '{' + WINDOWS_EVENT_NS['w'] + '}Event', 'native XML root invalid')
        def system(name):
            nodes = event.findall('w:System/w:' + name, WINDOWS_EVENT_NS)
            require(len(nodes) == 1 and nodes[0].text is not None, 'native System field missing or ambiguous')
            return nodes[0].text
        channel = system('Channel').casefold()
        kind = native_uint(system('EventID'))
        fields = {}
        for node in event.findall('w:EventData/w:Data', WINDOWS_EVENT_NS):
            name = node.get('Name')
            if name in ('Image', 'ProcessName', 'Status'):
                require(name not in fields, 'duplicate native EventData field')
                fields[name] = node.text or ''
        if channel == SYSMON_CHANNEL.casefold():
            require(kind in (1, 5), 'unexpected Sysmon event type')
            require(fields.get('Image', '').casefold() == image.casefold(), 'non-fixture Windows event')
        elif channel == SECURITY_CHANNEL.casefold():
            require(kind == 4689, 'unexpected Security event type')
            require(fields.get('ProcessName', '').casefold() == image.casefold(), 'non-fixture Security event')
            require('Status' in fields and native_uint(fields['Status']) == 37, 'unexpected Security exit status')
        else:
            raise QualificationError('unexpected event channel')
        ids.append(f'{channel}:{native_uint(system("EventRecordID"))}')
    require(ids, 'empty Windows fixture batch')
    return ids


class Receiver(http.server.ThreadingHTTPServer):
    # Wait for request handlers to release their database and socket handles
    # before the fixture directory is removed (required on Windows).
    daemon_threads = False
    block_on_close = True
    allow_reuse_address = False

    def __init__(self, db, allowed, decode=fixture_ids):
        self.db = db
        self.allowed = allowed
        self.decode = decode
        self.key = uuid.uuid4().hex
        self.ready = False
        self.rejects = 0
        self.lost_ack = False
        self.duplicates = 0
        self.error = False
        self.error_reason = None
        self.lock = threading.Lock()
        with contextlib.closing(sqlite3.connect(db)) as conn, conn:
            conn.execute('CREATE TABLE accepted(id TEXT PRIMARY KEY)')
        super().__init__(('127.0.0.1', 0), Handler)

    def accepted(self):
        with contextlib.closing(sqlite3.connect(self.db)) as conn:
            return {r[0] for r in conn.execute('SELECT id FROM accepted')}


class Handler(http.server.BaseHTTPRequestHandler):
    def setup(self):
        self.request.settimeout(5)
        super().setup()

    def log_message(self, *args):
        pass

    def do_POST(self):
        s = self.server
        try:
            require(self.path == '/v1/logs' and self.headers.get('Authorization') == 'Bearer ' + s.key,
                    'unexpected fixture request')
            size = int(self.headers.get('Content-Length', '0'))
            require(0 < size <= 4 * 1024 * 1024, 'unexpected request size')
            self.connection.settimeout(5)
            payload = json.loads(self.rfile.read(size))
            ids = s.decode(payload)
            require(all(i in s.allowed for i in ids), 'non-fixture record received')
            with s.lock:
                if not s.ready:
                    s.rejects += 1
                    self.respond(503, b'{}')
                    return
                with contextlib.closing(sqlite3.connect(s.db)) as conn, conn:
                    for i in ids:
                        if conn.execute('INSERT OR IGNORE INTO accepted VALUES (?)', (i,)).rowcount == 0:
                            s.duplicates += 1
                    conn.commit()
                if not s.lost_ack:
                    # Commit has succeeded; simulate a lost response. The exporter
                    # must retry, and the receiver's stable IDs deduplicate it.
                    s.lost_ack = True
                    self.close_connection = True
                    return
                self.respond(200, b'{}')
        except (OSError, ValueError, KeyError, TypeError, AttributeError, QualificationError, sqlite3.Error) as error:
            # All QualificationError descriptions here are fixed code strings.
            # Never expose exception messages from XML/JSON, field values,
            # arbitrary dictionary keys, URLs, credentials or native logs.
            reason = str(error) if isinstance(error, QualificationError) else type(error).__name__
            with s.lock:
                if s.error_reason is None:
                    s.error_reason = reason
                s.error = True
            try:
                self.respond(400, b'{}')
            except OSError:
                pass

    def respond(self, status, body):
        self.send_response(status)
        self.send_header('Content-Type', 'application/json')
        self.send_header('Content-Length', str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def otel_fixture(exe, base):
    base.mkdir()
    storage = base / 'storage'
    storage.mkdir()
    source = base / 'source.jsonl'
    source.touch()
    ids = [uuid.uuid4().hex for _ in range(64)]
    later = [uuid.uuid4().hex for _ in range(8)]
    server = Receiver(base / 'receipt.sqlite3', set(ids + later))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    config = base / 'collector.json'
    config.write_text(json.dumps({
        'extensions': {'file_storage': {'directory': str(storage)}},
        'receivers': {'filelog': {'include': [str(source)], 'start_at': 'beginning',
                      'poll_interval': '100ms', 'storage': 'file_storage',
                      'retry_on_failure': {'enabled': True, 'max_elapsed_time': '0s'},
                      'operators': [{'type': 'json_parser', 'parse_from': 'body', 'parse_to': 'body'}]}},
        'exporters': {'otlp_http': {'endpoint': 'http://127.0.0.1:' + str(server.server_port),
                       'encoding': 'json', 'compression': 'none', 'headers': {'Authorization': 'Bearer ' + server.key},
                       'retry_on_failure': {'enabled': True, 'initial_interval': '250ms', 'max_interval': '1s', 'max_elapsed_time': '0s'},
                       'sending_queue': {'enabled': True, 'storage': 'file_storage', 'queue_size': 128, 'num_consumers': 1}}},
        'service': {'extensions': ['file_storage'], 'telemetry': {'metrics': {'level': 'none'}, 'logs': {'level': 'warn'}},
                    'pipelines': {'logs': {'receivers': ['filelog'], 'exporters': ['otlp_http']}}}
    }), encoding='utf-8')
    def append(values):
        with source.open('a', encoding='utf-8', newline='\n') as f:
            for i in values:
                f.write(json.dumps({'fixture_id': i}) + '\n')
            f.flush()
            os.fsync(f.fileno())
    try:
        validated = subprocess.run([str(exe), 'validate', '--config', str(config)], cwd=base,
                                   stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=25)
        require(validated.returncode == 0, 'OpenTelemetry configuration rejected')
        append(ids)
        argv = [exe, '--config', config]
        with child(argv, base, 'collector-outage') as proc:
            require(eventually(lambda: server.rejects >= 2 or proc.poll() is not None, 30) and
                    proc.poll() is None and not server.error, 'no retryable OTLP export attempts')
            # Filelog has read a synthetic file smaller than its default batch;
            # keep the source unavailable during replay to prove disk queue recovery.
            time.sleep(2)
        source.rename(base / 'held.jsonl')
        with server.lock:
            server.ready = True
        with child(argv, base, 'collector-replay') as proc:
            require(eventually(lambda: server.accepted() == set(ids) or proc.poll() is not None, 40)
                    and server.accepted() == set(ids), 'persistent queue did not replay all 64 records')
            require(eventually(lambda: server.duplicates > 0, 20), 'lost acknowledgment was not retried')
            require(not server.error, 'invalid OTLP request')
            # Reintroduce the same source fingerprint with more lines. If the
            # saved file position is correct, the new events are delivered and
            # the old ones are not exported a second time.
            before = server.duplicates
            (base / 'held.jsonl').rename(source)
            append(later)
            require(eventually(lambda: server.accepted() == set(ids + later), 30), 'file cursor did not resume')
            time.sleep(1.5)
            print(f'CHECK file cursor: {server.duplicates - before} duplicate record deliveries after source reappeared', flush=True)
        require(server.accepted() == set(ids + later) and not server.error, 'incomplete delivery')
        print('PASS OpenTelemetry: 64 records survived forced collector stop with source unavailable; 8 appended records resumed; lost ACK deduplicated', flush=True)
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)



def windows_event_receivers(image, expected, security_id=None):
    require(len(expected) == 2 and len(set(expected)) == 2 and all(re.fullmatch(r'[1-9][0-9]*', x) for x in expected), 'invalid Sysmon fixture identifiers')
    require(security_id is None or re.fullmatch(r'[1-9][0-9]*', security_id), 'invalid Security fixture identifier')
    # Windows XPath supports exact image and native event record identifiers.
    # The pinned Stanza input rejects simultaneous channel and query keys.
    require(re.fullmatch(r'jarvis-fixture-[a-f0-9]{32}\.exe', image.replace('\\', '/').rsplit('/', 1)[-1]) and "'" not in image,
            'only a synthetic fixture image can be queried')
    receivers = {}
    accepted = set()
    def add(name, channel, event_kinds, image_field, ids):
        root = ET.Element('QueryList')
        q = ET.SubElement(root, 'Query', Id='0', Path=channel)
        kinds = ' or '.join(f'EventID={n}' for n in event_kinds)
        records = ' or '.join(f'EventRecordID={n}' for n in ids)
        ET.SubElement(q, 'Select', Path=channel).text = f"*[System[({kinds}) and ({records})]] and *[EventData[Data[@Name='{image_field}']='{image}']]"
        receivers['windows_event_log/' + name] = {
            'query': ET.tostring(root, encoding='unicode'), 'start_at': 'beginning',
            'poll_interval': '250ms', 'storage': 'file_storage', 'suppress_rendering_info': True,
            'raw': True, 'retry_on_failure': {'enabled': True, 'max_elapsed_time': '0s'}}
        accepted.update(f'{channel.casefold()}:{n}' for n in ids)
    add('sysmon', SYSMON_CHANNEL, (1, 5), 'Image', expected)
    if security_id is not None:
        add('exit', SECURITY_CHANNEL, (4689,), 'ProcessName', (security_id,))
    return receivers, accepted


def collector_diagnostics(path):
    # Only fixed classifications, never raw event/config contents or credentials.
    try:
        with path.open('rb') as stream:
            stream.seek(max(0, os.fstat(stream.fileno()).st_size - 128 * 1024))
            text = stream.read(128 * 1024).decode('utf-8', 'replace').lower()
        categories = {
            'channel-query-conflict': ('but not both', 'channel` or `query'),
            'unknown-config-key': ('invalid keys', 'unknown type', 'unknown field'),
            'invalid-query': ('invalid query', 'error_evt_invalid_query', '15001', 'xpath'),
            'access-denied': ('access is denied', 'access denied', 'permission denied'),
            'channel-missing': ('channel not found', 'channel could not be found', '15007'),
            'storage-error': ('failed to create storage', 'failed to open storage', 'database is locked'),
            'export-rejected': ('non-retryable', 'status code: 400', 'http 400'),
        }
        found = [k for k, terms in categories.items() if any(t in text for t in terms)]
        print('CHECK OTel: ' + (','.join(found) or 'unclassified') + f'; diagnostic-bytes={len(text)}', flush=True)
    except OSError:
        print('CHECK OTel: diagnostic output unavailable', flush=True)


def windows_event_fixture(exe, base, image, expected, security_id=None):
    require(os.name == 'nt', 'Windows Event Log requires Windows')
    receivers, accepted = windows_event_receivers(image, expected, security_id)
    base.mkdir()
    storage = base / 'storage'
    storage.mkdir()
    server = Receiver(base / 'receipt.sqlite3', accepted, lambda payload: event_ids(payload, image))
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    config = base / 'collector.json'
    config.write_text(json.dumps({
        'extensions': {'file_storage': {'directory': str(storage)}},
        'receivers': receivers,
        'exporters': {'otlp_http': {'endpoint': 'http://127.0.0.1:' + str(server.server_port),
                       'encoding': 'json', 'compression': 'none', 'headers': {'Authorization': 'Bearer ' + server.key},
                       'retry_on_failure': {'enabled': True, 'initial_interval': '250ms', 'max_interval': '1s', 'max_elapsed_time': '0s'},
                       'sending_queue': {'enabled': True, 'storage': 'file_storage', 'queue_size': 32, 'num_consumers': 1}}},
        'service': {'extensions': ['file_storage'], 'telemetry': {'metrics': {'level': 'none'}, 'logs': {'level': 'warn'}},
                    'pipelines': {'logs': {'receivers': list(receivers), 'exporters': ['otlp_http']}}}
    }), encoding='utf-8')
    try:
        validate_log = base / 'validate.stderr'
        with validate_log.open('wb') as log:
            result = subprocess.run([str(exe), 'validate', '--config', str(config)], cwd=base,
                                    stdout=log, stderr=subprocess.STDOUT, timeout=25)
        require(result.returncode == 0, 'Windows Event Log receiver configuration rejected')
        argv = [exe, '--config', config]
        with child(argv, base, 'eventlog-outage') as proc:
            require(eventually(lambda: server.rejects >= 2 or proc.poll() is not None or server.error, 30) and
                    proc.poll() is None and not server.error, 'native event source not forwarded during outage')
            time.sleep(2)
        with server.lock:
            server.ready = True
        with child(argv, base, 'eventlog-replay') as proc:
            require(eventually(lambda: server.accepted() == accepted or proc.poll() is not None or server.error, 40) and
                    server.accepted() == accepted, 'native Windows event records did not replay')
            require(eventually(lambda: server.duplicates > 0, 20), 'native event ACK retry not observed')
            require(not server.error, 'native event receiver forwarded unexpected data')
        print(f'PASS Windows Event Log receiver: {len(accepted)} exact records recovered after collector termination and lost acknowledgment', flush=True)
    except Exception:
        for name in ('validate', 'eventlog-outage', 'eventlog-replay'):
            path = base / (name + '.stderr')
            if path.is_file():
                collector_diagnostics(path)
        print(f'CHECK OTel fixture: accepted={len(server.accepted())}/{len(accepted)} retries={server.rejects} invalid={server.error}; reason={server.error_reason or "none"}', flush=True)
        raise
    finally:
        server.shutdown()
        server.server_close()
        thread.join(timeout=5)



def wait_for_lifecycle(probe, match, alive, timeout=120, interval=3):
    """A delayed exec/exit pair from any readiness probe is valid evidence."""
    deadline = time.monotonic() + timeout
    next_probe = 0.0
    probes = []
    while time.monotonic() < deadline:
        require(alive(), 'Tetragon exited before sensor readiness')
        now = time.monotonic()
        if now >= next_probe:
            probes.append(probe())
            next_probe = now + interval
        for identity in probes:
            if match(identity):
                return identity
        time.sleep(.25)
    return None


def tetragon_pair(records, marker, binary, cwd, code=None, sig=None):
    # Tetragon's pid is in the host PID namespace. A Popen PID in WSL is
    # relative to that distro. Match the synthetic argv marker, then exec_id.
    require(re.fullmatch(r'jarvis-run-[a-f0-9]{32}', marker), 'invalid probe marker')
    pattern = re.compile(r'(?<![A-Za-z0-9_-])' + re.escape(marker) + r'(?![A-Za-z0-9_-])')
    starts = []
    for record in records:
        event = record.get('process_exec', {})
        p = event.get('process', {})
        if isinstance(p.get('arguments'), str) and pattern.search(p['arguments']):
            starts.append(event)
    if not starts:
        return None
    require(len(starts) == 1, 'duplicate Tetragon start for unique probe marker')
    a = starts[0]
    p = a['process']
    ident = p.get('exec_id')
    require(isinstance(ident, str) and ident, 'Tetragon execution identity missing')
    require(p.get('binary') == str(binary) and p.get('cwd', '').rstrip('/') == str(cwd).rstrip('/'), 'Tetragon process context mismatch')
    require(p.get('parent_exec_id') or a.get('parent', {}).get('exec_id'), 'Tetragon ancestry missing')
    require(type(p.get('pid')) is int and p['pid'] > 0, 'Tetragon host PID missing')
    stops = [r['process_exit'] for r in records if r.get('process_exit', {}).get('process', {}).get('exec_id') == ident]
    if not stops:
        return None
    require(len(stops) == 1, 'duplicate Tetragon exit for execution identity')
    b = stops[0]
    q = b['process']
    require(q.get('pid') == p['pid'] and q.get('binary') == p['binary'], 'Tetragon lifecycle identity mismatch')
    if sig:
        require(b.get('signal') == sig, 'Tetragon signal mismatch')
    else:
        # The proto3 default status zero can be omitted in JSON.
        require(type(b.get('status', 0)) is int and b.get('status', 0) == code and not b.get('signal'), 'Tetragon exit status mismatch')
    require(not any('arguments' in e.get('parent', {}) for e in (a, b)), 'parent arguments escaped field filter')
    return a, b


def tetragon_diagnostics(base, proc):
    """Report only counts and fixed diagnostic categories, not sensor output."""
    try:
        records = lines(base / 'events.jsonl')
        starts = [r['process_exec'] for r in records if isinstance(r.get('process_exec'), dict)]
        exits = [r['process_exit'] for r in records if isinstance(r.get('process_exit'), dict)]
        def pids(items):
            return {r.get('process', {}).get('pid') for r in items if isinstance(r.get('process'), dict)} - {None}
        fields = ('pid', 'exec_id', 'binary', 'cwd', 'arguments', 'parent_exec_id')
        present = ','.join(f'{f}={sum(f in r.get("process", {}) for r in starts)}' for f in fields)
        def ids(items):
            return {r.get('process', {}).get('exec_id') for r in items} - {None, ''}
        marked = sum(bool(re.search(r'jarvis-run-[a-f0-9]{32}', r.get('process', {}).get('arguments', ''))) for r in starts)
        print(f'CHECK Tetragon: starts={len(starts)} exits={len(exits)} matched-pids={len(pids(starts)&pids(exits))} matched-exec-ids={len(ids(starts)&ids(exits))} marked-starts={marked} {present}', flush=True)
    except Exception as exc:
        print('CHECK Tetragon fixture export unreadable: ' + type(exc).__name__, flush=True)
    try:
        with (base / 'tetragon.stderr').open('rb') as stream:
            # Inspect a bounded tail locally. Never return its raw contents.
            stream.seek(max(0, os.fstat(stream.fileno()).st_size - 256 * 1024))
            text = stream.read(256 * 1024).decode('utf-8', 'replace').lower()
        patterns = {
            'base-sensor-loading': ('loading sensor', '__base__'),
            'exporter-starting': ('starting json exporter', 'exporter configuration'),
            'verifier-rejection': ('verifier log', 'verification failed', 'bpf verifier'),
            'permission-denied': ('permission denied', 'operation not permitted'),
            'unsupported-operation': ('operation not supported', 'not supported'),
            'missing-kernel-symbol': ('symbol not found', 'no such file or directory', 'not found in kernel'),
            'attach-or-load-failure': ('failed to attach', 'failed to load', 'error loading', 'failed loading'),
            'filter-or-config-error': ('invalid filter', 'failed to parse', 'unknown flag', 'invalid configuration'),
            'fatal-or-panic': ('level=fatal', '"level":"fatal"', 'panic:', 'level=error', '"level":"error"'),
        }
        found = [key for key, terms in patterns.items() if any(term in text for term in terms)]
        print(f'CHECK Tetragon daemon: exit={proc.poll()} categories={",".join(found) or "none"}', flush=True)
    except OSError as exc:
        print('CHECK Tetragon diagnostics unavailable: ' + type(exc).__name__, flush=True)


def tetragon_fixture(exe, package, base):
    require(os.name != 'nt' and os.geteuid() == 0, 'Tetragon fixture requires WSL root')
    require('microsoft' in platform.release().lower(), 'expected stock WSL environment')
    print(f'CHECK WSL kernel={platform.release()} BTF={Path("/sys/kernel/btf/vmlinux").is_file()}', flush=True)
    require(Path('/sys/kernel/btf/vmlinux').is_file(), 'kernel BTF missing')
    # Never interfere with an existing Tetragon installation or its pinned maps.
    for name in ('/etc/tetragon', '/usr/local/lib/tetragon', '/usr/lib/tetragon', '/sys/fs/bpf/tetragon', '/var/lib/tetragon'):
        require(not Path(name).exists(), 'existing Tetragon configuration or BPF state; leave untouched')
    for status in Path('/proc').glob('[0-9]*/comm'):
        try:
            require(status.read_text().strip() != 'tetragon', 'existing Tetragon process; leave untouched')
        except (FileNotFoundError, ProcessLookupError, PermissionError):
            pass
    base.mkdir()
    objects = list(package.rglob('bpf_execve*.o'))
    require(objects and len({p.parent for p in objects}) == 1, 'Tetragon BPF object layout not recognized')
    library = objects[0].parent
    token = uuid.uuid4().hex
    fixture = base / ('jarvis-fixture-' + token)
    shutil.copyfile('/bin/bash', fixture)
    fixture.chmod(0o700)
    outside = base / ('outside-' + token)
    shutil.copyfile('/bin/bash', outside)
    outside.chmod(0o700)
    output = base / 'events.jsonl'
    allow = json.dumps({'event_set': ['PROCESS_EXEC', 'PROCESS_EXIT'], 'binary_regex': ['^' + re.escape(str(fixture)) + '$']})
    # Only the synthetic binary's arguments are permitted to reach the test log.
    # All parent/ancestor arguments and environment values are excluded by an
    # allowlist of exact fields, not a heuristic secret-redaction pattern.
    fields = 'process.exec_id,process.parent_exec_id,process.pid,process.uid,process.binary,process.cwd,process.arguments,process.ns.pid.inum,process.ns.mnt.inum,parent.exec_id,parent.pid,parent.binary'
    filters = '\n'.join(json.dumps({'event_set': [event], 'fields': fields + extra, 'action': 'INCLUDE'})
                        for event, extra in [('PROCESS_EXEC', ''), ('PROCESS_EXIT', ',status,signal,time')])
    argv = [exe, '--bpf-lib', library, '--bpf-dir', 'jarvis-qual-' + token,
            '--server-address=', '--health-server-address=', '--metrics-server=', '--gops-address=', '--pprof-address=',
            '--enable-process-environment-variables=false', '--enable-process-ns=true', '--enable-k8s-api=false', '--enable-cri=false',
            '--export-filename', output, '--export-file-max-size-mb=5', '--export-file-max-backups=1',
            '--export-allowlist', allow, '--export-denylist=', '--field-filters', filters]
    def run(status):
        marker = 'jarvis-run-' + uuid.uuid4().hex
        p = subprocess.Popen([str(fixture), '--noprofile', '--norc', '-c', 'exit ' + str(status), marker],
                             cwd=base, env={'PATH': '/usr/bin:/bin', 'LANG': 'C'},
                             stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        require(p.wait(timeout=5) == status, 'fixture returned wrong code')
        return marker, p.pid
    local_ns = {name: Path('/proc/self/ns/' + name).stat().st_ino for name in ('pid', 'mnt')}
    observed = {}
    def match(probe, code=None, sig=None):
        marker, local_pid = probe
        result = tetragon_pair(lines(output), marker, fixture, base, code, sig)
        if result:
            process = result[0]['process']
            observed[marker] = (process['pid'] == local_pid, {
                name: process.get('ns', {}).get(name, {}).get('inum') == inode for name, inode in local_ns.items()})
        return result
    with child(argv, base, 'tetragon', graceful=True) as proc:
        # Tetragon's default enrichment cache retries for up to 30 seconds.
        # The old two-second wait forgot late pairs and gave a false negative.
        try:
            require(wait_for_lifecycle(lambda: run(37), lambda pid: match(pid, 37),
                                       lambda: proc.poll() is None) is not None,
                    'no complete Tetragon lifecycle after 120-second readiness window')
            for status in (0, 1, 37, 255):
                pid = run(status)
                require(eventually(lambda: match(pid, status), 45), 'missing Tetragon fixture lifecycle')
        except Exception:
            tetragon_diagnostics(base, proc)
            raise
        marker = 'jarvis-run-' + uuid.uuid4().hex
        p = subprocess.Popen([str(fixture), '--noprofile', '--norc', '-c', 'read -r fixture_line', marker], cwd=base,
                             env={'PATH': '/usr/bin:/bin', 'LANG': 'C'}, stdin=subprocess.PIPE,
                             stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
        try:
            time.sleep(.25)
            p.send_signal(signal.SIGTERM)
            require(p.wait(timeout=5) == -signal.SIGTERM, 'signal fixture did not terminate')
            require(eventually(lambda: match((marker, p.pid), sig='SIGTERM'), 45), 'signal exit event missing')
        except Exception:
            tetragon_diagnostics(base, proc)
            raise
        finally:
            if p.poll() is None:
                p.kill()
                p.wait()
            p.stdin.close()
        subprocess.run([str(outside), '--noprofile', '--norc', '-c', 'exit 0'], cwd=base, timeout=5, check=True)
        time.sleep(1)
        for record in lines(output):
            for key in ('process_exec', 'process_exit'):
                if key in record:
                    require(record[key]['process']['binary'] == str(fixture), 'unrelated process escaped fixture filter')
    print('PASS Tetragon: stock WSL lifecycle, CWD, parent identity, exit 0/1/37/255, SIGTERM, scoped export', flush=True)
    ns_counts = ', '.join(f'{name}={sum(ns[name] for _, ns in observed.values())}/{len(observed)}' for name in local_ns)
    print(f'CHECK Tetragon namespace: {sum(not same for same, _ in observed.values())}/{len(observed)} host/local PID differences; inode matches {ns_counts}', flush=True)
    require(len(observed) >= 6 and all(all(ns.values()) for _, ns in observed.values()), 'WSL distro namespace attribution is not qualified')
    print('PASS Tetragon: exact WSL namespace attribution', flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument('cache', type=Path)
    parser.add_argument('--prepare', action='store_true')
    parser.add_argument('--watchexec-only', action='store_true', help='Do not repeat previously qualified filelog replay')
    parser.add_argument('--tetragon-root', action='store_true')
    parser.add_argument('--windows-image')
    parser.add_argument('--event-ids')
    parser.add_argument('--security-record-id')
    args = parser.parse_args()
    windows = os.name == 'nt'
    require(platform.machine().lower() in ('amd64', 'x86_64'), 'x64 workstation required')
    args.cache.mkdir(parents=True, exist_ok=True)
    if args.prepare:
        # Run unprivileged on Windows: obtain and verify all selected packages
        # once; privileged qualification independently verifies again.
        for component, win in [('otel', True), ('watchexec', True), ('otel', False), ('watchexec', False), ('tetragon', False)]:
            download(component, args.cache, win)
        return
    require(sum(bool(x) for x in (args.tetragon_root, args.windows_image, args.watchexec_only)) <= 1, 'conflicting component selection')
    components = ('tetragon',) if args.tetragon_root else (('otel',) if args.windows_image else (('watchexec',) if args.watchexec_only else ('otel', 'watchexec')))
    failures = []
    with tempfile.TemporaryDirectory(prefix='jarvis-qualification-') as tmp:
        root = Path(tmp).resolve()
        for component in components:
            try:
                archive, expected = download(component, args.cache, windows)
                # Recheck a private copy before executing; prevents changes to
                # the shared cache after checksum verification.
                local = root / archive.name
                shutil.copyfile(archive, local)
                require(sha256(local) == expected, 'private archive digest mismatch')
                package = root / (component + '-package')
                unpack(local, package)
                name = {'otel': 'otelcol-contrib', 'watchexec': 'watchexec', 'tetragon': 'tetragon'}[component]
                exe = unique_file(package, name + ('.exe' if windows else ''))
                if component == 'otel':
                    if args.windows_image:
                        windows_event_fixture(exe, root / component, args.windows_image, (args.event_ids or '').split(','), args.security_record_id)
                    else:
                        otel_fixture(exe, root / component)
                elif component == 'watchexec':
                    watch_fixture(exe, root / component)
                else:
                    tetragon_fixture(exe, package, root / component)
            except Exception as e:
                # Never dump private upstream logs. Qualification errors are
                # constant descriptions; other exceptions are reported by type.
                reason = str(e) if isinstance(e, QualificationError) else type(e).__name__
                print(f'FAIL {component}: {reason}', flush=True)
                failures.append(component)
    if failures:
        raise SystemExit(1)


if __name__ == '__main__':
    main()
