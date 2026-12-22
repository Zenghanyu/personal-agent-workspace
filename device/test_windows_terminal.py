"""Windows terminal protocol with a local echo worker plus a native Windows acceptance test."""

import asyncio
import contextlib
import os
import subprocess
import sys
import tempfile
import time
import unittest
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import psutil
from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from device import windows_terminal as win
from device.api import create_app
from device.config import Settings
from device.identity import Store
from device.terminal import Create, Terminals, WindowsAttachment

ECHO = r"""
import os, runpy, sys
protocol = runpy.run_path(sys.argv[1])
assert "PAW_PRIVATE_TEST" not in os.environ
class Echo:
    def set_size(self, cols, rows):
        print(f"size={cols}x{rows}",flush=True)
    def write(self, text):
        sys.stdout.buffer.write(b"\x1b[32moutput:" + text.encode() + b"\x1b[0m\n")
        sys.stdout.buffer.flush()
sys.stdout.buffer.write(protocol["READY"])
sys.stdout.buffer.flush()
try:
    protocol["consume"](Echo(), sys.stdin.buffer)
except EOFError:
    pass
"""


async def echo(cwd, cols, rows):
    return await asyncio.create_subprocess_exec(
        sys.executable,
        "-I",
        "-u",
        "-c",
        ECHO,
        str(win.WORKER),
        cwd=cwd,
        env=win.environment(),
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
    )


class ConsoleTests(unittest.TestCase):
    def setUp(self):
        home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch.dict(os.environ, {"PAW_PRIVATE_TEST": "excluded"}))
        self.enterContext(patch.object(win, "launch", echo))
        self.enterContext(patch("device.access.sys", SimpleNamespace(platform="win32")))
        self.enterContext(patch.object(win, "supported", return_value=True))
        settings = Settings(directory=home / "files", terminal=True)
        app = create_app(home, settings)
        self.manager = app.state.terminals
        self.manager.windows = win.Consoles()
        self.store = app.state.store
        self.stack = self.enterContext(contextlib.ExitStack())
        self.client = self.stack.enter_context(TestClient(app))

        def pair(permission):
            code = self.store.invite(settings, [permission])["code"]
            row = self.store.enroll(code, "QA")
            return row["id"], {"authorization": "Bearer " + row["token"]}

        self.owner, self.auth = pair("terminal")
        _, self.other = pair("terminal")
        _, self.limited = pair("sessions")
        self.body = dict(title="QA", cols=80, rows=24)
        created = self.client.post("/api/terminals", headers=self.auth, json=self.body)
        self.assertEqual(created.status_code, 200)
        self.key = created.json()["id"]
        self.path = "/api/terminals/" + self.key
        self.worker = self.manager.windows.get(self.key).proc

    def connect(self, auth=None):
        return self.client.websocket_connect(self.path + "/stream", headers=auth or self.auth)

    def wait(self, check):
        deadline = time.monotonic() + 7
        while not check():
            if time.monotonic() > deadline:
                self.fail("Conditional wait timed out")
            time.sleep(0.03)

    def history(self):
        response = self.client.get(self.path + "/history", headers=self.auth)
        self.assertEqual(response.status_code, 200)
        return response.json()["text"]

    def test_owner_rejoin_resize_and_shutdown(self):
        for headers in [self.other, self.limited, {**self.auth, "Origin": "https://example.org"}]:
            with self.assertRaises(WebSocketDisconnect), self.connect(headers):
                self.fail("Unauthorized attachment")
        self.assertEqual(self.client.get(self.path + "/history", headers=self.other).status_code, 404)
        self.assertEqual(self.client.delete(self.path, headers=self.other).status_code, 404)
        self.assertEqual(
            self.client.post("/api/terminals", headers=self.limited, json=self.body).status_code, 403
        )
        with self.connect() as ws:
            with self.assertRaises(WebSocketDisconnect), self.connect():
                self.fail("Duplicate attachment")
            ws.send_json(dict(cols=111, rows=28))
            raw = "测试\n终端".encode()
            ws.send_bytes(raw[:1])
            ws.send_bytes(raw[1:])
            self.wait(lambda: "output:测试\n终端" in self.history())
            self.assertIn("size=111x28", self.history())
        self.wait(lambda: self.key not in self.manager.writers)
        self.assertIsNone(self.worker.returncode)
        with self.connect() as ws:
            replay = ws.receive_bytes()
            self.assertIn("测试\r\n终端".encode(), replay)
            self.assertNotIn(b"\x1b", replay)
            ws.send_bytes(b"once")
            self.wait(lambda: "output:once" in self.history())
            self.assertEqual(self.history().count("output:once"), 1)
        self.assertEqual(self.client.delete(self.path, headers=self.auth).status_code, 204)
        self.assertIsNotNone(self.worker.returncode)

    def test_revoke_closes_detached_terminal(self):
        self.assertTrue(self.store.set_grants(self.owner, ["sessions"]))
        self.wait(lambda: self.worker.returncode is not None and not self.manager.owned(self.owner))
        self.assertEqual(self.client.get(self.path + "/history", headers=self.auth).status_code, 403)

    def test_revoke_while_attached_and_node_shutdown(self):
        with self.connect():
            self.client.delete("/api/pair", headers=self.auth).raise_for_status()
            self.assertIsNotNone(self.worker.returncode)
            self.assertFalse(self.manager.owned(self.owner))
        extra = self.client.post("/api/terminals", headers=self.other, json=self.body).json()
        proc = self.manager.windows.get(extra["id"]).proc
        self.stack.close()
        self.assertIsNotNone(proc.returncode)


