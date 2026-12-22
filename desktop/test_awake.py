"""Simulate sleep requests without touching the user's power or display settings."""

import os
import subprocess
import sys
import threading
import unittest
from types import SimpleNamespace
from unittest.mock import Mock, patch

from desktop import awake


class IdleTimerTests(unittest.TestCase):
    def setUp(self):
        self.timer = awake.IdleTimer()
        self.addCleanup(self.timer.stop)

    def platform(self, name):
        self.enterContext(patch.object(awake, "sys", SimpleNamespace(platform=name)))

    def mac(self):
        self.platform("darwin")
        self.enterContext(patch.object(awake.os, "access", return_value=True))
        child = self.enterContext(patch.object(awake.subprocess, "Popen"))
        child.return_value.poll.return_value = None
        return child

    def test_mac_requests_only_system_idle_protection_and_stops_just_its_child(self):
        child = self.mac()
        for hours in (1, 4, 8):
            child.reset_mock()
            seconds = hours * 3600
            self.timer.start(hours)
            self.assertEqual(child.call_args.args[0], [
                "/usr/bin/caffeinate", "-i", "-w", str(os.getpid()), "-t", str(seconds)
            ])
            self.assertGreater(self.timer.remaining(), seconds - 5)
            with self.assertRaises(ValueError):
                self.timer.start(hours)
            child.assert_called_once()
            self.timer.stop()
            self.timer.stop()
            child.return_value.terminate.assert_called_once()
            child.return_value.wait.assert_called_once()
            self.assertEqual(self.timer.remaining(), 0)

    def test_limited_choices_and_no_unavailable_platform_fallback(self):
        child = self.mac()
        for hours in (True, False, 1.0, 0, -1, 2, "8", 24):
            with self.assertRaises(ValueError):
                self.timer.start(hours)
        self.platform("linux")
        with self.assertRaises(ValueError):
            self.timer.start(1)
        child.assert_not_called()

    def test_resume_or_clock_rollback_cannot_extend_the_deadline(self):
        child = self.mac()
        for wall, monotonic in ((4000, 55), (-500, 3650)):
            child.reset_mock()
            with patch.object(awake, "time") as clock:
                clock.time.return_value = 400
                clock.monotonic.return_value = 50
                self.timer.start(1)
                clock.time.return_value = wall
                clock.monotonic.return_value = monotonic
                self.assertEqual(self.timer.remaining(), 0)
                child.return_value.terminate.assert_called_once()

    def test_mac_early_exit_or_missing_helper_never_leaves_a_timer(self):
        child = self.mac()
        child.return_value.poll.return_value = 1
        self.timer.start(4)
        with self.assertRaises(OSError):
            self.timer.remaining()
        self.assertIsNone(self.timer.request)
        child.return_value.terminate.assert_not_called()
        child.side_effect = FileNotFoundError
        with self.assertRaises(FileNotFoundError):
            self.timer.start(4)
        self.assertIsNone(self.timer.request)

    def test_display_sleep_is_a_separate_mac_only_action(self):
        self.platform("darwin")
        with patch.object(awake.Path, "is_file", return_value=True), patch.object(
            subprocess, "run"
        ) as shell:
            awake.displaysleep()
            self.assertEqual(shell.call_args.args[0], ["/usr/bin/pmset", "displaysleepnow"])
            self.platform("win32")
            with self.assertRaises(OSError):
                awake.displaysleep()
            shell.assert_called_once()

    def test_windows_uses_its_own_thread_and_never_requests_display_or_away_mode(self):
        self.platform("win32")
        calls = []

        def state(flags):
            calls.append((threading.get_ident(), flags))
            return 1

        with patch.object(awake, "_execution_state", return_value=state):
            self.timer.start(4)
            worker = self.timer.request.worker
            self.assertNotEqual(worker.ident, threading.get_ident())
            self.assertGreater(self.timer.remaining(), 14390)
            self.timer.stop()
            self.assertFalse(worker.is_alive())
            self.assertEqual(calls, [(worker.ident, 0x80000001), (worker.ident, 0x80000000)])

    def test_windows_error_and_worker_deadline(self):
        self.platform("win32")
        state = Mock(return_value=0)
        with patch.object(awake, "_execution_state", return_value=state):
            with self.assertRaises(OSError):
                self.timer.start(1)
            self.assertIsNone(self.timer.request)
            state.return_value = 1
            request = awake._WindowsRequest(0.05)
            request.worker.join(2)
            self.assertFalse(request.running())
            self.assertEqual(state.call_args.args, (0x80000000,))

    @unittest.skipUnless(
        sys.platform == "win32" and os.environ.get("GITHUB_ACTIONS") == "true",
        "short native probe on the Windows CI runner only",
    )
    def test_native_windows_request_releases_on_worker_exit(self):
        request = awake._WindowsRequest(1)
        self.addCleanup(request.stop)
        request.worker.join(3)
        self.assertFalse(request.running())
