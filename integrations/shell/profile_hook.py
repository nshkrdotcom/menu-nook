"""Owner-opted-in startup hook editor. Never print existing profile contents."""
import argparse
import codecs
import os
from pathlib import Path
import shutil
import stat
import sys
import tempfile

START = '# >>> Jarvis tool observation >>>'
END = '# <<< Jarvis tool observation <<<'
MAX_BYTES = 1024 * 1024


def hook_body(kind, startup):
    if not isinstance(startup, str) or not startup or any(c in startup for c in '\r\n\0'):
        raise ValueError('invalid startup script path')
    # Appended source code is ASCII even when a profile has no encoding BOM.
    # Refuse an unsupported path rather than corrupt a user's startup file.
    startup.encode('ascii')
    if kind == 'bash':
        quoted = "'" + startup.replace("'", "'\"'\"'") + "'"
        # .profile may also be read by a POSIX shell, so the outer guard is POSIX.
        return ('if [ -n "${BASH_VERSION:-}" ]; then\n'
                '    case $- in\n'
                '        *i*) [ ! -r ' + quoted + ' ] || . ' + quoted + ' ;;\n'
                '    esac\n'
                'fi')
    quoted = "'" + startup.replace("'", "''") + "'"
    return ('if (Test-Path -LiteralPath ' + quoted + ' -PathType Leaf) {\n'
            '    & ' + quoted + ' -Startup\n'
            '}')


def edit(raw, kind, startup, remove=False):
    """Only edit an exact owned block; retain every unrelated byte."""
    if len(raw) > MAX_BYTES:
        raise ValueError('startup file exceeds size limit')
    bom, encoding = b'', 'latin-1'
    if raw.startswith((codecs.BOM_UTF32_LE, codecs.BOM_UTF32_BE)):
        raise ValueError('unsupported startup encoding')
    for prefix, enc in ((codecs.BOM_UTF8, 'utf-8'), (codecs.BOM_UTF16_LE, 'utf-16-le'),
                        (codecs.BOM_UTF16_BE, 'utf-16-be')):
        if raw.startswith(prefix):
            if kind == 'bash':
                raise ValueError('Bash startup file has a BOM')
            bom, encoding = prefix, enc
            break
    content = raw[len(bom):].decode(encoding, errors='strict')
    if '\0' in content:
        raise ValueError('unsupported startup encoding')
    # Use the file's existing line ending, without normalizing the owner code.
    newline = '\r\n' if kind == 'powershell' and ('\r\n' in content or not content) else '\n'
    body = hook_body(kind, startup)
    template = '\n' + START + '\n' + body + '\n' + END + '\n'
    matches = [template.replace('\n', ending) for ending in ('\n', '\r\n')]
    if START in content or END in content:
        if content.count(START) != 1 or content.count(END) != 1:
            raise ValueError('duplicate or damaged Jarvis startup markers')
        owned = [candidate for candidate in matches if candidate in content]
        if len(owned) != 1:
            raise ValueError('Jarvis startup block was edited; refusing to overwrite it')
        if remove:
            content = content.replace(owned[0], '', 1)
    elif not remove:
        content += template.replace('\n', newline)
    return bom + content.encode(encoding, errors='strict')


def ordinary(path, *, directory=False):
    """Reject links, reparse points and multiply linked files."""
    try:
        info = path.lstat()
    except FileNotFoundError:
        return None
    if stat.S_ISLNK(info.st_mode) or getattr(info, 'st_file_attributes', 0) & 0x400:
        raise ValueError('linked startup path')
    if directory and not stat.S_ISDIR(info.st_mode):
        raise ValueError('startup parent is not a directory')
    if not directory and (not stat.S_ISREG(info.st_mode) or info.st_nlink != 1):
        raise ValueError('startup file is not a single ordinary file')
    if not directory and hasattr(os, 'getuid') and info.st_uid != os.getuid():
        raise ValueError('startup file is not owned by the current user')
    return info


