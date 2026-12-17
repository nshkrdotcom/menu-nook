#!/usr/bin/env python3
"""Owner-selected, metadata-only WSL inventory collector and durable delivery spool.

This is not a second Journal. The queue is removed only by the Windows receipt
path. Snapshot differences are observations at scan time, not an audit of every
filesystem operation. No file contents, links, command lines or environment data.
"""
import argparse
import ctypes
from collections import defaultdict, deque
from concurrent.futures import ThreadPoolExecutor
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import struct
import subprocess
import sys
import time
import uuid

# Inventory capacity is independent of the undelivered observation budget.
MAX_FILES = 200_000
MAX_PENDING = 50_000
MAX_ENTRIES = 1_000_000
MAX_SCAN_SECONDS = 120
INTERVAL = 5  # Minimum retry / dirty-root scan interval.
QUIET_INTERVAL = 60  # Full reconciliation even without a notification.
MAX_WATCH_DIRS = 32_768  # Per root; kernel exhaustion falls back to polling.
MAX_READ_ITEMS = 32  # Existing retained-page contract, not a new Journal format.
# ASCII JSON is an upper bound on the encoded path bytes. Leave room for
# host evidence fields, origins and the base64 protected-page envelope.
READ_EVENT_BYTES = 12_288
SCAN_WORKERS = 3
SCAN_WAVE = 128
PRESSURE_HEADROOM = 2048
HEX = re.compile(r"[0-9a-f]{32}\Z")
BINDING = re.compile(r"[A-Za-z0-9][A-Za-z0-9_.-]{0,63}\Z")
EXCLUDED = {"node_modules", "target", "_build", "deps", "appdata", "private",
            "build", "dist", "venv", "__pycache__", "htmlcov"}


class ScanLimit(OverflowError):
    """Controlled limit code; never expose private paths or exception details."""


def now():
    return time.time_ns() // 1000


def encode(value):
    return json.dumps(value, ensure_ascii=True, separators=(",", ":"))


def bounded_json(path):
    with path.open("rb") as stream:
        data = stream.read(65_537)
    if len(data) > 65_536:
        raise ValueError("configuration limit")
    return json.loads(data)


def excluded(name):
    lower = name.lower()
    return (lower.startswith(".") or lower in EXCLUDED or
            any(x in lower for x in ("credential", "secret", "token", "password", "id_rsa", "id_ed25519")) or
            lower.endswith((".pem", ".key", ".pfx", ".p12", ".env")))


def safe_label(value):
    try:
        return (0 < len(value.encode("utf-8")) <= 2048 and
                not any(c in value for c in ("\\", ":", "\x00")) and
                all(p not in ("", ".", "..") and not excluded(p) for p in value.split("/")) and
                not any(ord(c) < 32 or ord(c) == 127 for c in value))
    except UnicodeError:
        return False


def scope_valid(s):
    return (isinstance(s, dict) and set(s) == {"kind", "id", "binding", "target"} and
            s["kind"] == "ubuntu-files" and isinstance(s["id"], str) and HEX.fullmatch(s["id"]) and
            isinstance(s["binding"], str) and BINDING.fullmatch(s["binding"]) and
            isinstance(s["target"], dict) and set(s["target"]) == {"environment", "distribution", "root", "watch"} and
            s["target"]["environment"] == "wsl" and s["target"]["watch"] is True and
            isinstance(s["target"]["distribution"], str) and
            isinstance(s["target"]["root"], str))


def safe_root(value):
    root = Path(value)
    if (not root.is_absolute() or len(root.parts) < 4 or root.parts[1] != "home" or
            any(p == ".." or excluded(p) for p in root.parts[1:]) or
            Path.home().resolve().is_relative_to(root)):
        raise ValueError("unsafe root")
    for parent in (root, *root.parents):
        if not stat.S_ISDIR(parent.lstat().st_mode):
            raise ValueError("linked root")
    if root.resolve(strict=True) != root:
        raise ValueError("linked root")
    return root


