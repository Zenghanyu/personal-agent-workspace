"""Exercise client discovery with fake executables and no changes to the host network."""

import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from desktop.node import SetupError, local_address
from device.config import tailnet_ip, tailscale_cli


class DiscoveryTests(unittest.TestCase):
    def test_resolve_absolute_paths_only(self):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder).resolve()
            binary = root / "tailscale"
            binary.touch(mode=0o700)
            win = root / "Programs/Tailscale/tailscale.exe"
            win.parent.mkdir(parents=True)
            win.touch(mode=0o700)
            self.assertEqual(tailscale_cli("linux", {"PATH": os.pathsep + str(root)}), str(binary))
            self.assertEqual(
                tailscale_cli("win32", {"PATH": "", "PROGRAMFILES": str(root / "Programs")}), str(win)
            )
            with self.assertRaises(FileNotFoundError):
                tailscale_cli("linux", {"PATH": "." + os.pathsep + "bin"})
            with self.assertRaises(FileNotFoundError):
                tailscale_cli("win32", {"PATH": "", "PROGRAMFILES": "bin"})

    @unittest.skipUnless(sys.platform == "darwin", "Mac app bundle location")
    def test_macos_app_is_a_read_only_cli_fallback(self):
        with patch.object(Path, "is_file", return_value=True), patch("os.access", return_value=True):
            self.assertEqual(
                tailscale_cli("darwin", {"PATH": ""}),
                "/Applications/Tailscale.app/Contents/MacOS/Tailscale",
            )

    def test_only_read_ipv4_with_no_interactive_input(self):
        with (
            patch("device.config.tailscale_cli", return_value="fixture") as locate,
            patch("device.config.subprocess.run") as run,
            patch.dict(os.environ, {"EXAMPLE_API_KEY": "excluded"}),
        ):
            before = os.environ.get("TAILSCALE_BE_CLI")
            run.return_value.stdout = "100.70.0.17\n"
            self.assertEqual(tailnet_ip(), "100.70.0.17")
            locate.assert_called_once()
            run.assert_called_once()
            self.assertEqual(run.call_args.args, (["fixture", "ip", "-4"],))
            self.assertEqual(run.call_args.kwargs["stdin"], subprocess.DEVNULL)
            self.assertNotIn("EXAMPLE_API_KEY", run.call_args.kwargs["env"])
            if sys.platform == "darwin":
                self.assertEqual(run.call_args.kwargs["env"]["TAILSCALE_BE_CLI"], "1")
            self.assertEqual(os.environ.get("TAILSCALE_BE_CLI"), before)

    def test_missing_executable_and_disconnected_are_distinct(self):
        for cause, message in (
            (FileNotFoundError(), "未找到"),
            (subprocess.CalledProcessError(1, "fixture"), "未取得"),
            (subprocess.TimeoutExpired("fixture", 10), "超时"),
        ):
            with patch("desktop.node.tailnet_ip", side_effect=cause):
                with self.assertRaisesRegex(SetupError, message):
                    local_address()
