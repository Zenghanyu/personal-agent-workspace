import asyncio
import os
import sys
import time
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from types import SimpleNamespace
from unittest.mock import patch

from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from device.api import create_app
from device.config import Settings
from device.screen import MAX_FRAME, read_frames

INDEX = '{"permitted":true,"displays":[{"id":42,"width":800,"height":600,"primary":true}]}'
FAKE = r"""
from pathlib import Path
import os, sys, time
root=Path(__file__).parent
if sys.argv[1:] == ["list"]:
    print((root / "index").read_text())
    sys.exit(0)
if sys.argv[1:] != ["stream","42","detail"]:
    sys.exit(1)
(root / "pid").write_text(str(os.getpid()))
while True:
    data=b"\xff\xd8test-image\xff\xd9"
    sys.stdout.buffer.write(len(data).to_bytes(4,"big")+data)
    sys.stdout.buffer.flush()
    time.sleep(0.04)
"""


@unittest.skipUnless(os.name == "posix", "Subprocess helper stub")
class ScreenTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(TemporaryDirectory())).resolve()
        mock = self.home / "display"
        mock.write_text("#!" + sys.executable + "\n" + FAKE)
        mock.chmod(0o700)
        self.index = self.home / "index"
        self.index.write_text(INDEX)
        self.pid = self.home / "pid"
        self.enterContext(patch("device.access.sys", SimpleNamespace(platform="darwin")))
        self.settings = Settings(capture=mock, directory=self.home / "drop")
        self.app = create_app(self.home, self.settings)
        self.client = self.enterContext(TestClient(self.app))
        self.viewer, self.identity = self.pair(["screen"])
        self.limited, _ = self.pair(["sessions"])
        self.path = "/api/displays/42/stream?profile=detail"

    def pair(self, grants):
        store = self.app.state.store
        client = store.enroll(store.invite(self.settings, grants)["code"], "phone")
        return {"authorization": "Bearer " + client["token"]}, client["id"]

    def stopped(self):
        pid = int(self.pid.read_text())
        for _ in range(80):
            try:
                os.kill(pid, 0)
            except ProcessLookupError:
                return
            time.sleep(0.025)
        self.fail("capture child process survived")

    def test_authorization_consent_and_input(self):
        self.assertEqual(self.client.get("/api/displays").status_code, 401)
        self.assertEqual(self.client.get("/api/displays", headers=self.limited).status_code, 403)
        self.assertEqual(
            self.client.get("/api/displays", headers=self.viewer).json()["displays"][0]["id"], 42
        )
        for url, headers in [
            (self.path, self.limited),
            (self.path, {**self.viewer, "Origin": "https://example.org"}),
            (self.path.replace("42", "1"), self.viewer),
            (self.path.replace("detail", "unknown"), self.viewer),
        ]:
            with self.assertRaises(WebSocketDisconnect):
                with self.client.websocket_connect(url, headers=headers):
                    pass
        self.index.write_text('{"permitted":false,"displays":[]}')
        self.assertFalse(self.client.get("/api/displays", headers=self.viewer).json()["permitted"])
        with self.assertRaises(WebSocketDisconnect):
            with self.client.websocket_connect(self.path, headers=self.viewer):
                pass
        self.assertFalse(self.pid.exists())
        self.index.write_text(INDEX)
        with self.client.websocket_connect(self.path, headers=self.viewer) as ws:
            self.assertEqual(ws.receive_bytes(), b"\xff\xd8test-image\xff\xd9")
            ws.send_text("click")
            with self.assertRaises(WebSocketDisconnect):
                for _ in range(8):
                    ws.receive_bytes()
        self.stopped()

    def test_disconnect_stops_capture(self):
        with self.client.websocket_connect(self.path, headers=self.viewer) as ws:
            self.assertTrue(ws.receive_bytes())
        self.stopped()

    def test_revocation_and_exclusive_viewer(self):
        with self.client.websocket_connect(self.path, headers=self.viewer) as ws:
            self.assertTrue(ws.receive_bytes())
            with self.assertRaises(WebSocketDisconnect):
                with self.client.websocket_connect(self.path, headers=self.viewer):
                    pass
            self.app.state.store.revoke(self.identity)
            with self.assertRaises(WebSocketDisconnect):
                for _ in range(8):
                    ws.receive_bytes()
        self.stopped()

    def test_bad_helper_output(self):
        self.index.write_text("x" * 65537)
        self.assertEqual(self.client.get("/api/displays", headers=self.viewer).status_code, 503)
        self.index.write_text("not-json")
        self.assertEqual(self.client.get("/api/displays", headers=self.viewer).status_code, 503)


class FrameTests(unittest.IsolatedAsyncioTestCase):
    async def test_frame_boundaries_and_backpressure(self):
        data = [b"\xff\xd8" + bytes([n]) + b"\xff\xd9" for n in range(6)]
        pipe = asyncio.StreamReader()
        pipe.feed_data(b"".join(len(frame).to_bytes(4, "big") + frame for frame in data))
        pipe.feed_data((MAX_FRAME + 1).to_bytes(4, "big"))
        queue = asyncio.Queue(maxsize=1)
        with self.assertRaises(ValueError):
            await read_frames(pipe, queue)
        self.assertEqual(queue.get_nowait(), data[-1])
        pipe.feed_data(b"\x00\x00\x00\x04nope")
        with self.assertRaises(ValueError):
            await read_frames(pipe, queue)
