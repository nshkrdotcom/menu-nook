"""Fixture-only tests for the explicit greenfield reset boundary."""
import importlib.util
import fcntl
from pathlib import Path
import tempfile
import unittest

spec = importlib.util.spec_from_file_location('discard_state', Path(__file__).with_name('discard-state.py'))
module = importlib.util.module_from_spec(spec)
spec.loader.exec_module(module)


class DiscardTest(unittest.TestCase):
    def test_discards_only_the_private_spool(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            spool = root / 'spool'
            spool.mkdir(mode=0o700)
            (spool / 'service.json').write_text('{}')
            (spool / 'a.sqlite3').write_text('recorded data')
            unrelated = root / 'projects.txt'
            unrelated.write_text('keep')
            module.discard(spool)
            self.assertFalse(spool.exists())
            self.assertEqual(unrelated.read_text(), 'keep')
            module.discard(spool)

    def test_rejects_symlink_and_does_not_remove_records(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            spool = root / 'spool'
            spool.mkdir(mode=0o700)
            original = spool / 'data.sqlite3'
            original.write_text('recorded data')
            (spool / 'link').symlink_to(original)
            with self.assertRaises(PermissionError):
                module.discard(spool)
            self.assertEqual(original.read_text(), 'recorded data')

    def test_refuses_an_active_collector(self):
        with tempfile.TemporaryDirectory() as tmp:
            spool = Path(tmp) / 'spool'
            spool.mkdir(mode=0o700)
            (spool / 'data.sqlite3').write_text('recorded data')
            with (spool / 'collector.lock').open('w') as lock:
                fcntl.flock(lock, fcntl.LOCK_EX | fcntl.LOCK_NB)
                with self.assertRaises(BlockingIOError):
                    module.discard(spool)
            self.assertTrue((spool / 'data.sqlite3').exists())


if __name__ == '__main__':
    unittest.main()