def read_profile(path):
    if not path.is_absolute() or '..' in path.parts:
        raise ValueError('startup path must be absolute')
    for parent in reversed(path.parents):
        ordinary(parent, directory=True)
    info = ordinary(path)
    if info is None:
        return None, b''
    with path.open('rb') as stream:
        data = stream.read(MAX_BYTES + 1)
    if len(data) > MAX_BYTES:
        raise ValueError('startup file exceeds size limit')
    return info, data


def plan(paths, kind, startup, remove):
    changes = []
    for path in paths:
        info, original = read_profile(path)
        updated = edit(original, kind, startup, remove)
        if updated != original:
            changes.append((path, info, original, updated))
    return changes


def apply_change(path, info, original, updated):
    # All paths are preflighted first. Recheck immediately before the write.
    path.parent.mkdir(parents=True, exist_ok=True)
    latest, actual = read_profile(path)
    if (latest is None) != (info is None) or actual != original or (
            info is not None and (latest.st_ino, latest.st_dev) != (info.st_ino, info.st_dev)):
        raise ValueError('startup file changed during setup')
    fd, name = tempfile.mkstemp(prefix='.jarvis-startup-', dir=path.parent)
    tmp = Path(name)
    try:
        with os.fdopen(fd, 'wb') as stream:
            stream.write(updated)
            stream.flush()
            os.fsync(stream.fileno())
        if info is not None:
            if os.name == 'nt':
                # ReplaceFile preserves the existing Windows file's security
                # descriptor and attributes. Do not ignore merge errors.
                import ctypes
                from ctypes import wintypes
                replace = ctypes.WinDLL('kernel32', use_last_error=True).ReplaceFileW
                replace.argtypes = [wintypes.LPCWSTR] * 3 + [wintypes.DWORD, wintypes.LPVOID, wintypes.LPVOID]
                replace.restype = wintypes.BOOL
                if not replace(str(path), str(tmp), None, 0, None, None):
                    raise OSError(ctypes.get_last_error(), 'startup file replace failed')
            else:
                shutil.copystat(path, tmp, follow_symlinks=False)
                os.replace(tmp, path)
        else:
            # Never overwrite a file created after preflight.
            if os.name == 'nt':
                os.rename(tmp, path)
            else:
                os.link(tmp, path)
                tmp.unlink()
    finally:
        if tmp.exists():
            tmp.unlink()


def bash_profiles(home, remove=False):
    # Bash reads only the first existing login file. Do not create a file that
    # would mask an existing .profile. Disable checks all conventional files.
    rc = home / '.bashrc'
    login = [home / name for name in ('.bash_profile', '.bash_login', '.profile')]
    if remove:
        return [rc] + login
    selected = next((p for p in login if os.path.lexists(p)), login[-1])
    return [rc, selected]


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('--kind', required=True, choices=('bash', 'powershell'))
    parser.add_argument('--startup', required=True)
    parser.add_argument('--profile', action='append', type=Path, default=[])
    parser.add_argument('--remove', action='store_true')
    parser.add_argument('--apply', action='store_true')
    args = parser.parse_args()
    try:
        startup = Path(args.startup)
        if not startup.is_absolute() or not startup.is_file():
            raise ValueError('startup script unavailable')
        if args.kind == 'bash':
            if args.profile or not os.environ.get('WSL_DISTRO_NAME'):
                raise ValueError('select the current WSL owner shell')
            paths = bash_profiles(Path.home(), args.remove)
        else:
            if not args.profile:
                raise ValueError('select exact owner PowerShell startup files')
            paths = list(dict.fromkeys(args.profile))
        # Include the exact file name for a blocker, never its contents.
        changes = []
        for path in paths:
            try:
                changes.extend(plan([path], args.kind, args.startup, args.remove))
            except (OSError, ValueError) as exc:
                print(f'Jarvis startup setup blocked at {path}: {type(exc).__name__}: {exc.args[0]}', file=sys.stderr)
                return 1
        if args.apply:
            for change in changes:
                apply_change(*change)
        print(f'{args.kind}: {len(changes)} startup file(s) ' + ('updated' if args.apply else 'to update'))
    except (OSError, ValueError) as exc:
        print(f'Jarvis startup setup failed: {type(exc).__name__}', file=sys.stderr)
        return 1
    return 0


if __name__ == '__main__':
    sys.exit(main())
