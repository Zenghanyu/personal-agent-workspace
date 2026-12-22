"""The graphical app must never impersonate a general Python executable."""

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from desktop.bundled import main, worker


class EntryTests(unittest.TestCase):
    def test_known_child_commands_only(self):
        root = Path(tempfile.gettempdir()).resolve() / "Workspace QA"
        script = root / "device"
        args = [str(script / "pty_attach.py"), "-L", "paw-example"]
        self.assertEqual(worker(args, root, "darwin"), ("device.pty_attach", args))
        for name in ("windows_screen", "windows_pty"):
            args = ["-I", str(script / (name + ".py")), "list"]
            self.assertEqual(worker(args, root, "win32"), ("device." + name, args[1:]))
            self.assertIsNone(worker(args[1:], root, "win32"))
            self.assertIsNone(worker(args, root, "darwin"))
        for wrong in (
            [],
            ["-c", "print(1)"],
            ["-I", "windows_pty.py"],
            ["-I", str(root / "windows_screen.py")],
            [str(script / "__main__.py")],
        ):
            for system in ("win32", "darwin"):
                self.assertIsNone(worker(wrong, root, system))

    def test_unknown_arguments_never_launch_desktop(self):
        with (
            patch.object(sys, "argv", ["workspace", "--config", "example"]),
            patch("os.umask"),
            patch.dict("os.environ"),
        ):
            self.assertEqual(main(), 2)