class Wire:
    def __init__(self):
        self.keys = asyncio.Queue()
        self.output = asyncio.Queue()

    async def receive(self):
        return await self.keys.get()

    async def send_bytes(self, data):
        await self.output.put(data)

    async def type(self, text):
        await self.keys.put({"type": "websocket.receive", "bytes": text.encode()})

    async def expect(self, marker):
        received = bytearray()
        async with asyncio.timeout(20):
            while marker.encode() not in received:
                block = await self.output.get()
                if b"\x1b[6n" in block:
                    await self.type("\x1b[1;1R")
                received.extend(block)
                del received[:-65536]


@unittest.skipUnless(sys.platform == "win32", "Native Windows ConPTY")
class NativeConsoleTests(unittest.IsolatedAsyncioTestCase):
    def test_native_prerequisites_in_isolated_worker(self):
        # Exercise the same Win32 calls in a disposable process. Report failures only
        # in the native test, without logging live terminal output on paired nodes.
        program = """
import os, sys, runpy, traceback
worker = runpy.run_path(sys.argv[1])
try:
    job = worker['contain']()
    console = worker['open_console'](80, 24)
    assert console.isalive()
    console.set_size(90, 31)
    assert console.pid
except BaseException:
    traceback.print_exc()
    sys.stderr.flush()
    os._exit(1)
os._exit(0)
"""
        with tempfile.TemporaryDirectory() as cwd:
            subprocess.run(
                [sys.executable, "-I", "-c", program, str(win.WORKER)],
                cwd=cwd,
                env=win.environment(),
                check=True,
                timeout=20,
                creationflags=subprocess.CREATE_NO_WINDOW,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
            )

    async def test_powershell_rejoin_and_job_cleanup(self):
        self.assertTrue(win.supported())
        home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        manager = Terminals(Store(home), Settings(directory=home / "files", terminal=True))
        self.addAsyncCleanup(manager.shutdown)
        key = (await manager.create("mobile", Create(title="native", rows=24, cols=80)))["id"]
        worker = manager.windows.get(key).proc

        @contextlib.asynccontextmanager
        async def attach():
            wire = Wire()
            async with WindowsAttachment(manager, key, "mobile").open(90, 31) as terminal:
                task = asyncio.create_task(terminal.run(wire, lambda: True))
                try:
                    yield wire
                finally:
                    await wire.keys.put({"type": "websocket.disconnect"})
                    await asyncio.wait_for(task, 5)

        async with attach() as wire:
            await wire.expect("PS ")
            await wire.type("$paw = 6 * 7\r")
            await wire.type("Write-Output ('PAW_A_' + $paw)\r")
            await wire.expect("PAW_A_42")
        self.assertIsNone(worker.returncode)
        async with attach() as wire:
            await wire.type("Write-Output ('PAW_B_' + $paw)\r")
            await wire.expect("PAW_B_42")
        self.assertIn("PAW_B_42", await manager.history("mobile", key))
        children = psutil.Process(worker.pid).children(recursive=True)
        shells = [p for p in children if p.name().lower() == "powershell.exe"]
        self.assertTrue(shells)
        await manager.revoke("mobile")
        self.assertIsNotNone(worker.returncode)
        _, alive = await asyncio.to_thread(psutil.wait_procs, shells, timeout=6)
        self.assertEqual(alive, [])