class Authority:
    """Exact opt-in and profile fingerprint on the Windows-owned filesystem.

    Missing/unreadable/changed authority or a pause marker stops acquisition.
    A stopped Windows provider alone does not revoke this standing permission.
    """
    def __init__(self, profile, distro):
        self.profile = Path(profile)
        self.distro = distro

    def epoch(self):
        try:
            if os.path.lexists(self.profile / "guest-collection.paused"):
                return None
            with (self.profile / "guest-collection.epoch").open("r", encoding="ascii") as stream:
                token = stream.read(34).strip()
            return token if HEX.fullmatch(token) else None
        except (OSError, UnicodeError):
            return None

    def selections(self):
        try:
            if self.epoch() is None:
                return None
            consent = bounded_json(self.profile / "guest-collection.json")
            with (self.profile / "profile.json").open("rb") as stream:
                raw = stream.read(65_537)
            if (len(raw) > 65_536 or consent.get("version") != 1 or
                    consent.get("profile_sha256") != hashlib.sha256(raw).hexdigest()):
                return None
            enrolled = json.loads(raw).get("continuous_sources", [])
            selected = consent.get("sources")
            if (not isinstance(selected, list) or len(selected) > 24 or
                    not all(scope_valid(s) and s in enrolled for s in selected) or
                    len({s["id"] for s in selected}) != len(selected)):
                return None
            return [s for s in selected if s["target"]["distribution"] == self.distro]
        except (OSError, ValueError, TypeError, KeyError, AttributeError):
            return None

    def permits(self, selection, epoch=None):
        current = self.selections()
        return (current is not None and selection in current and
                (epoch is None or self.epoch() == epoch))


def private_dir(path):
    path.mkdir(mode=0o700, parents=True, exist_ok=True)
    info = path.lstat()
    if not stat.S_ISDIR(info.st_mode) or info.st_uid != os.getuid() or info.st_mode & 0o077:
        raise PermissionError("unsafe spool directory")
    if path.resolve() != path.absolute():
        raise PermissionError("linked spool directory")
    return path


def state_root():
    return private_dir(Path.home() / ".local/state/jarvis-guest")


