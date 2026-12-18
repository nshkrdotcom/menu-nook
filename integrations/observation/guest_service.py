#!/usr/bin/env python3
"""Own Tetragon's lifecycle, not its sensors or durable logging implementation."""
import argparse
import hashlib
import importlib.util
import json
import os
import tempfile
import uuid
from pathlib import Path
import re
import shutil
import signal
import subprocess
import time

HOME = Path('/usr/local/lib/jarvis-native-process')
UNIT = Path('/etc/systemd/system/jarvis-native-process.service')
BOOT = Path('/proc/sys/kernel/random/boot_id')
FIELDS = ('process.exec_id,process.parent_exec_id,process.pid,process.uid,process.binary,'
          'process.cwd,process.ns.pid.inum,process.ns.mnt.inum,parent.exec_id')


def require(condition, message):
    if not condition:
        raise ValueError(message)


def scope_filters(uid, roots, pid, mnt):
    require(type(uid) is int and 0 < uid < 2**32 and 0 < pid < 2**32 and 0 < mnt < 2**32, 'invalid owner identity')
    require(roots and all(re.fullmatch(r'/home/(?:[A-Za-z0-9_.-]+/)*[A-Za-z0-9_.-]+', x) and not any(p in ('.','..') for p in x.split('/')) for x in roots), 'invalid roots')
    filters = []
    for event, name in [('PROCESS_EXEC', 'process_exec'), ('PROCESS_EXIT', 'process_exit')]:
        p = name + '.process'
        scope = ' || '.join(f'({p}.cwd == {json.dumps(root)} || {p}.cwd.startsWith({json.dumps(root + "/")}))' for root in roots)
        expr = f'{p}.uid == {uid}u && {p}.ns.pid.inum == {pid}u && {p}.ns.mnt.inum == {mnt}u && ({scope})'
        filters.append(json.dumps({'event_set': [event], 'cel_expression': [expr]}))
    masks = [json.dumps({'event_set': [event], 'fields': FIELDS + extra, 'action': 'INCLUDE'})
             for event, extra in [('PROCESS_EXEC', ''), ('PROCESS_EXIT', ',status,signal,time')]]
    return '\n'.join(filters), '\n'.join(masks)


def ns():
    return tuple(Path('/proc/self/ns/' + x).stat().st_ino for x in ('pid', 'mnt'))


def ordinary(path):
    require(path.is_absolute(), 'absolute path required')
    for p in [path, *path.parents]:
        require(not p.is_symlink(), 'linked path')


def allowed(config):
    try:
        profile = Path(config['profile']); ordinary(profile)
        pause = profile.parent / 'guest-collection.paused'
        if pause.exists() or pause.is_symlink():
            return None
        if hashlib.sha256(profile.read_bytes()).hexdigest() != config['profile_sha256']:
            return None
        epoch_file = profile.parent / 'guest-collection.epoch'; ordinary(epoch_file)
        epoch = epoch_file.read_text().strip()
        return epoch if re.fullmatch(r'[a-f0-9]{32}', epoch) else None
    except (OSError, ValueError):
        return None


def log_dir(spool):
    ordinary(spool)
    boot = BOOT.read_text().strip(); pid, mnt = ns()
    require(re.fullmatch(r'[a-f0-9-]{36}', boot), 'invalid boot identity')
    path = spool / f'{boot}_{pid}_{mnt}'
    # Bound retained epochs without silently deleting unacknowledged files.
    require(path.is_dir() or len(list(spool.iterdir())) < 8, 'native export epoch capacity reached')
    ordinary(path); path.mkdir(exist_ok=True)
    return path


def command(exe, library, config, destination, bpf_dir='jarvis-native-process'):
    pid, mnt = ns()
    allow, fields = scope_filters(config['uid'], config['roots'], pid, mnt)
    return [str(exe), '--bpf-lib', str(library), '--bpf-dir', bpf_dir,
            '--server-address=', '--health-server-address=', '--metrics-server=', '--gops-address=', '--pprof-address=',
            '--enable-process-environment-variables=false', '--enable-process-ns=true', '--enable-k8s-api=false', '--enable-cri=false',
            '--export-filename', str(destination / 'events.jsonl'), '--export-file-max-size-mb=8', '--export-file-max-backups=3',
            '--export-allowlist', allow, '--export-denylist=', '--field-filters', fields]


