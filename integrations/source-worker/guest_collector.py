#!/usr/bin/env python3
"""Owner-selected, metadata-only WSL inventory collector and durable delivery spool.

This is not a second Journal. The queue is removed only by the Windows receipt
path. Snapshot differences are observations at scan time, not an audit of every
filesystem operation. No file contents, links, command lines or environment data.
"""
import argparse
import hashlib
import json
import os
from pathlib import Path
import re
import sqlite3
import stat
import subprocess
import sys
import time
import uuid

# Inventory capacity is independent of the undelivered observation budget.
MAX_FILES = 200_000
MAX_PENDING = 50_000
MAX_ENTRIES = 1_000_000
MAX_SCAN_SECONDS = 120
INTERVAL = 5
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


def inventory(root, allowed=lambda: True):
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
    stack = [(root, repo)]
    while stack:
        directory, repo = stack.pop()
        check_scan()
        if (directory / ".git").is_dir() and not (directory / ".git").is_symlink():
            repo = directory
        # Do not follow directories swapped for symlinks during traversal.
        if directory.resolve(strict=True) != directory or directory.stat().st_dev != device:
            raise OSError("directory changed")
        with os.scandir(directory) as entries:
            children = []
            for entry in entries:
                visited += 1
                if visited > MAX_ENTRIES:
                    raise ScanLimit("entry_limit")
                if visited % 256 == 0:
                    check_scan()
                path = Path(entry.path)
                if safe_label(str(path.relative_to(root))) and not entry.is_symlink():
                    children.append(path)
        ignored = set()
        if repo:
            for offset in range(0, len(children), 4096):
                check_scan()
                ignored.update(git_ignored(repo, children[offset:offset + 4096]))
        for index, path in enumerate(children):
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
                stack.append((path, repo))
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


def read_batch(db, limit):
    db.execute("BEGIN IMMEDIATE")
    try:
        generation, ack, issued = db.execute("SELECT generation,ack,issued FROM identity").fetchone()
        rows = db.execute("SELECT seq,event FROM pending ORDER BY seq LIMIT ?",
                          (issued - ack if issued > ack else limit,)).fetchall()
        if issued > ack and len(rows) != issued - ack:
            raise ValueError("issued batch missing")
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
            if through != issued or count != through - ack or count > 4:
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


def run(authority, base):
    # Single daemon per distro/user. Do not have two inventory writers.
    import fcntl
    lock = os.open(base / "collector.lock", os.O_CREAT | os.O_RDWR | os.O_NOFOLLOW, 0o600)
    fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
    seen = {}
    while True:
        selections = authority.selections()
        if selections is None:
            seen.clear()
        for selection in selections or []:
            key = selection["id"]
            epoch = authority.epoch()
            allowed = lambda: epoch is not None and authority.permits(selection, epoch)
            try:
                db = connect(base, selection, create=True)
                try:
                    # Do not re-read Windows configuration for every directory.
                    # Recheck at least once per second during traversal and again
                    # under the write transaction immediately before settlement.
                    checked = [0.0]
                    def scan_allowed():
                        tick = time.monotonic()
                        if tick - checked[0] >= 1:
                            checked[0] = tick
                            return allowed()
                        return True
                    rows = inventory(selection["target"]["root"], scan_allowed)
                    reconcile(db, rows, allowed, seen.get(key) != epoch)
                    if allowed():
                        # A pressure-limited transaction records its coverage
                        # gap. Do not emit a restart for every subsequent scan.
                        seen[key] = epoch
                except ScanLimit as error:
                    issue(db, error.args[0], allowed)
                except (OSError, ValueError, OverflowError, subprocess.SubprocessError) as error:
                    issue(db, "overflow" if isinstance(error, OverflowError) else "incomplete", allowed)
                finally:
                    db.close()
            except (OSError, ValueError, sqlite3.Error):
                # No private root, filenames or raw SQL in service logs.
                print("guest collector: source unavailable", file=sys.stderr, flush=True)
        time.sleep(INTERVAL)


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
            result = read_batch(db, 4)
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
