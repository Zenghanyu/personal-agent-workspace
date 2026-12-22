import asyncio
import os
import shutil
import time
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from device.api import create_app
from device.config import Settings
from device.identity import Store
from device.terminal import Attachment, Create, Terminals


def fixture(test):
    root = TemporaryDirectory()
    test.addCleanup(root.cleanup)
    path = Path(root.name).resolve()
    test.enterContext(patch.dict(os.environ, {"HOME": str(path), "SHELL": "/bin/sh"}))
    settings = Settings(directory=path / "files", terminal=True)
    return path, settings


@unittest.skipUnless(os.name == "posix" and shutil.which("tmux"), "needs tmux and Unix PTY")
class TerminalTests(unittest.TestCase):
    def setUp(self):
        path, settings = fixture(self)
        self.app = create_app(path, settings)
        self.client = self.enterContext(TestClient(self.app))

        def auth(grants):
            store = self.app.state.store
            code = store.invite(settings, grants)["code"]
            token = store.enroll(code, "mobile")["token"]
            return {"authorization": "Bearer " + token}

        self.owner, self.other, self.restricted = auth(["terminal"]), auth(["terminal"]), auth(["files"])

    def test_terminal_rejects_redirected_project_ancestor_before_launch(self):
        settings = self.app.state.settings
        base = settings.directory.parent
        (base / "other/app").mkdir(parents=True)
        settings.projects["work"] = base / "selected/app"
        (base / "selected").symlink_to(base / "other", target_is_directory=True)
        with patch.object(self.app.state.terminals, "start") as start:
            response = self.client.post(
                "/api/terminals",
                json=dict(title="QA", cols=80, rows=24, project="work"),
                headers=self.owner,
            )
            self.assertEqual(response.status_code, 403)
            start.assert_not_called()

    def test_removing_terminal_grant_reaps_disconnected_shell(self):
        store = self.app.state.store
        owner = store.authenticate(self.owner["authorization"])["id"]
        body = dict(title="temporary", cols=80, rows=24)
        response = self.client.post("/api/terminals", json=body, headers=self.owner)
        self.assertEqual(response.status_code, 200)
        self.assertTrue(store.set_grants(owner, {"sessions"}))
        self.assertEqual(self.client.get("/api/terminals", headers=self.owner).status_code, 403)
        deadline = time.monotonic() + 6
        while self.app.state.terminals.owned(owner) and time.monotonic() < deadline:
            time.sleep(0.05)
        self.assertEqual(self.app.state.terminals.owned(owner), [])
        self.assertEqual(store.authenticate(self.owner["authorization"])["grants"], ["sessions"])

    def test_ownership_and_grant(self):
        body = dict(title="session", cols=80, rows=24)
        self.assertEqual(
            self.client.post("/api/terminals", json=body, headers=self.restricted).status_code, 403
        )
        response = self.client.post("/api/terminals", json=body, headers=self.owner)
        self.assertEqual(response.status_code, 200, response.text)
        identifier = response.json()["id"]
        endpoint = f"/api/terminals/{identifier}"
        try:
            self.assertEqual(self.client.get("/api/terminals", headers=self.other).json(), [])
            self.assertEqual(self.client.delete(endpoint, headers=self.other).status_code, 404)
            for headers in (
                {},
                self.restricted,
                self.other,
                {**self.owner, "origin": "https://example.org"},
            ):
                with self.assertRaises(WebSocketDisconnect):
                    with self.client.websocket_connect(endpoint + "/stream", headers=headers):
                        self.fail("unauthorized socket accepted")
            with self.client.websocket_connect(endpoint + "/stream", headers=self.owner) as ws:
                with self.assertRaises(WebSocketDisconnect):
                    with self.client.websocket_connect(endpoint + "/stream", headers=self.owner):
                        self.fail("two simultaneous writers")
                ws.send_text('{"cols":-1,"rows":2}')
            self.assertTrue(self.client.get("/api/terminals", headers=self.owner).json()[0]["alive"])
            self.assertEqual(self.client.get(endpoint + "/history", headers=self.owner).status_code, 200)
        finally:
            self.client.delete("/api/pair", headers=self.owner).raise_for_status()
        with self.app.state.store.db() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM terminals").fetchone()[0], 0)


class Stream:
    def __init__(self):
        self.queue = asyncio.Queue()
        self.data = asyncio.Queue()

    async def receive(self):
        return await self.queue.get()

    async def send_bytes(self, data):
        await self.data.put(data)

    async def until(self, expected):
        async with asyncio.timeout(6):
            buf = bytearray()
            while expected not in buf:
                buf.extend(await self.data.get())

    async def send(self, data):
        await self.queue.put({"type": "websocket.receive", "bytes": data})


@unittest.skipUnless(os.name == "posix" and shutil.which("tmux"), "needs tmux and Unix PTY")
class PtyTests(unittest.IsolatedAsyncioTestCase):
    async def test_input_resize_interrupt_and_rejoin(self):
        root, settings = fixture(self)
        manager = Terminals(Store(root), settings)
        body = Create(title="test", rows=24, cols=80)
        identifier = (await manager.create("mobile", body))["id"]
        self.addAsyncCleanup(manager.remove, "mobile", identifier)

        async def attach(first):
            socket = Stream()
            async with Attachment(manager, identifier, "mobile").open(80, 24) as proc:
                running = asyncio.create_task(proc.run(socket, lambda: True))
                try:
                    await asyncio.wait_for(socket.data.get(), 4)
                    if first:
                        await socket.send(
                            "export PAW_MESSAGE=测试; printf 'RESULT_%s\\n' $PAW_MESSAGE\r".encode()
                        )
                        await socket.until("RESULT_测试".encode())
                        await socket.queue.put(
                            dict(type="websocket.receive", text='{"rows":32,"cols":91}')
                        )
                        # tmux may still be waiting for terminal feature replies.
                        for _ in range(40):
                            dimensions = await manager.tmux(
                                "mobile",
                                "display-message",
                                "-p",
                                "-t",
                                "=" + identifier + ":",
                                "#{pane_height} #{pane_width}",
                            )
                            if dimensions.strip() == "31 91":
                                break
                            await asyncio.sleep(0.05)
                        self.assertEqual(dimensions.strip(), "31 91")
                        # The tmux server coalesces bursts of resize events before it
                        # applies the PTY ioctl to the underlying shell.
                        await asyncio.sleep(0.5)
                        await socket.send(b"stty size\r")
                        # tmux's status bar occupies one row by default.
                        await socket.until(b"31 91")
                        await socket.send(b"sleep 25\r")
                        await asyncio.sleep(0.2)
                        await socket.send(b"\x03")
                        await asyncio.sleep(0.1)
                        await socket.send(b"printf 'INT_%s\\n' OK\r")
                        await socket.until(b"INT_OK")
                    else:
                        await socket.send(b"printf 'REJOIN_%s\\n' $PAW_MESSAGE\r")
                        await socket.until("REJOIN_测试".encode())
                finally:
                    await socket.queue.put({"type": "websocket.disconnect"})
                    await asyncio.wait_for(running, 3)

        await attach(True)
        await attach(False)
        self.assertTrue((await manager.list("mobile"))[0]["alive"])
