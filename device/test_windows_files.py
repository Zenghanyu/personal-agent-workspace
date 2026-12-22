"""Local NTFS checks. No real pairing or delivery data."""

import os
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from device import windows_files as win
from device.config import Settings
from device.deliveries import Deliveries
from device.identity import Store
from device.task_files import GRANTS, TaskFiles


@unittest.skipUnless(sys.platform == "win32", "Requires Windows NTFS")
class NativeFileTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve() / "node"
        self.home.mkdir(mode=0o700)
        self.root = self.home / "交付"
        self.root.mkdir(mode=0o700)
        self.files = Deliveries(self.root)

    def test_private_directory_and_file_identity(self):
        with win.directory(self.root) as folder:
            self.assertEqual(folder, self.root)
            with self.assertRaises(OSError):
                self.root.rename(self.home / "switched")
            with self.assertRaises(OSError):
                self.home.rename(self.home.with_name(self.home.name + "-moved"))
            with win.open_file(folder, "." + "a" * 64 + ".part", partial=True, create=True) as (
                stream,
                _,
            ):
                stream.write(b"sample")
                stream.flush()
                win.publish(stream, folder, "测试.txt")
            with win.open_file(folder, "测试.txt") as (stream, info):
                self.assertEqual(stream.read(), b"sample")
                self.assertGreater(info.st_ino, 0)
                with self.assertRaises(OSError):
                    (self.root / "测试.txt").unlink()
        (item,) = self.files.refresh()
        self.assertEqual(item.name, "测试.txt")
        self.assertEqual(self.files.download(item.id, 2, 4)[1], b"mple")

    def test_reject_links_hidden_files_and_changed_data(self):
        import win32api

        hidden = self.root / "private.txt"
        hidden.write_bytes(b"never")
        win32api.SetFileAttributes(str(hidden), 2)
        secret = self.home / "secret"
        secret.write_bytes(b"elsewhere")
        os.link(secret, self.root / "link.txt")
        (self.root / ".internal").touch()
        (self.root / "folder").mkdir(mode=0o700)
        self.assertEqual(self.files.refresh(), [])
        with self.assertRaises(PermissionError), win.open_file(self.root, "link.txt"):
            self.fail("hard link accepted")
        with patch.object(win, "private", side_effect=PermissionError):
            with self.assertRaises(PermissionError):
                self.files.refresh()

    def test_job_output_is_private_and_only_empty_slots_are_removed(self):
        settings = Settings(directory=self.root, projects={"test": self.home})
        store = Store(self.home)
        row = store.enroll(store.invite(settings, GRANTS)["code"], "QA")
        outputs = TaskFiles(store, settings)
        job = {"owner": row["id"], "project": "test"}
        empty = outputs.allocate(job)
        outputs.discard_empty(empty)
        self.assertFalse((self.root / empty.folder).exists())
        used = outputs.allocate(job)
        source = self.root / used.folder / "report.txt"
        source.write_bytes(b"data")
        outputs.discard_empty(used)
        self.assertTrue(source.exists())
        files, partial = outputs.inspect(used)
        self.assertFalse(partial)
        self.assertEqual([f.name for f in files], ["report.txt"])
        self.assertEqual(self.files.refresh(), [])
