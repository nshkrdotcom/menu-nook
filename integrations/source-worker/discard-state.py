"""Explicit development reset of the application-owned guest spool only."""
import fcntl
import os
from pathlib import Path
import stat
import sys


def discard(base):
    if not os.path.lexists(base):
        return
    st = base.lstat()
    if (not stat.S_ISDIR(st.st_mode) or st.st_uid != os.getuid()
            or st.st_mode & 0o077 or base.resolve() != base.absolute()):
        raise PermissionError('unsafe recorder directory')
    lock = base / 'collector.lock'
    fd = os.open(lock, os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    try:
        fcntl.flock(fd, fcntl.LOCK_EX | fcntl.LOCK_NB)
        entries = list(base.iterdir())
        for item in entries:
            st = item.lstat()
            if not stat.S_ISREG(st.st_mode) or st.st_uid != os.getuid() or st.st_nlink != 1:
                raise PermissionError('unsafe recorder entry')
        for item in entries:
            if item != lock:
                item.unlink()
        lock.unlink()
        base.rmdir()
    finally:
        os.close(fd)


if __name__ == '__main__':
    if sys.argv[1:] != ['--discard'] or os.getuid() == 0:
        raise SystemExit('Explicit ordinary-user --discard required.')
    discard(Path.home() / '.local/state/jarvis-guest')