def stop(child):
    if child is not None and child.poll() is None:
        child.terminate()
        try:
            child.wait(timeout=20)
        except subprocess.TimeoutExpired:
            child.kill(); child.wait()


def run():
    require(os.geteuid() == 0, 'root service required')
    config = json.loads((HOME / 'owner.json').read_text())
    exe = Path(config['exe']); library = Path(config['library']); spool = Path(config['spool'])
    child = None; fence = None; quitting = False
    def terminate(*_):
        nonlocal quitting
        quitting = True
    signal.signal(signal.SIGTERM, terminate); signal.signal(signal.SIGINT, terminate)
    try:
        while not quitting:
            current = allowed(config)
            if child is not None and (current != fence or current is None):
                stop(child); child = None
            if child is not None and child.poll() is not None:
                raise RuntimeError('Tetragon stopped; collection unavailable')
            if current is not None and child is None:
                directory = log_dir(spool)
                child = subprocess.Popen(command(exe, library, config, directory), stdin=subprocess.DEVNULL,
                                         stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd=HOME)
                fence = current
            time.sleep(1)
    finally:
        stop(child)


def preflight():
    require(os.geteuid() == 0 and 'microsoft' in os.uname().release.lower(), 'stock WSL root required')
    require(not HOME.exists() and not UNIT.exists(), 'existing owned service; disable/remove before fresh installation')
    require(Path('/sys/kernel/btf/vmlinux').is_file(), 'kernel BTF missing')
    for p in ('/etc/tetragon', '/usr/local/lib/tetragon', '/usr/lib/tetragon', '/sys/fs/bpf/tetragon', '/var/lib/tetragon'):
        require(not Path(p).exists(), 'unmanaged Tetragon state')
    for p in Path('/proc').glob('[0-9]*/comm'):
        try:
            require(p.read_text().strip() != 'tetragon', 'unmanaged running Tetragon')
        except OSError:
            pass


def qualify_policy(exe, library, config):
    # Test the production CEL and field masks with exclusively synthetic events.
    # Neither arguments nor parent payloads are written by this policy.
    import pwd
    uid = config['uid']; gid = pwd.getpwuid(uid).pw_gid
    with tempfile.TemporaryDirectory(prefix='.jarvis-native-fixture-', dir='/home') as name:
        base = Path(name); base.chmod(0o755)
        inside = base / 'inside'; outside = base / 'outside'
        inside.mkdir(mode=0o755); outside.mkdir(mode=0o755)
        output = HOME / 'policy-test'; output.mkdir(mode=0o700)
        test_config = dict(config, roots=[str(inside)])
        child = subprocess.Popen(command(exe, library, test_config, output, 'jarvis-policy-' + uuid.uuid4().hex),
                                 stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, cwd=HOME)
        expected = set(); pid, mnt = ns()
        def launch(cwd, as_uid, as_gid, label):
            path = base / (label + '-' + uuid.uuid4().hex)
            shutil.copyfile('/bin/bash', path); path.chmod(0o755)
            r = subprocess.run([str(path), '--noprofile', '--norc', '-c', 'exit 37', 'synthetic-argument'], cwd=cwd,
                               user=as_uid, group=as_gid, extra_groups=[], env={'PATH':'/usr/bin:/bin','LANG':'C'},
                               stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=5)
            require(r.returncode == 37, 'fixture exit status')
            return str(path)
        try:
            deadline = time.monotonic() + 100; next_probe = 0
            while time.monotonic() < deadline:
                require(child.poll() is None, 'Tetragon policy failed to start')
                if time.monotonic() >= next_probe:
                    expected.add(launch(inside,uid,gid,'inside'))
                    launch(outside,uid,gid,'outside'); launch(inside,0,0,'wrong-uid')
                    next_probe = time.monotonic() + 4
                rows = []
                path = output / 'events.jsonl'
                if path.exists():
                    raw = path.read_bytes()
                    require(b'synthetic-argument' not in raw and b'"arguments"' not in raw and b'"environment"' not in raw, 'private fields in policy export')
                    for line in raw.splitlines():
                        try: rows.append(json.loads(line))
                        except ValueError: pass
                starts = {}; exits = {}
                for row in rows:
                    event = row.get('process_exec') or row.get('process_exit')
                    require(isinstance(event,dict) and isinstance(row.get('time'),str), 'missing native timestamp')
                    p = event['process']; n = p.get('ns',{})
                    require(p.get('binary') in expected and p.get('cwd') == str(inside) and p.get('uid') == uid, 'out-of-scope event exported')
                    require(n.get('pid',{}).get('inum') == pid and n.get('mnt',{}).get('inum') == mnt, 'namespace mismatch')
                    if 'process_exec' in row: starts[p['exec_id']] = p
                    else: exits[p['exec_id']] = event
                if any(exits[k].get('status',0) == 37 for k in starts.keys() & exits.keys()):
                    print('PASS Tetragon production UID/root/namespace policy, exact exit and argument-free export', flush=True)
                    return
                time.sleep(.25)
            raise RuntimeError('Production CEL or export mask did not qualify')
        finally:
            stop(child); shutil.rmtree(output)