def connect(base, selection, create=False):
    if not scope_valid(selection):
        raise ValueError("invalid scope")
    path = base / (selection["id"] + ".sqlite3")
    if not path.exists() and not create:
        raise FileNotFoundError("collector not initialized")
    if not os.path.lexists(path):
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW, 0o600)
        os.close(fd)
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid() or info.st_nlink != 1 or info.st_mode & 0o077:
        raise PermissionError("unsafe spool file")
    db = sqlite3.connect(path, timeout=3, isolation_level=None)
    try:
        db.execute("PRAGMA journal_mode=WAL")
        db.execute("PRAGMA synchronous=FULL")
        db.execute("PRAGMA max_page_count=131072")
        if create:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS identity(singleton INTEGER PRIMARY KEY CHECK(singleton=1),
                    scope TEXT NOT NULL, generation TEXT NOT NULL, ack INTEGER NOT NULL DEFAULT 0,
                    issued INTEGER NOT NULL DEFAULT 0,
                    last_scan INTEGER, issue TEXT, started INTEGER NOT NULL DEFAULT 0);
                CREATE TABLE IF NOT EXISTS inventory(id TEXT PRIMARY KEY, path TEXT NOT NULL,
                    stamp TEXT NOT NULL, size INTEGER NOT NULL);
                CREATE TABLE IF NOT EXISTS pending(seq INTEGER PRIMARY KEY AUTOINCREMENT, event TEXT NOT NULL);
            """)
            db.execute("INSERT OR IGNORE INTO identity(singleton,scope,generation) VALUES(1,?,?)",
                       (encode(selection), uuid.uuid4().hex))
        identity = db.execute("SELECT scope,generation FROM identity WHERE singleton=1").fetchone()
        if not identity or json.loads(identity[0]) != selection:
            raise ValueError("spool belongs to a different selection")
        return db
    except BaseException:
        db.close()
        raise


def git_ignored(repo, children):
    if not children:
        return set()
    # Fixed, read-only Git operation. No command strings or repository hooks.
    paths = [str(p.relative_to(repo)) for p in children]
    raw = b"".join(os.fsencode(p) + b"\0" for p in paths)
    result = subprocess.run(["/usr/bin/git", "--no-optional-locks", "-c", "core.fsmonitor=false",
                             "-c", "core.excludesFile=/dev/null", "-C", str(repo),
                             "check-ignore", "--no-index", "-z", "--stdin"],
                            input=raw, stdout=subprocess.PIPE, stderr=subprocess.DEVNULL,
                            env={"PATH": "/usr/bin:/bin", "GIT_CONFIG_NOSYSTEM": "1",
                                 "GIT_CONFIG_GLOBAL": "/dev/null", "GIT_TERMINAL_PROMPT": "0"}, timeout=5)
    if result.returncode not in (0, 1):
        raise OSError("ignore check unavailable")
    return {repo / os.fsdecode(p) for p in result.stdout.split(b"\0") if p}


class DirectoryWatch:
    """Linux inotify invalidation hints, never original evidence.

    Watch only directories traversed by the authorized inventory. No event
    names are stored, published or used to bypass the normal scope checks.
    A partial watch set, lost notification or kernel limit cannot suppress
    polling. A new watch set is built on every complete reconciliation.
    """
    HEADER = struct.Struct("=iIII")
    OVERFLOW = 0x00004000
    IGNORED = 0x00008000
    SELF_CHANGE = 0x00000C00  # DELETE_SELF, MOVE_SELF
    MASK = (0x00000002 | 0x00000004 | 0x00000008 | 0x00000040 |
            0x00000080 | 0x00000100 | 0x00000200 | SELF_CHANGE |
            0x01000000 | 0x02000000)  # ONLYDIR, DONT_FOLLOW

    def __init__(self):
        self.fd = -1
        self.count = 0
        self.complete = False
        try:
            libc = ctypes.CDLL(None, use_errno=True)
            init = libc.inotify_init1
            init.argtypes = [ctypes.c_int]
            init.restype = ctypes.c_int
            self._add = libc.inotify_add_watch
            self._add.argtypes = [ctypes.c_int, ctypes.c_char_p, ctypes.c_uint32]
            self._add.restype = ctypes.c_int
            self.fd = init(os.O_NONBLOCK | os.O_CLOEXEC)
        except (AttributeError, OSError):
            pass

    def close(self):
        if self.fd >= 0:
            os.close(self.fd)
            self.fd = -1
        self.complete = False

    def add(self, directory):
        if self.fd < 0:
            return
        if (self.count >= MAX_WATCH_DIRS or
                self._add(self.fd, os.fsencode(directory), self.MASK) < 0):
            self.close()
        else:
            self.count += 1

    def changed(self):
        """Bounded, nonblocking invalidation; notification loss forces a scan."""
        if self.fd < 0:
            return True
        dirty = False
        for _ in range(4):
            try:
                data = os.read(self.fd, 65_536)
            except BlockingIOError:
                return dirty
            except OSError:
                self.close()
                return True
            if not data:
                self.close()
                return True
            offset = 0
            while offset + self.HEADER.size <= len(data):
                _, mask, _, length = self.HEADER.unpack_from(data, offset)
                offset += self.HEADER.size
                if offset + length > len(data) or mask & (self.OVERFLOW | self.IGNORED | self.SELF_CHANGE):
                    self.close()
                    return True
                name = os.fsdecode(data[offset:offset + length].split(b"\0", 1)[0])
                offset += length
                # Ignore noise in statically excluded names, except changes
                # to Git ignore policy. Git-ignored names may still wake a scan.
                if not name or not excluded(name) or name in (".gitignore", ".git"):
                    dirty = True
            if offset != len(data):
                self.close()
                return True
            if dirty:
                return True
        # A burst beyond the bounded read budget must not defer reconciliation.
        return True


def inventory(root, allowed=lambda: True, watch=None):
    """Complete bounded traversal or exception. Never reconcile partial scans as removals."""
    root = safe_root(str(root))
    device = root.stat().st_dev
    rows = {}
    visited = 0
    deadline = time.monotonic() + MAX_SCAN_SECONDS

    def check_scan():
        if time.monotonic() > deadline:
            raise ScanLimit("scan_timeout")
        if not allowed():
            raise InterruptedError("scan interrupted")
    # Recognize an enclosing ordinary Git worktree too.
    repo = next((p for p in (root, *root.parents)
                 if (p / ".git").is_dir() and not (p / ".git").is_symlink()), None)
    # Check a bounded wave of directories together. Keep ignored directories
    # pruned before descending, and group by their actual Git worktree.
    # This avoids one Git process per directory without changing the policy.
    frontier = deque([(root, repo)])
    while frontier:
        groups = defaultdict(list)
        for _ in range(min(SCAN_WAVE, len(frontier))):
            directory, repo = frontier.popleft()
            check_scan()
            if directory.resolve(strict=True) != directory or directory.stat().st_dev != device:
                raise OSError("directory changed")
            if (directory / ".git").is_dir() and not (directory / ".git").is_symlink():
                repo = directory
            if watch is not None:
                watch.add(directory)
            with os.scandir(directory) as entries:
                for entry in entries:
                    visited += 1
                    if visited > MAX_ENTRIES:
                        raise ScanLimit("entry_limit")
                    if visited % 256 == 0:
                        check_scan()
                    path = Path(entry.path)
                    if safe_label(str(path.relative_to(root))) and not entry.is_symlink():
                        groups[repo].append(path)
        for repo, children in groups.items():
            for offset in range(0, len(children), 4096):
                check_scan()
                batch = children[offset:offset + 4096]
                ignored = git_ignored(repo, batch) if repo else set()
                for index, path in enumerate(batch):
                    if index % 256 == 0:
                        check_scan()
                    if path in ignored:
                        continue
                    md = path.lstat()
                    if md.st_dev != device or stat.S_ISLNK(md.st_mode):
                        continue
                    if stat.S_ISDIR(md.st_mode):
                        if len(path.relative_to(root).parts) > 64:
                            raise ScanLimit("depth_limit")
                        frontier.append((path, repo))
                    elif stat.S_ISREG(md.st_mode) and md.st_nlink == 1:
                        if path.resolve(strict=True) != path:
                            raise OSError("file changed")
                        key = f"{md.st_dev}-{md.st_ino}"
                        if key in rows:
                            raise OSError("ambiguous identity")
                        rows[key] = (str(path.relative_to(root)), f"{md.st_mtime_ns}-{md.st_ctime_ns}", md.st_size)
                        if len(rows) > MAX_FILES:
                            raise ScanLimit("file_limit")
    check_scan()
    return rows


def append(db, event):
    db.execute("INSERT INTO pending(event) VALUES(?)", (encode(event),))


def mark_issue(db, reason):
    issue, count = db.execute("SELECT issue,(SELECT COUNT(*) FROM pending) FROM identity").fetchone()
    if issue != reason and count < MAX_PENDING:
        # Diagnostic detail stays local; Journal gap vocabulary is unchanged.
        gap = "incomplete" if reason == "incomplete" else "overflow"
        if reason == "scan_timeout":
            gap = "incomplete"
        append(db, {"gap": gap})
    # If absolutely full, retain a deferred overflow indication for recovery.
    next_issue = reason if count < MAX_PENDING or issue == reason else "deferred-overflow"
    db.execute("UPDATE identity SET issue=?", (next_issue,))


def record(identity, path, operation, size, at, previous=None):
    value = {"id": uuid.uuid4().hex, "file_id": identity, "path": path,
             "operation": operation, "size": size, "occurred_us": at}
    if previous is not None:
        value["previous_path"] = previous
    return value


def reconcile(db, rows, allowed, restarted=False):
    """Settle only changes whose corresponding originals fit the durable queue.

    A scan must be complete before any removals are inferred. On queue pressure,
    keep the unrecorded differences out of the baseline, so a subsequent complete
    scan can reconcile them. A checkpoint and last_scan advance only when the
    whole inventory converges. Pending sequence and receipt semantics are intact.
    """
    db.execute("BEGIN IMMEDIATE")
    try:
        if not allowed():
            db.execute("ROLLBACK")
            return False
        old = {i: (p, stamp, size) for i, p, stamp, size in db.execute("SELECT * FROM inventory")}
        started, previous_issue = db.execute("SELECT started,issue FROM identity").fetchone()
        at = now()
        prefix = []
        if restarted:
            prefix.append({"gap": "source_restart"})
        if not started or previous_issue or restarted:
            if previous_issue == "deferred-overflow":
                prefix.append({"gap": "overflow"})
            prefix.append({"gap": "checkpoint"})
        # Remove before adding: intermediate inventory cannot exceed either
        # complete snapshot's size, even when all identities change.
        changes = []
        for i in sorted(old.keys() - rows.keys()):
            path, _, size = old[i]
            changes.append((i, None, "remove", path, size, None))
        for i, row in sorted(rows.items()):
            path, stamp, size = row
            previous = old.get(i)
            if previous is None:
                operation = "reconcile" if not started or previous_issue else "create"
            elif previous[0] != path:
                operation = "rename"
            elif previous != row:
                operation = "modify"
            else:
                continue
            changes.append((i, row, operation, path, size, previous[0] if operation == "rename" else None))
        count = db.execute("SELECT COUNT(*) FROM pending").fetchone()[0]
        complete = count + len(prefix) + len(changes) <= MAX_PENDING - 1
        if complete:
            for event in prefix:
                append(db, event)
            selected = changes
        else:
            # Reserve a slot for a future gap. Pressure indicates that the
            # complete diff cannot be represented at this instant, not a count
            # of lost events. Existing queue entries are never overwritten.
            mark_issue(db, "queue_pressure")
            free = max(0, MAX_PENDING - 1 - db.execute("SELECT COUNT(*) FROM pending").fetchone()[0])
            if restarted and free:
                append(db, {"gap": "source_restart"})
                free -= 1
            selected = changes[:free]
        for identity, row, operation, path, size, previous in selected:
            append(db, record(identity, path, operation, size, at, previous))
            if row is None:
                db.execute("DELETE FROM inventory WHERE id=?", (identity,))
            else:
                db.execute("INSERT INTO inventory VALUES(?,?,?,?) ON CONFLICT(id) DO UPDATE SET path=excluded.path,stamp=excluded.stamp,size=excluded.size",
                           (identity, *row))
        if complete:
            db.execute("UPDATE identity SET last_scan=?,issue=NULL,started=1", (at,))
        if not allowed():
            db.execute("ROLLBACK")
            return False
        db.execute("COMMIT")
        return complete
    except BaseException:
        if db.in_transaction:
            db.execute("ROLLBACK")
        raise


def issue(db, reason, allowed):
    db.execute("BEGIN IMMEDIATE")
    try:
        if allowed():
            mark_issue(db, reason)
        db.execute("COMMIT" if allowed() else "ROLLBACK")
    except BaseException:
        db.execute("ROLLBACK")
        raise


def read_batch(db, limit=MAX_READ_ITEMS):
    if not isinstance(limit, int) or not 1 <= limit <= MAX_READ_ITEMS:
        raise ValueError("invalid batch limit")
    db.execute("BEGIN IMMEDIATE")
    try:
        generation, ack, issued = db.execute("SELECT generation,ack,issued FROM identity").fetchone()
        rows = db.execute("SELECT seq,event FROM pending ORDER BY seq LIMIT ?",
                          (issued - ack if issued > ack else limit,)).fetchall()
        if issued > ack:
            # Preserve an already issued prefix across upgrade, reconnect,
            # a changed requested limit, or new arrivals. Never re-page it.
            if len(rows) != issued - ack or len(rows) > MAX_READ_ITEMS:
                raise ValueError("issued batch missing")
        else:
            size = 0
            bounded = []
            for row in rows:
                next_size = size + len(row[1].encode("utf-8")) + 1
                if bounded and next_size > READ_EVENT_BYTES:
                    break
                bounded.append(row)
                size = next_size
            rows = bounded
        if rows:
            db.execute("UPDATE identity SET issued=?", (rows[-1][0],))
        health = status(db)
        if [n for n, _ in rows] != list(range(ack + 1, ack + 1 + len(rows))):
            raise ValueError("spool sequence discontinuity")
        result = {"state": "page", "generation": generation, "through": rows[-1][0],
                  "events": [json.loads(event) for _, event in rows]} if rows else {"state": "idle"}
        result["health"] = health
        db.execute("COMMIT")
        return result
    except BaseException:
        db.execute("ROLLBACK")
        raise


def acknowledge(db, generation, through, allowed=lambda: True):
    db.execute("BEGIN IMMEDIATE")
    try:
        current, ack, issued = db.execute("SELECT generation,ack,issued FROM identity").fetchone()
        if not allowed() or generation != current or not isinstance(through, int) or through < 1:
            raise ValueError("invalid receipt")
        if through > ack:
            count = db.execute("SELECT COUNT(*) FROM pending WHERE seq BETWEEN ? AND ?", (ack + 1, through)).fetchone()[0]
            if through != issued or count != through - ack or count > MAX_READ_ITEMS:
                raise ValueError("unissued receipt")
            db.execute("DELETE FROM pending WHERE seq<=?", (through,))
            db.execute("UPDATE identity SET ack=?", (through,))
        if not allowed():
            raise ValueError("authority revoked")
        db.execute("COMMIT")
    except BaseException:
        db.execute("ROLLBACK")
        raise


def status(db):
    generation, ack, scan, issue_name = db.execute("SELECT generation,ack,last_scan,issue FROM identity").fetchone()
    return {"version": 1, "state": "ready" if scan and not issue_name else "degraded", "pending": db.execute("SELECT COUNT(*) FROM pending").fetchone()[0],
            "inventory": db.execute("SELECT COUNT(*) FROM inventory").fetchone()[0],
            "last_scan_us": scan, "issue": issue_name, "acknowledged": ack, "generation": generation}


def scan_source(authority, base, selection, epoch, restarted, watch=None):
    """One root, one writer, no shared SQLite connection across threads."""
    allowed = lambda: epoch is not None and authority.permits(selection, epoch)
    if not allowed():
        return False
    try:
        db = connect(base, selection, create=True)
        try:
            previous_issue, pending = db.execute(
                "SELECT issue,(SELECT COUNT(*) FROM pending) FROM identity").fetchone()
            if (not restarted and previous_issue == "queue_pressure" and
                    pending > MAX_PENDING - min(PRESSURE_HEADROOM, max(1, MAX_PENDING // 4))):
                # Retain the existing explicit pressure gap. Do not repeatedly
                # walk a large tree when almost no differences can settle.
                return allowed()
            checked = [0.0]

            def scan_allowed():
                tick = time.monotonic()
                if tick - checked[0] >= 1:
                    checked[0] = tick
                    return allowed()
                return True

            rows = inventory(selection["target"]["root"], scan_allowed, watch)
            complete = reconcile(db, rows, allowed, restarted)
            authorized = allowed()
            if watch is not None:
                watch.complete = bool(complete and authorized and watch.fd >= 0)
            return authorized
        except ScanLimit as error:
            issue(db, error.args[0], allowed)
        except (OSError, ValueError, OverflowError, subprocess.SubprocessError) as error:
            issue(db, "overflow" if isinstance(error, OverflowError) else "incomplete", allowed)
        finally:
            db.close()
    except (OSError, ValueError, sqlite3.Error):
        print("guest collector: source unavailable", file=sys.stderr, flush=True)
    return False


def run(authority, base, stop=lambda: False):
    # One service per distro/user; bounded parallelism across distinct roots.
    # Idle roots use inotify hints plus periodic full reconciliation. Pressure,
    # incomplete scans and unavailable watches retain the short retry cadence.
    import fcntl
    lock = os.open(base / "collector.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    active = {}
    watching = {}
    try:
        fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
        seen = {}
        due = {}
        with ThreadPoolExecutor(max_workers=SCAN_WORKERS) as pool:
            while not stop():
                selections = authority.selections() or []
                epoch = authority.epoch()
                current = {s["id"]: s for s in selections} if epoch else {}
                tick = time.monotonic()
                for key, (watch, selection, watched_epoch, earliest) in list(watching.items()):
                    if current.get(key) != selection or epoch != watched_epoch:
                        watch.close()
                        del watching[key]
                        due.pop(key, None)
                    elif watch.changed():
                        due[key] = min(due[key], max(tick, earliest))
                for key, (future, selection, submitted_epoch, watch) in list(active.items()):
                    if future.done():
                        valid = (future.result() and current.get(key) == selection and
                                 epoch == submitted_epoch)
                        del active[key]
                        if valid:
                            seen[key] = (selection, submitted_epoch)
                            if watch.complete:
                                watching[key] = (watch, selection, epoch, tick + INTERVAL)
                                due[key] = tick + QUIET_INTERVAL
                                continue
                        watch.close()
                        due[key] = tick + INTERVAL
                seen = {k: v for k, v in seen.items() if current.get(k) == v[0] and v[1] == epoch}
                due = {k: v for k, v in due.items() if k in current}
                candidates = sorted((k for k in current if k not in active and due.get(k, 0) <= tick),
                                    key=lambda k: due.get(k, 0))
                for key in candidates[:SCAN_WORKERS - len(active)]:
                    selection = current[key]
                    if key in watching:
                        watching.pop(key)[0].close()
                    watch = DirectoryWatch()
                    future = pool.submit(scan_source, authority, base, selection, epoch,
                                         seen.get(key) != (selection, epoch), watch)
                    active[key] = (future, selection, epoch, watch)
                time.sleep(0.25)
    finally:
        # Executor has joined active writers before descriptors are released.
        for watch, *_ in watching.values():
            watch.close()
        for *_, watch in active.values():
            watch.close()
        os.close(lock)


def main():
    os.umask(0o077)
    if sys.argv[1:] == ["--service"]:
        base = state_root()
        config = bounded_json(base / "service.json")
        run(Authority(config["profile"], config["distro"]), base)
        return
    parser = argparse.ArgumentParser()
    parser.add_argument("--profile", required=True)
    parser.add_argument("--distro", required=True)
    parser.add_argument("command", choices=("run", "read", "ack", "status", "configure"))
    parser.add_argument("source", nargs="?")
    parser.add_argument("binding", nargs="?")
    parser.add_argument("root", nargs="?")
    parser.add_argument("generation", nargs="?")
    parser.add_argument("through", nargs="?", type=int)
    args = parser.parse_args()
    authority = Authority(args.profile, args.distro)
    base = state_root()
    if args.command == "configure":
        if not Path(args.profile).is_absolute() or not BINDING.fullmatch(args.distro):
            raise ValueError("invalid service configuration")
        # The owner invokes this explicitly; no source permissions are created.
        temp = base / ("service-" + uuid.uuid4().hex + ".tmp")
        with temp.open("x", encoding="utf-8") as stream:
            stream.write(encode({"profile": args.profile, "distro": args.distro}))
            stream.flush()
            os.fsync(stream.fileno())
        os.replace(temp, base / "service.json")
        return
    if args.command == "run":
        run(authority, base)
        return
    selections = authority.selections()
    selection = next((s for s in selections or [] if s["id"] == args.source), None)
    if (selection is None or selection["binding"] != args.binding or
            selection["target"]["root"] != args.root):
        raise ValueError("source not authorized")
    epoch = authority.epoch()
    allowed = lambda: epoch is not None and authority.permits(selection, epoch)
    db = connect(base, selection)
    try:
        if not allowed():
            raise ValueError("authority revoked")
        if args.command == "read":
            result = read_batch(db)
        elif args.command == "ack":
            acknowledge(db, args.generation, args.through, allowed)
            result = {"state": "committed"}
        else:
            result = status(db)
        if not allowed():
            raise ValueError("authority revoked")
        print(encode(result), flush=True)
    finally:
        db.close()


if __name__ == "__main__":
    try:
        main()
    except (OSError, ValueError, TypeError, KeyError, AttributeError, sqlite3.Error):
        print("guest collector: unavailable", file=sys.stderr)
        sys.exit(1)
