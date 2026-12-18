#!/usr/bin/env python3
"""Generate the owned collector configuration; use the qualified upstream assets."""
import argparse
import importlib.util
import json
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import xml.etree.ElementTree as ET

HERE = Path(__file__).resolve().parent
spec = importlib.util.spec_from_file_location('qualified', HERE / 'qualification.py')
q = importlib.util.module_from_spec(spec)
spec.loader.exec_module(q)

BOOT_PATTERN = r'(?P<boot>[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12})_(?P<pid>[0-9]+)_(?P<mnt>[0-9]+)'
PATH_PATTERN = r'[/\\]' + BOOT_PATTERN + r'[/\\]events(?:-[^/\\]+)?\.jsonl$'
WINDOWS_MAX_READS = 32

def require(condition, message):
    if not condition:
        raise ValueError(message)


def select_sources(sources):
    win = [s for s in sources if s['kind'] == 'windows-processes']
    linux = [s for s in sources if s['kind'] == 'ubuntu-processes']
    require(len(win) == 1 and 1 <= len(linux) <= 8, 'expected one Windows account and selected WSL roots')
    require(len({s['id'] for s in win + linux}) == len(win + linux), 'duplicate source identity')
    for s in win + linux:
        require(re.fullmatch(r'[a-f0-9]{32}', s['id']), 'invalid source identity')
    w = win[0]['target']
    require(w['environment'] == 'windows' and re.fullmatch(r"[^\\'<>\x00-\x1f]+\\[^\\'<>\x00-\x1f]+", w['account']) and re.fullmatch(r'S-1-(?:[0-9]+-)+[0-9]+', w['sid']), 'invalid Windows selection')
    distro, uid = linux[0]['target']['distribution'], linux[0]['target']['uid']
    require(re.fullmatch(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,63}', distro) and type(uid) is int and 0 < uid < 2**32, 'invalid WSL owner')
    roots = []
    for s in linux:
        t = s['target']; root = t['root']
        require(t['environment'] == 'wsl' and t['distribution'] == distro and t['uid'] == uid, 'mixed guest owner or distribution')
        require(re.fullmatch(r'/home/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+', root) and not any(x in ('.', '..') for x in root.split('/')), 'invalid WSL root')
        require(not any(root == x or root.startswith(x + '/') or x.startswith(root + '/') for x in roots), 'overlapping WSL roots')
        roots.append(root)
    return win[0], linux


def windows_receiver(channel, event_ids, field, value, cutoff):
    root = ET.Element('QueryList')
    query = ET.SubElement(root, 'Query', Id='0', Path=channel)
    kinds = ' or '.join('EventID=' + str(n) for n in event_ids)
    ET.SubElement(query, 'Select', Path=channel).text = (
        f"*[System[({kinds}) and TimeCreated[@SystemTime >= '{cutoff}']]] and *[EventData[Data[@Name='{field}']='{value}']]"
    )
    return {'query': ET.tostring(root, encoding='unicode'), 'start_at': 'beginning', 'poll_interval': '250ms',
            'storage': 'file_storage', 'suppress_rendering_info': True, 'raw': True, 'max_reads': WINDOWS_MAX_READS,
            'retry_on_failure': {'enabled': True, 'max_elapsed_time': '0s'}}


def exporter(source, key):
    require(re.fullmatch(r'[a-f0-9]{64}', key), 'invalid publication credential')
    return {'logs_endpoint': 'http://127.0.0.1:47291/jarvis/otlp/' + source['id'] + '/v1/logs',
            'encoding': 'json', 'compression': 'none', 'headers': {'Authorization': 'Bearer ' + key},
            'timeout': '10s', 'retry_on_failure': {'enabled': True, 'initial_interval': '1s', 'max_interval': '15s', 'max_elapsed_time': '0s'},
            'sending_queue': {'enabled': True, 'storage': 'file_storage', 'queue_size': 8192,
                              'num_consumers': 1, 'block_on_overflow': True,
                              'batch': {'sizer': 'items', 'min_size': 1, 'max_size': 1, 'flush_timeout': '200ms'}}}


def make_config(sources, keys, spool, storage, cutoff):
    win, linux = select_sources(sources)
    require(re.fullmatch(r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3}Z', cutoff), 'invalid enrollment cutoff')
    w = win['target']; distro = linux[0]['target']['distribution']
    receivers = {'windows_event_log/sysmon': windows_receiver(q.SYSMON_CHANNEL, [1, 5], 'User', w['account'], cutoff),
                 'windows_event_log/exit': windows_receiver(q.SECURITY_CHANNEL, [4689], 'SubjectUserSid', w['sid'], cutoff),
                 'filelog/tetragon': {'include': [str(spool).replace('\\', '/') + '/*/events*.jsonl'],
                     'start_at': 'beginning', 'storage': 'file_storage', 'include_file_path': True,
                     'poll_interval': '250ms', 'max_log_size': '16KiB', 'retry_on_failure': {'enabled': True, 'max_elapsed_time': '0s'},
                     'operators': [
                         {'type': 'regex_parser', 'parse_from': 'attributes["log.file.path"]', 'regex': PATH_PATTERN, 'on_error': 'drop'},
                         *[{'type': 'move', 'from': 'attributes.' + name, 'to': 'resource["jarvis.' + dest + '"]'}
                           for name, dest in [('boot', 'boot_id'), ('pid', 'pid_namespace'), ('mnt', 'mount_namespace')]],
                         {'type': 'add', 'field': 'resource["jarvis.distribution"]', 'value': distro},
                         {'type': 'remove', 'field': 'attributes["log.file.path"]'},
                         {'type': 'remove', 'field': 'attributes["log.file.name"]'},
                         {'type': 'json_parser', 'on_error': 'drop', 'parse_to': 'body', 'parse_ints': True}]}}
    argument_pattern = r"(?s)<Data\s+Name=['\"](?:CommandLine|ParentCommandLine)['\"]>[^<]*</Data>"
    processors = {'transform/windows_arguments': {'error_mode': 'propagate', 'log_statements': [
        'replace_pattern(log.body, ' + json.dumps(argument_pattern) + ', "")']}}
    exports = {}; pipelines = {}
    for s in [win] + linux:
        name = s['id']; exp = 'otlp_http/' + name
        exports[exp] = exporter(s, keys[name])
        if s is win:
            pipelines['logs/' + name] = {'receivers': ['windows_event_log/sysmon', 'windows_event_log/exit'], 'processors': ['transform/windows_arguments'], 'exporters': [exp]}
        else:
            # Disjoint per-root routing before queue persistence. Admission also
            # independently validates UID, root, distribution, and namespace.
            pattern = json.dumps('^' + re.escape(s['target']['root']) + '(/|$)')
            cond = ' or '.join(f'(log.body["{event}"] != nil and IsMatch(log.body["{event}"]["process"]["cwd"], {pattern}))' for event in ('process_exec', 'process_exit'))
            proc = 'filter/' + name
            processors[proc] = {'error_mode': 'ignore', 'log_conditions': ['not (' + cond + ')']}
            pipelines['logs/' + name] = {'receivers': ['filelog/tetragon'], 'processors': [proc], 'exporters': [exp]}
    return {'extensions': {'file_storage': {'directory': str(storage), 'fsync': True, 'max_size': 268435456}},
            'receivers': receivers, 'processors': processors, 'exporters': exports,
            'service': {'extensions': ['file_storage'], 'telemetry': {'metrics': {'level': 'none'}, 'logs': {'level': 'error'}}, 'pipelines': pipelines}}


def config_from_plan(plan):
    return make_config(plan['sources'], plan['keys'], plan['spool'], plan['storage'], plan['cutoff'])


def stage_windows(cache, destination):
    require(os.name == 'nt', 'Windows staging required')
    # Destination is created by the installer with Administrators/SYSTEM ACLs.
    require(destination.is_dir() and not destination.is_symlink(), 'invalid protected stage')
    archive, digest = q.download('otel', cache, True)
    package = destination / 'otel-package'
    private = destination / archive.name
    shutil.copyfile(archive, private)
    require(q.sha256(private) == digest, 'private OTel package digest mismatch')
    q.unpack(private, package)
    private.unlink()
    exe = q.unique_file(package, 'otelcol-contrib.exe')
    shutil.copyfile(exe, destination / 'otelcol-contrib.exe')
    shutil.rmtree(package)
    # Verify the separately cached Linux asset now, before any recorder reset.
    q.download('tetragon', cache, False)


def validate_fixture(cache):
    """Validate production config with a synthetic account, roots and keys."""
    require(os.name == 'nt', 'Windows validation required')
    win = {'kind': 'windows-processes', 'id': 'a' * 32,
           'target': {'environment': 'windows', 'account': r'FIXTURE\Owner',
                      'sid': 'S-1-5-21-1-2-3-1001', 'project_root': r'C:\fixture'}}
    linux = [{'kind': 'ubuntu-processes', 'id': char * 32,
              'target': {'environment': 'wsl', 'distribution': 'fixture',
                         'uid': 1000, 'root': '/home/fixture/' + char}}
             for char in ('b', 'c')]
    sources = [win] + linux
    archive, digest = q.download('otel', cache, True)
    with tempfile.TemporaryDirectory(prefix='nook-config-fixture-') as temporary:
        base = Path(temporary)
        private = base / archive.name
        shutil.copyfile(archive, private)
        require(q.sha256(private) == digest, 'private OTel package digest mismatch')
        q.unpack(private, base / 'package')
        exe = q.unique_file(base / 'package', 'otelcol-contrib.exe')
        spool = base / 'spool'; spool.mkdir()
        storage = base / 'queue'; storage.mkdir()
        cfg = make_config(sources, {s['id']: 'f' * 64 for s in sources}, spool, storage,
                          '2026-12-18T01:00:00.000Z')
        path = base / 'collector.json'
        path.write_text(json.dumps(cfg, indent=2), encoding='utf-8')
        result = subprocess.run([str(exe), 'validate', '--config', str(path)],
                                cwd=base, capture_output=True, timeout=45)
        if result.returncode:
            # This invocation uses synthetic values only, no native event data.
            print(result.stderr.decode('utf-8', 'replace')[:8192], flush=True)
        require(result.returncode == 0, 'production-shaped OTel config rejected')
    print('PASS production-shaped OTel config validation (no services started).')


def main():
    ap = argparse.ArgumentParser()
    sub = ap.add_subparsers(dest='action', required=True)
    stage = sub.add_parser('stage-windows'); stage.add_argument('cache', type=Path); stage.add_argument('destination', type=Path)
    generate = sub.add_parser('config'); generate.add_argument('plan', type=Path); generate.add_argument('destination', type=Path)
    fixture = sub.add_parser('validate-fixture'); fixture.add_argument('cache', type=Path)
    diag = sub.add_parser('diagnose'); diag.add_argument('path', type=Path)
    args = ap.parse_args()
    try:
        if args.action == 'stage-windows':
            stage_windows(args.cache, args.destination)
        elif args.action == 'validate-fixture':
            validate_fixture(args.cache)
        elif args.action == 'diagnose':
            q.collector_diagnostics(args.path)
        else:
            config = config_from_plan(json.loads(args.plan.read_text(encoding='utf-8-sig')))
            with args.destination.open('x', encoding='utf-8') as stream:
                json.dump(config, stream, indent=2)
        print('Native telemetry configuration step passed.')
    except Exception as exc:
        # Error classes only: the plan contains credentials and private paths.
        print('Native telemetry configuration failed: ' + type(exc).__name__)
        raise SystemExit(1)


if __name__ == '__main__':
    main()
