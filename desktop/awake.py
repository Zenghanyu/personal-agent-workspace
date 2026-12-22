"""Bounded, local-only idle sleep requests. No display or global power assertions."""

import ctypes
import math
import os
import subprocess
import sys
import threading
import time
from pathlib import Path

HOURS = (1, 4, 8)
CAFFEINATE = "/usr/bin/caffeinate"
PMSET = "/usr/bin/pmset"


def supported():
    return sys.platform == "win32" or (sys.platform == "darwin" and os.access(CAFFEINATE, os.X_OK))


def displaysleep():
    if sys.platform != "darwin" or not Path(PMSET).is_file():
        raise OSError("Display sleep unavailable")
    subprocess.run(
        [PMSET, "displaysleepnow"],
        stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        check=True, timeout=4,
    )


def _execution_state():
    function = ctypes.WinDLL("kernel32").SetThreadExecutionState
    function.argtypes = [ctypes.c_uint32]
    function.restype = ctypes.c_uint32
    return function


class _WindowsRequest:
    """Windows associates the request with its caller. Never change Qt's thread state."""

    def __init__(self, seconds):
        self.done = threading.Event()
        ready = threading.Event()
        state = _execution_state()

        def hold():
            continuous, system_required = 0x80000000, 0x00000001
            if state(continuous | system_required):
                try:
                    ready.set()
                    self.done.wait(seconds)
                finally:
                    state(continuous)
            else:
                self.done.set()
                ready.set()

        self.worker = threading.Thread(target=hold, daemon=True)
        self.worker.start()
        if not ready.wait(2) or self.done.is_set():
            self.done.set()
            raise OSError("Idle request unavailable")

    def running(self):
        return self.worker.is_alive()

    def stop(self):
        self.done.set()
        self.worker.join(timeout=1)


class _MacRequest:
    def __init__(self, seconds):
        # Either the timeout or the app's death releases this request, even after a crash.
        self.process = subprocess.Popen(
            [CAFFEINATE, "-i", "-w", str(os.getpid()), "-t", str(seconds)],
            stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
        )

    def running(self):
        return self.process.poll() is None

    def stop(self):
        if self.running():
            self.process.terminate()
            try:
                self.process.wait(timeout=1)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=1)


class IdleTimer:
    def __init__(self):
        self.request = None

    def start(self, hours):
        if type(hours) is not int or hours not in HOURS or self.request or not supported():
            raise ValueError("Invalid idle request")
        seconds = hours * 3600
        # Account for sleep on clocks that suspend and avoid extending on a clock rollback.
        self.expires = time.time() + seconds
        self.deadline = time.monotonic() + seconds
        self.request = (_MacRequest if sys.platform == "darwin" else _WindowsRequest)(seconds)

    def remaining(self):
        if self.request is None:
            return 0
        left = min(self.expires - time.time(), self.deadline - time.monotonic())
        if left <= 0:
            self.stop()
            return 0
        if not self.request.running():
            self.stop()
            raise OSError("Idle request interrupted")
        return math.ceil(left)

    def stop(self):
        if self.request is not None:
            self.request.stop()
            self.request = None