def install(plan, archive):
    preflight()
    config = json.loads(plan.read_text(encoding='utf-8-sig'))
    require(config['uid'] > 0 and all(Path(x).is_dir() for x in config['roots']), 'missing guest roots')
    scope_filters(config['uid'], config['roots'], *ns())
    ordinary(Path(config['profile'])); ordinary(Path(config['spool']))
    require(hashlib.sha256(Path(config['profile']).read_bytes()).hexdigest() == config['profile_sha256'], 'profile changed')
    require((Path(config['profile']).parent / 'guest-collection.paused').is_file(), 'installation must begin paused')
    # Private copied archive must verify against the exact previously qualified digest.
    spec = importlib.util.spec_from_file_location('qualified', Path(__file__).resolve().with_name('qualification.py'))
    q = importlib.util.module_from_spec(spec); spec.loader.exec_module(q)
    HOME.mkdir(mode=0o700)
    try:
        private = HOME / archive.name
        shutil.copyfile(archive, private); private.chmod(0o600)
        require(q.sha256(private) == q.PIN_DIGESTS['tetragon', False], 'Tetragon digest mismatch')
        package = HOME / 'package'; q.unpack(private, package); private.unlink()
        exe = q.unique_file(package, 'tetragon')
        objects = list(package.rglob('bpf_execve*.o'))
        require(objects and len({p.parent for p in objects}) == 1, 'unexpected BPF package')
        qualify_policy(exe, objects[0].parent, config)
        config.update(exe=str(exe), library=str(objects[0].parent))
        shutil.copyfile(__file__, HOME / 'guest_service.py')
        (HOME / 'owner.json').write_text(json.dumps(config)); (HOME / 'owner.json').chmod(0o600)
        with UNIT.open('x') as stream:
            stream.write('[Unit]\nDescription=Jarvis owned Tetragon process export\nAfter=local-fs.target\n'
                         '[Service]\nType=simple\nExecStart=/usr/bin/python3 -I -B /usr/local/lib/jarvis-native-process/guest_service.py run\n'
                         'Restart=on-failure\nRestartSec=10\nTimeoutStopSec=30\nUMask=0077\n'
                         '[Install]\nWantedBy=multi-user.target\n')
        subprocess.run(['systemctl', 'daemon-reload'], check=True)
        subprocess.run(['systemctl', 'enable', '--now', 'jarvis-native-process.service'], check=True)
    except BaseException:
        # Explicit remove can also clean an interrupted installation.
        raise


def remove():
    require(os.geteuid() == 0, 'root required')
    if UNIT.exists():
        require(not UNIT.is_symlink() and '/usr/local/lib/jarvis-native-process/guest_service.py run' in UNIT.read_text(), 'unmanaged service')
        subprocess.run(['systemctl', 'disable', '--now', 'jarvis-native-process.service'], check=True)
        UNIT.unlink(); subprocess.run(['systemctl', 'daemon-reload'], check=True)
    if HOME.exists():
        require(not HOME.is_symlink() and HOME.stat().st_uid == 0, 'unmanaged directory')
        shutil.rmtree(HOME)


if __name__ == '__main__':
    ap = argparse.ArgumentParser(); sub = ap.add_subparsers(dest='action', required=True)
    sub.add_parser('run'); sub.add_parser('remove'); sub.add_parser('preflight')
    i = sub.add_parser('install'); i.add_argument('plan', type=Path); i.add_argument('archive', type=Path)
    args = ap.parse_args()
    try:
        if args.action == 'run': run()
        elif args.action == 'remove': remove()
        elif args.action == 'preflight': preflight()
        else: install(args.plan, args.archive)
    except Exception as exc:
        print('Native guest service failed: ' + type(exc).__name__, flush=True)
        raise SystemExit(1)
