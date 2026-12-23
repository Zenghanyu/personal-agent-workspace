"""The graphical app must never impersonate a general Python executable."""

import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import Mock, patch

from desktop.bundle_check import wait_for_marker
from desktop.bundled import main, worker
from desktop.package import minimum_version


class EntryTests(unittest.TestCase):
    def test_macos_deployment_version_ignores_linker_and_sdk(self):
        old = "cmd LC_VERSION_MIN_MACOSX\ncmdsize 16\nversion 10.15.2\nsdk 13.2\n"
        new = "cmd LC_BUILD_VERSION\n minos 14.9\n sdk 27.2\n tool LD\n version 27000.5\n"
        self.assertEqual(minimum_version(old), (10, 15, 2))
        self.assertEqual(minimum_version(new), (14, 9))
        self.assertEqual(minimum_version(old + new + " minos 14.10\n"), (14, 10))
        with self.assertRaises(RuntimeError):
            minimum_version("sdk 27.1\nversion 123.4\n")

    def test_cursor_query_and_prompt_across_frames(self):
        stream = Mock()
        stream.recv.side_effect = [b"\x1b[", b"6", b"n", b"P", b"S "]
        wait_for_marker(stream, b"PS ")
        stream.send.assert_called_once_with(b"\x1b[1;1R")

    def test_cursor_query_after_prompt_is_answered_before_command(self):
        stream = Mock()
        stream.recv.side_effect = [b"PS X:>", b"\x1b[6", b"n", TimeoutError()]
        wait_for_marker(stream, b">", settle=True)
        stream.send.assert_called_once_with(b"\x1b[1;1R")
        stream.recv.side_effect = [b"12345*6789\r\n", TimeoutError()]
        with self.assertRaises(TimeoutError):
            wait_for_marker(stream, str(12345 * 6789).encode())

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

    @unittest.skipUnless(sys.platform == "darwin", "macOS location hint")
    def test_locator_is_only_a_picker_hint(self):
        with patch("os.umask"), patch.dict("os.environ"), patch(
            "desktop.__main__.main", return_value=0
        ) as launch:
            for tail in [["relative"], ["//network"], ["/a/../b"], ["/a", "--check"]]:
                with patch.object(sys, "argv", ["workspace", "--locate", *tail]):
                    self.assertEqual(main(), 2)
            launch.assert_not_called()
            with patch.object(sys, "argv", ["workspace", "--locate", "/example folder"]):
                self.assertEqual(main(), 0)
            launch.assert_called_once_with(locate="/example folder")

    def test_unknown_arguments_never_launch_desktop(self):
        with (
            patch.object(sys, "argv", ["workspace", "--config", "example"]),
            patch("os.umask"),
            patch.dict("os.environ"),
        ):
            self.assertEqual(main(), 2)
