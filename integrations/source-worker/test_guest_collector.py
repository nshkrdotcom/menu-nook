"""Linux fixture tests; no installed profile, systemd service, or personal files."""
from contextlib import closing
import hashlib
import json
import os
from pathlib import Path
import sqlite3
import subprocess
import sys
import time
import tempfile
import threading
import unittest
from unittest.mock import patch

import guest_collector as collector


class GuestCollectorTest(unittest.TestCase):
    def setUp(self):
        # safe_root deliberately refuses /tmp and whole-home selection.
        home = Path.home()
        if home.parts[1:2] != ("home",):
            home = Path("/home/oai")
        self.temp = tempfile.TemporaryDirectory(prefix="jarvis-guest-test-", dir=home)
        self.addCleanup(self.temp.cleanup)
        self.base = Path(self.temp.name)
        self.root = self.base / "files"
        self.root.mkdir()
        self.spool = collector.private_dir(self.base / "spool")
        self.profile = self.base / "profile"
        self.profile.mkdir()
        self.selection = {"kind": "ubuntu-files", "id": "a" * 32, "binding": "b" * 32,
                          "target": {"environment": "wsl", "distribution": "fixture", "root": str(self.root), "watch": True}}
        raw = collector.encode({"continuous_sources": [self.selection]}).encode()
        (self.profile / "profile.json").write_bytes(raw)
        (self.profile / "guest-collection.json").write_text(collector.encode({"version": 1, "profile_sha256": hashlib.sha256(raw).hexdigest(), "sources": [self.selection]}))
        (self.profile / "guest-collection.epoch").write_text("1" * 32)
        self.auth = collector.Authority(self.profile, "fixture")
        self.db = collector.connect(self.spool, self.selection, create=True)
        self.addCleanup(lambda: self.db.close())

    def scan(self, restarted=False):
        return collector.reconcile(self.db, collector.inventory(self.root), lambda: self.auth.permits(self.selection), restarted)

    def drain(self):
        events = []
        while True:
            page = collector.read_batch(self.db, 4)
            if page["state"] == "idle":
                return events
            events.extend(page["events"])
            collector.acknowledge(self.db, page["generation"], page["through"])

    def test_durable_initial_inventory_and_exact_replay(self):
        (self.root / "a.txt").write_text("fixture only")
        self.assertTrue(self.scan(True))
        first = collector.read_batch(self.db, 4)
        self.assertEqual([e.get("gap") for e in first["events"][:2]], ["source_restart", "checkpoint"])
        self.assertEqual(first["events"][2]["operation"], "reconcile")
        self.assertNotIn("fixture only", collector.encode(first))
        # More arrivals do not expand an already issued prefix. Closing and
        # reopening the DB simulates a collector/transport process restart.
        (self.root / "b.txt").write_text("new")
        self.assertTrue(self.scan())
        self.db.close()
        self.db = collector.connect(self.spool, self.selection)
        replay = collector.read_batch(self.db, 4)
        self.assertEqual(first["events"], replay["events"])
        self.assertEqual(first["through"], replay["through"])
        with self.assertRaises(ValueError):
            collector.acknowledge(self.db, first["generation"], first["through"] + 1)
        with self.assertRaises(ValueError):
            collector.acknowledge(self.db, "f" * 32, first["through"])
        collector.acknowledge(self.db, first["generation"], first["through"])
        collector.acknowledge(self.db, first["generation"], first["through"])
        self.assertEqual([e["path"] for e in self.drain()], ["b.txt"])

    def test_snapshot_rename_remove_modify_and_exclusions(self):
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        (self.root / ".gitignore").write_text("ignored/\n*.tmp\n")
        (self.root / "ignored").mkdir()
        (self.root / "ignored" / "noise.txt").write_text("ignored")
        (self.root / "a.tmp").write_text("ignored")
        (self.root / ".env").write_text("secret")
        (self.root / "credential.txt").write_text("secret")
        (self.root / "outside").symlink_to(self.profile, target_is_directory=True)
        (self.root / "a.txt").write_text("before")
        (self.root / "b.txt").write_text("before")
        (self.root / "c.txt").write_text("before")
        self.assertTrue(self.scan())
        self.assertEqual({e["path"] for e in self.drain() if "path" in e}, {"a.txt", "b.txt", "c.txt"})
        (self.root / "a.txt").rename(self.root / "renamed.txt")
        (self.root / "b.txt").unlink()
        (self.root / "c.txt").write_text("after, different length")
        self.assertTrue(self.scan())
        events = self.drain()
        self.assertEqual({(e["operation"], e["path"]) for e in events}, {("rename", "renamed.txt"), ("remove", "b.txt"), ("modify", "c.txt")})
        self.assertEqual(next(e for e in events if e["operation"] == "rename")["previous_path"], "a.txt")

    def test_pause_fence_and_changed_profile_fail_closed(self):
        (self.root / "a.txt").write_text("before")
        self.assertTrue(self.scan())
        self.drain()
        epoch = self.auth.epoch()
        (self.profile / "guest-collection.paused").write_text("paused")
        (self.root / "a.txt").write_text("changed")
        self.assertFalse(self.scan())
        self.assertEqual(self.drain(), [])
        (self.profile / "guest-collection.epoch").write_text("2" * 32)
        (self.profile / "guest-collection.paused").unlink()
        self.assertFalse(self.auth.permits(self.selection, epoch))
        self.assertTrue(self.scan(True))
        self.assertEqual([e.get("operation") for e in self.drain() if "operation" in e], ["modify"])
        (self.profile / "profile.json").write_text("{}")
        self.assertFalse(self.auth.permits(self.selection))

    def test_capacity_never_replaces_baseline_until_recovery(self):
        (self.root / "a.txt").write_text("before")
        self.assertTrue(self.scan())
        (self.root / "a.txt").unlink()
        (self.root / "b.txt").write_text("after")
        with patch.object(collector, "MAX_PENDING", 3):
            self.assertFalse(self.scan())
        self.assertEqual(self.db.execute("SELECT path FROM inventory").fetchall(), [("a.txt",)])
        self.assertIn({"gap": "overflow"}, self.drain())
        self.assertTrue(self.scan())
        self.assertIn({"gap": "checkpoint"}, self.drain())
        self.assertEqual(self.db.execute("SELECT path FROM inventory").fetchall(), [("b.txt",)])

    def test_inventory_larger_than_spool_converges_across_restart(self):
        for i in range(21):
            (self.root / f"file-{i:03d}.txt").write_text("fixture")
        all_events = []
        with patch.object(collector, "MAX_PENDING", 8):
            self.assertFalse(self.scan(True))
            initial = collector.status(self.db)
            self.assertEqual(initial["issue"], "queue_pressure")
            self.assertGreater(initial["inventory"], 0)
            self.assertLess(initial["inventory"], 21)
            self.assertIsNone(initial["last_scan_us"])
            self.assertLessEqual(initial["pending"], 8)
            issued = collector.read_batch(self.db, 4)
            self.db.close()
            self.db = collector.connect(self.spool, self.selection)
            self.assertEqual(collector.read_batch(self.db, 4)["events"], issued["events"])
            all_events.extend(self.drain())
            for i in range(10):
                done = self.scan(i == 0)
                self.assertLessEqual(collector.status(self.db)["pending"], 8)
                all_events.extend(self.drain())
                if done:
                    break
            self.assertTrue(done)
        paths = [e["path"] for e in all_events if "path" in e]
        self.assertEqual(len(paths), 21)
        self.assertEqual(len(set(paths)), 21)
        self.assertEqual(collector.status(self.db)["inventory"], 21)
        self.assertEqual(collector.status(self.db)["state"], "ready")
        self.assertTrue(self.scan())
        self.assertEqual(self.drain(), [])

    def test_large_root_and_specific_limit_diagnostics(self):
        for i in range(20_001):
            (self.root / f"file-{i:05d}.txt").touch()
        rows = collector.inventory(self.root)
        self.assertEqual(len(rows), 20_001)
        self.assertTrue(collector.reconcile(self.db, rows, lambda: True))
        self.assertEqual(collector.status(self.db)["inventory"], 20_001)
        with patch.object(collector, "MAX_FILES", 2):
            with self.assertRaisesRegex(collector.ScanLimit, "file_limit"):
                collector.inventory(self.root)
        collector.issue(self.db, "file_limit", lambda: True)
        self.assertEqual(collector.status(self.db)["issue"], "file_limit")
        self.assertEqual(collector.status(self.db)["inventory"], 20_001)
        self.assertEqual(json.loads(self.db.execute(
            "SELECT event FROM pending ORDER BY seq DESC LIMIT 1").fetchone()[0]), {"gap": "overflow"})

    def test_partial_reconciliation_revocation_rolls_back(self):
        for i in range(10):
            (self.root / f"file-{i}.txt").touch()
        checks = iter((True, False))
        with patch.object(collector, "MAX_PENDING", 5):
            self.assertFalse(collector.reconcile(self.db, collector.inventory(self.root), lambda: next(checks)))
        self.assertEqual(collector.status(self.db)["inventory"], 0)
        self.assertEqual(collector.status(self.db)["pending"], 0)
        self.assertIsNone(collector.status(self.db)["issue"])

    def test_incomplete_scan_preserves_baseline_and_scope(self):
        (self.root / "a.txt").write_text("before")
        self.assertTrue(self.scan())
        self.drain()
        with patch.object(collector, "MAX_FILES", 0):
            with self.assertRaises(OverflowError):
                collector.inventory(self.root)
        collector.issue(self.db, "incomplete", lambda: True)
        self.assertEqual(self.db.execute("SELECT path FROM inventory").fetchall(), [("a.txt",)])
        self.assertEqual(self.drain(), [{"gap": "incomplete"}])
        wrong = json.loads(json.dumps(self.selection))
        wrong["target"]["root"] = str(self.base / "other")
        with self.assertRaises(ValueError):
            collector.connect(self.spool, wrong)
        self.assertFalse(self.auth.permits(wrong))

    def test_daemon_acquires_without_a_reader(self):
        # No read/ack requests are issued while the independent process scans.
        # HOME is an isolated fixture; no installed service is affected.
        env = dict(os.environ, HOME=str(self.base))
        args = [sys.executable, str(Path(collector.__file__).resolve()), "--profile",
                str(self.profile), "--distro", "fixture"]
        daemon = subprocess.Popen(args + ["run"], env=env, stdout=subprocess.DEVNULL,
                                  stderr=subprocess.DEVNULL)
        try:
            path = self.base / ".local/state/jarvis-guest" / (self.selection["id"] + ".sqlite3")
            def wait_for(predicate):
                deadline = time.monotonic() + 15
                while time.monotonic() < deadline:
                    if daemon.poll() is not None:
                        self.fail("collector exited")
                    if path.exists():
                        try:
                            with closing(sqlite3.connect(path, timeout=1)) as db:
                                if predicate(db):
                                    return
                        except sqlite3.OperationalError:
                            pass
                    time.sleep(0.1)
                self.fail("independent scan did not settle")
            wait_for(lambda db: db.execute("SELECT started FROM identity").fetchone() == (1,))
            (self.root / "offline.txt").write_text("fixture only")
            wait_for(lambda db: db.execute("SELECT path FROM inventory WHERE path='offline.txt'").fetchone())
        finally:
            daemon.terminate()
            daemon.wait(timeout=5)
        page = json.loads(subprocess.check_output(args + ["read", self.selection["id"],
                         self.selection["binding"], str(self.root)], env=env))
        self.assertIn("offline.txt", [e.get("path") for e in page["events"]])
        self.assertEqual(page["health"]["acknowledged"], 0)

    def test_larger_pages_preserve_old_issued_prefix_and_exact_ack(self):
        for i in range(100):
            (self.root / f"file-{i:03d}.txt").touch()
        self.assertTrue(self.scan())
        first = collector.read_batch(self.db, 4)
        self.assertEqual(len(first["events"]), 4)
        self.db.close()
        self.db = collector.connect(self.spool, self.selection)
        self.assertEqual(collector.read_batch(self.db)["events"], first["events"])
        collector.acknowledge(self.db, first["generation"], first["through"])
        page = collector.read_batch(self.db)
        self.assertEqual(len(page["events"]), 32)
        with self.assertRaises(ValueError):
            collector.acknowledge(self.db, page["generation"], page["through"] - 1)
        # Reconnect with a smaller requested limit: the issued 32 are exact.
        self.assertEqual(collector.read_batch(self.db, 4)["events"], page["events"])
        collector.acknowledge(self.db, page["generation"], page["through"])
        collector.acknowledge(self.db, page["generation"], page["through"])
        self.assertEqual(collector.status(self.db)["acknowledged"], 36)
        self.assertEqual(collector.status(self.db)["pending"], 65)

    def test_long_rename_labels_bound_page_bytes(self):
        # A realistic worst case for JSON escaping: multi-segment UTF-8 labels.
        # This exercises paging without creating overlong filesystem names.
        label = "/".join(["\u00e9" * 100] * 10)
        old = "/".join(["\u00f1" * 100] * 10)
        self.assertTrue(collector.safe_label(label))
        self.assertTrue(collector.safe_label(old))
        for i in range(5):
            collector.append(self.db, collector.record(f"1-{i}", label, "rename", i, 1, old))
        page = collector.read_batch(self.db)
        self.assertEqual(len(page["events"]), 1)
        collector.acknowledge(self.db, page["generation"], page["through"])
        self.assertEqual(collector.status(self.db)["pending"], 4)
        # A single event can exceed the conservative budget but still fits a
        # protected page; never deadlock a valid long rename at the queue head.
        self.assertGreater(len(collector.encode(page["events"][0])), 11_000)

    def test_git_ignore_checks_are_batched_without_widening_scope(self):
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        (self.root / ".gitignore").write_text("ignored/\n*.tmp\n")
        for i in range(80):
            directory = self.root / f"dir-{i:03d}"
            directory.mkdir()
            (directory / "keep.txt").touch()
            (directory / "skip.tmp").touch()
        nested = self.root / "nested"
        nested.mkdir()
        subprocess.run(["git", "init", "-q", str(nested)], check=True)
        (nested / ".gitignore").write_text("*.txt\n!keep.txt\n")
        (nested / "keep.txt").touch()
        (nested / "skip.txt").touch()
        (self.root / "ignored").mkdir()
        (self.root / "ignored" / "no.txt").touch()
        with patch.object(collector, "git_ignored", wraps=collector.git_ignored) as checks:
            rows = collector.inventory(self.root)
        expected = {f"dir-{i:03d}/keep.txt" for i in range(80)} | {"nested/keep.txt"}
        self.assertEqual({row[0] for row in rows.values()}, expected)
        self.assertLessEqual(checks.call_count, 4)

    def test_pressure_defers_scan_until_delivery_frees_headroom(self):
        for i in range(21):
            (self.root / f"file-{i:03d}.txt").touch()
        with patch.object(collector, "MAX_PENDING", 8):
            self.assertFalse(self.scan())
            with patch.object(collector, "inventory", wraps=collector.inventory) as inventory:
                self.assertTrue(collector.scan_source(self.auth, self.spool, self.selection, self.auth.epoch(), False))
                inventory.assert_not_called()
                self.drain()
                self.assertTrue(collector.scan_source(self.auth, self.spool, self.selection, self.auth.epoch(), False))
                inventory.assert_called_once()
            self.assertGreater(collector.status(self.db)["inventory"], 6)

    def test_slow_root_does_not_block_another_root(self):
        slow = self.selection
        fast = json.loads(json.dumps(slow))
        fast["id"] = "c" * 32
        fast["target"]["root"] = str(self.base / "fast")
        started = threading.Event()
        progressed = threading.Event()
        release = threading.Event()
        def scan(_authority, _base, selection, _epoch, _restarted, _watch):
            if selection == slow:
                started.set()
                if not release.wait(5):
                    raise RuntimeError("slow root fixture was not released")
            else:
                if not started.wait(2):
                    raise RuntimeError("slow root did not start")
                progressed.set()
                release.set()
            return True
        with patch.object(self.auth, "selections", return_value=[slow, fast]), \
                patch.object(collector, "scan_source", side_effect=scan):
            collector.run(self.auth, self.spool, stop=progressed.is_set)
        self.assertTrue(progressed.is_set())

    def test_watch_hints_exclude_private_and_ignored_subtrees(self):
        subprocess.run(["git", "init", "-q", str(self.root)], check=True)
        (self.root / ".gitignore").write_text("ignored/\n")
        for name in ("keep", "ignored", "private"):
            (self.root / name).mkdir()
        watch = collector.DirectoryWatch()
        self.addCleanup(watch.close)
        self.assertGreaterEqual(watch.fd, 0)
        collector.inventory(self.root, watch=watch)
        self.assertEqual(watch.count, 2)  # root and keep, not ignored/private
        (self.root / "private" / "hidden.txt").touch()
        (self.root / "ignored" / "ignored.txt").touch()
        (self.root / ".env").touch()
        self.assertFalse(watch.changed())
        (self.root / "keep" / "new.txt").touch()
        self.assertTrue(watch.changed())
        self.assertFalse(watch.changed())
        (self.root / ".gitignore").write_text("ignored/\nkeep/\n")
        self.assertTrue(watch.changed())

    def test_watch_limit_and_notification_overflow_fall_back(self):
        (self.root / "child").mkdir()
        watch = collector.DirectoryWatch()
        self.addCleanup(watch.close)
        with patch.object(collector, "MAX_WATCH_DIRS", 1):
            self.assertTrue(collector.scan_source(self.auth, self.spool, self.selection,
                                                  self.auth.epoch(), True, watch))
        self.assertEqual(watch.fd, -1)
        self.assertFalse(watch.complete)
        self.assertEqual(collector.status(self.db)["state"], "ready")
        watch = collector.DirectoryWatch()
        self.addCleanup(watch.close)
        overflow = watch.HEADER.pack(-1, watch.OVERFLOW, 0, 0)
        with patch.object(collector.os, "read", return_value=overflow):
            self.assertTrue(watch.changed())
        self.assertEqual(watch.fd, -1)

    def test_scheduler_quiet_root_wakes_on_change_and_releases_on_pause(self):
        # A long safety interval makes an observed change before its deadline
        # evidence of a real inotify wake, not ordinary periodic polling.
        stop = threading.Event()
        scans = []
        watches = []
        failures = []
        original = collector.scan_source

        def scan(*args):
            result = original(*args)
            watches.append(args[-1])
            scans.append(time.monotonic())
            return result

        def service():
            try:
                collector.run(self.auth, self.spool, stop=stop.is_set)
            except BaseException as error:
                failures.append(error)

        def wait_for(predicate, timeout=6):
            until = time.monotonic() + timeout
            while time.monotonic() < until:
                if predicate():
                    return
                if failures:
                    raise failures[0]
                time.sleep(0.05)
            self.fail("watch scheduler condition not reached")

        with patch.object(collector, "INTERVAL", 0.5), \
                patch.object(collector, "QUIET_INTERVAL", 30), \
                patch.object(collector, "scan_source", side_effect=scan):
            thread = threading.Thread(target=service)
            thread.start()
            try:
                wait_for(lambda: len(scans) == 1)
                self.assertTrue(watches[0].complete)
                time.sleep(1.0)
                self.assertEqual(len(scans), 1)
                (self.root / "wake.txt").touch()
                wait_for(lambda: len(scans) >= 2)
                self.assertEqual(self.db.execute("SELECT path FROM inventory").fetchall(), [("wake.txt",)])
                self.assertLess(scans[1] - scans[0], 10)
                (self.profile / "guest-collection.paused").touch()
                wait_for(lambda: all(w.fd == -1 for w in watches))
                before = len(scans)
                (self.root / "paused.txt").touch()
                time.sleep(1.0)
                self.assertEqual(len(scans), before)
                self.assertEqual(self.db.execute("SELECT path FROM inventory").fetchall(), [("wake.txt",)])
                (self.profile / "guest-collection.epoch").write_text("2" * 32)
                (self.profile / "guest-collection.paused").unlink()
                wait_for(lambda: len(scans) > before)
                self.assertEqual(self.db.execute("SELECT COUNT(*) FROM inventory").fetchone(), (2,))
            finally:
                stop.set()
                thread.join(timeout=10)
                self.assertFalse(thread.is_alive())
        self.assertEqual(failures, [])
        self.assertTrue(all(w.fd == -1 for w in watches))

    def test_scheduler_reconciles_when_no_hint_arrives(self):
        stop = threading.Event()
        scans = []
        original = collector.scan_source
        def scan(*args):
            result = original(*args)
            scans.append(time.monotonic())
            if len(scans) == 2:
                stop.set()
            return result
        # Disable delivery of all wake hints to simulate missed notifications.
        with patch.object(collector, "INTERVAL", 0.25), \
                patch.object(collector, "QUIET_INTERVAL", 0.75), \
                patch.object(collector.DirectoryWatch, "changed", return_value=False), \
                patch.object(collector, "scan_source", side_effect=scan):
            deadline = time.monotonic() + 6
            collector.run(self.auth, self.spool, stop=lambda: stop.is_set() or time.monotonic() >= deadline)
        self.assertEqual(len(scans), 2)
        self.assertGreaterEqual(scans[1] - scans[0], 0.75)

    def test_scheduler_uses_short_retry_when_watch_unavailable(self):
        stop = threading.Event()
        scans = []
        original = collector.scan_source
        def scan(*args):
            result = original(*args)
            scans.append(time.monotonic())
            if len(scans) == 2:
                stop.set()
            return result
        with patch.object(collector, "MAX_WATCH_DIRS", 0), \
                patch.object(collector, "INTERVAL", 0.25), \
                patch.object(collector, "QUIET_INTERVAL", 30), \
                patch.object(collector, "scan_source", side_effect=scan):
            deadline = time.monotonic() + 6
            collector.run(self.auth, self.spool, stop=lambda: stop.is_set() or time.monotonic() >= deadline)
        self.assertEqual(len(scans), 2)
        self.assertLess(scans[1] - scans[0], 6)

    def test_ack_revocation_rolls_back(self):
        (self.root / "a.txt").write_text("fixture")
        self.assertTrue(self.scan())
        page = collector.read_batch(self.db, 4)
        checks = iter((True, False))
        with self.assertRaises(ValueError):
            collector.acknowledge(self.db, page["generation"], page["through"], lambda: next(checks))
        self.assertEqual(page["events"], collector.read_batch(self.db, 4)["events"])


if __name__ == "__main__":
    unittest.main()
