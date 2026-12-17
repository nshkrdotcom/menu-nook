"""Submit only explicitly enrolled, bounded tool lifecycle metadata.

No shell history, arguments, output, environment dump, or local transcript.
The existing Windows publisher and ProfileGate still decide admission.
"""
import argparse
import json
import os
from pathlib import Path
import re
import subprocess
import sys

TOOLS = ('git', 'gh', 'mix', 'cargo', 'cmake', 'ninja', 'msbuild', 'dotnet',
         'npm', 'python', 'node', 'wsl')
ID = re.compile(r'[0-9a-f]{32}\Z')
DISTRO = re.compile(r'[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\Z')


def choose_source(profile, distro, cwd):
    """Return the unique most-specific existing Bash grant, or None."""
    if not DISTRO.fullmatch(distro) or not cwd.is_absolute():
        return None
    # A maintenance fence is conservative: even an inaccessible marker must
    # not be interpreted as permission to capture.
    try:
        (profile / 'guest-collection.paused').lstat()
        return None
    except FileNotFoundError:
        pass
    with (profile / 'profile.json').open('rb') as stream:
        raw = stream.read(65537)
    if len(raw) > 65536:
        return None
    selections = json.loads(raw)['continuous_sources']
    if not isinstance(selections, list) or len(selections) > 24:
        return None
    candidates = []
    for selection in selections:
        if selection.get('kind') != 'bash':
            continue
        target = selection.get('target', {})
        if target.get('environment') != 'wsl' or target.get('distribution') != distro:
            continue
        root_text = target.get('root')
        source = selection.get('id')
        if not isinstance(source, str) or not ID.fullmatch(source):
            continue
        if not isinstance(root_text, str) or not root_text.startswith('/home/'):
            continue
        root = Path(root_text)
        if (len(root.parts) < 4 or str(root) != root_text or '..' in root.parts
                or len(root_text.encode()) > 1024):
            continue
        try:
            if root.resolve(strict=True) != root or not root.is_dir():
                continue
        except OSError:
            continue
        if cwd == root or root in cwd.parents:
            candidates.append((len(root.parts), source))
    if not candidates:
        return None
    candidates.sort(reverse=True)
    if len(candidates) > 1 and candidates[0][0] == candidates[1][0]:
        return None
    source = candidates[0][1]
    # The live capability is issued by the provider, never by this adapter.
    if not (profile / 'delivery' / ('publication-' + source + '.page')).is_file():
        return None
    return source


def submit(args):
    if not ID.fullmatch(args.session) or not ID.fullmatch(args.run):
        raise ValueError('invalid identity')
    cwd = Path.cwd().resolve(strict=True)
    if len(str(cwd).encode()) > 1024:
        return
    source = choose_source(Path(args.profile), args.distro, cwd)
    if args.operation == 'result' and (source is None or source != args.source):
        raise RuntimeError('result source unavailable')
    if source is None:
        return
    data = dict(operation=args.operation, run=args.run, tool=args.tool)
    if args.operation == 'result':
        if args.exit_code is None or not 0 <= args.exit_code <= 255:
            raise ValueError('invalid exit code')
        data['exit_code'] = args.exit_code
    report = dict(session=args.session, scope=[args.distro, str(cwd)], data=data)
    publisher = Path(args.publisher)
    if not publisher.is_absolute() or not publisher.is_file():
        raise ValueError('publisher unavailable')
    completed = subprocess.run(
        [str(publisher), 'publish', args.windows_profile, source],
        input=json.dumps(report, ensure_ascii=True, separators=(',', ':')).encode('ascii'),
        stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL, timeout=7,
        check=False,
    )
    if completed.returncode != 0:
        raise RuntimeError('publication not confirmed')
    if args.operation == 'start':
        print(source)


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--profile', required=True)
    parser.add_argument('--windows-profile', required=True)
    parser.add_argument('--publisher', required=True)
    parser.add_argument('--distro', required=True)
    parser.add_argument('--session', required=True)
    parser.add_argument('--run', required=True)
    parser.add_argument('--tool', choices=TOOLS, required=True)
    parser.add_argument('operation', choices=('start', 'result'))
    parser.add_argument('--source')
    parser.add_argument('--exit-code', type=int)
    args = parser.parse_args()
    try:
        submit(args)
    except (OSError, ValueError, KeyError, TypeError, AttributeError, RuntimeError, subprocess.SubprocessError):
        # Never print the profile, report, capability, cwd or exception payload.
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
