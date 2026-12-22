"""Windows integration tests on disposable loopback nodes. Never capture the actual desktop."""

import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

from fastapi.testclient import TestClient

from device.api import create_app
from device.config import Settings


@unittest.skipUnless(sys.platform == "win32", "requires a native Windows Python")
class WindowsNodeTests(unittest.TestCase):
    def test_screen_only_enrollment_and_native_inventory(self):
        with tempfile.TemporaryDirectory() as root:
            home = Path(root) / "测试"
            subprocess.run(
                [
                    sys.executable,
                    "-X",
                    "utf8",
                    "-m",
                    "device",
                    "--home",
                    str(home),
                    "init",
                    "--role",
                    "primary",
                    "--name",
                    "主电脑",
                    "--windows-screen",
                    "--loopback",
                ],
                check=True,
                timeout=30,
                stdout=subprocess.DEVNULL,
            )
            settings = Settings.load(home)
            self.assertEqual(settings.name, "主电脑")
            app = create_app(home, settings)
            store = app.state.store
            with TestClient(app) as client:
                code = store.invite(settings, ["screen"])["code"]
                body = dict(name="QA", code=code)
                token = client.post("/api/pair", json=body).json()["token"]
                self.assertEqual(client.post("/api/pair", json=body).status_code, 401)
                auth = {"Authorization": "Bearer " + token}
                status = client.get("/api/status", headers=auth).json()
                self.assertEqual(status["grants"], ["screen"])
                self.assertEqual(status["platform"], "Windows")
                self.assertGreaterEqual(status["freeBytes"], 0)
                self.assertTrue(0 <= status["disk"] <= 100)
                self.assertEqual(client.get("/api/terminals", headers=auth).status_code, 403)
                self.assertEqual(client.get("/api/skydive", headers=auth).status_code, 403)
                reply = client.get("/api/displays", headers=auth)
                self.assertEqual(reply.status_code, 200)
                self.assertEqual(reply.json()["permitted"], bool(reply.json()["displays"]))
                self.assertEqual(client.delete("/api/pair", headers=auth).status_code, 204)
                self.assertEqual(client.get("/api/displays", headers=auth).status_code, 401)
