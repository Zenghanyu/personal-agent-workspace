"""Bounded reconnect history and a single viewer for each private Windows console."""

import asyncio
import codecs
import contextlib
import functools
import importlib.util
import os
import struct
import subprocess
import sys
from pathlib import Path

from fastapi import HTTPException

from .windows_pty import MAX_INPUT, READY, validate

HISTORY = 64 * 1024
MAX_PENDING = 16 * 32768
WORKER = Path(__file__).resolve().with_name("windows_pty.py")


@functools.lru_cache(maxsize=1)
def supported():
    if sys.platform != "win32" or sys.getwindowsversion().build < 17763 or not WORKER.is_file():
        return False
    return all(importlib.util.find_spec(name) is not None for name in ("winpty", "win32api", "win32job"))


def environment():
    # Limit inheritance from the node service. Terminal users still have full account access.
    names = {
        "APPDATA",
        "COMMONPROGRAMFILES",
        "COMMONPROGRAMFILES(X86)",
        "COMPUTERNAME",
        "COMSPEC",
        "HOMEDRIVE",
        "HOMEPATH",
        "LOCALAPPDATA",
        "NUMBER_OF_PROCESSORS",
        "OS",
        "PATH",
        "PATHEXT",
        "PROCESSOR_ARCHITECTURE",
        "PROGRAMDATA",
        "PROGRAMFILES",
        "PROGRAMFILES(X86)",
        "PROGRAMW6432",
        "PSMODULEPATH",
        "PUBLIC",
        "SYSTEMDRIVE",
        "SYSTEMROOT",
        "TEMP",
        "TMP",
        "USERDOMAIN",
        "USERNAME",
        "USERPROFILE",
        "WINDIR",
    }
    env = {k: v for k, v in os.environ.items() if k.upper() in names}
    env.update(TERM="xterm-256color", COLORTERM="truecolor")
    return env


class Scrollback:
    """A plain transcript, without replaying old escape sequences or clipboard requests."""

    def __init__(self):
        self.decode = codecs.getincrementaldecoder("utf-8")("replace")
        self.state = ""
        self.text = ""

    def append(self, data):
        visible = []
        for ch in self.decode.decode(data):
            if self.state == "string":
                if ch in ("\a", "\x9c"):
                    self.state = ""
                elif ch == "\x1b":
                    self.state = "end"
            elif self.state == "end":
                self.state = "" if ch == "\\" else "string"
            elif self.state == "escape":
                if ch == "[":
                    self.state = "csi"
                elif ch in "]PX^_":
                    self.state = "string"
                elif not (" " <= ch <= "/"):
                    self.state = ""
            elif self.state == "csi":
                if "@" <= ch <= "~":
                    self.state = ""
            elif ch == "\x1b":
                self.state = "escape"
            elif ch == "\x9b":
                self.state = "csi"
            elif ch in "\x90\x98\x9d\x9e\x9f":
                self.state = "string"
            elif ch in "\n\t" or ch.isprintable():
                visible.append(ch)
        if visible:
            self.text = (self.text + "".join(visible))[-HISTORY:]


async def release(proc):
    proc.stdin.close()
    # Drain stdout so an outstanding write cannot stall shutdown.
    try:
        await asyncio.wait_for(proc.communicate(), 2)
    except (TimeoutError, OSError):
        if proc.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
        with contextlib.suppress(OSError):
            await proc.communicate()


async def launch(cwd, cols, rows):
    return await asyncio.create_subprocess_exec(
        sys.executable,
        "-I",
        str(WORKER),
        str(cols),
        str(rows),
        cwd=cwd,
        env=environment(),
        creationflags=subprocess.CREATE_NO_WINDOW,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )


class OutputBuffer:
    """A single viewer, bounded by bytes even during many tiny ConPTY writes."""

    def __init__(self):
        self.ready = asyncio.Event()
        self.pending = bytearray()
        self.closed = False

    def append(self, data):
        if self.closed or len(self.pending) + len(data) > MAX_PENDING:
            return False
        self.pending.extend(data)
        self.ready.set()
        return True

    def close(self, discard=True):
        self.closed = True
        if discard:
            self.pending.clear()
        self.ready.set()

    async def get(self):
        while not self.pending and not self.closed:
            self.ready.clear()
            await self.ready.wait()
        if not self.pending:
            return None
        chunk = bytes(self.pending[:32768])
        del self.pending[: len(chunk)]
        return chunk


class Console:
    def __init__(self, proc):
        self.proc = proc
        self.log = Scrollback()
        self.viewer = None
        self.reader = asyncio.create_task(self.pump())

    @classmethod
    async def start(cls, cwd, cols, rows):
        proc = None
        try:
            proc = await launch(cwd, cols, rows)
            if await asyncio.wait_for(proc.stdout.readexactly(len(READY)), 10) != READY:
                raise OSError()
            return cls(proc)
        except BaseException as exc:
            if proc is not None:
                await release(proc)
            if isinstance(exc, (OSError, TimeoutError, asyncio.IncompleteReadError)):
                raise HTTPException(503, "terminal_unavailable") from None
            raise

    @property
    def alive(self):
        return self.proc.returncode is None and not self.reader.done()

    async def pump(self):
        try:
            while data := await self.proc.stdout.read(32768):
                self.log.append(data)
                if self.viewer is not None and not self.viewer.append(data):
                    self.detach(self.viewer)
        except OSError:
            pass
        finally:
            if self.viewer is not None:
                self.detach(self.viewer, discard=False)
            self.proc.stdin.close()

    def attach(self):
        if not self.alive or self.viewer is not None:
            raise OSError("terminal_unavailable")
        self.viewer = OutputBuffer()
        if self.log.text:
            self.viewer.append(self.log.text.replace("\n", "\r\n").encode())
        return self.viewer

    def detach(self, queue, discard=True):
        if self.viewer is queue:
            self.viewer = None
            queue.close(discard)

    async def send(self, queue, data):
        if self.viewer is not queue or not self.alive:
            raise OSError("terminal_detached")
        self.proc.stdin.write(data)
        await asyncio.wait_for(self.proc.stdin.drain(), 3)

    async def resize(self, queue, cols, rows):
        validate(cols, rows)
        await self.send(queue, struct.pack(">cHH", b"S", cols, rows))

    async def input(self, queue, text):
        data = text.encode()
        if not 0 < len(data) <= MAX_INPUT:
            raise OSError("invalid_terminal_input")
        await self.send(queue, struct.pack(">cI", b"D", len(data)) + data)

    async def close(self):
        if self.viewer is not None:
            self.detach(self.viewer)
        self.reader.cancel()
        await asyncio.gather(self.reader, return_exceptions=True)
        await release(self.proc)
        self.log = Scrollback()


class Consoles:
    def __init__(self):
        self.shells = {}

    async def start(self, identifier, cwd, cols, rows):
        self.shells[identifier] = await Console.start(cwd, cols, rows)

    def get(self, identifier):
        if identifier not in self.shells:
            raise OSError("terminal_closed")
        return self.shells[identifier]

    def live(self):
        return {key for key, shell in self.shells.items() if shell.alive}

    async def close(self, identifier):
        shell = self.shells.pop(identifier, None)
        if shell is not None:
            await shell.close()

    async def shutdown(self):
        await asyncio.gather(*(self.close(key) for key in list(self.shells)), return_exceptions=True)
