import os
import socket
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path
from types import SimpleNamespace as NS
from unittest.mock import Mock, patch

import psutil
from fastapi.testclient import TestClient

from device.api import create_app
from device.config import Settings
from device.web import MAX_BYTES, apps


class Page(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        self.server.seen.append((self.path, self.headers))
        self.send_response(302 if self.path == "/redirect" else 200)
        if self.path == "/redirect":
            self.send_header("Location", "/private")
        self.send_header("Content-Type", "application/zip" if self.path == "/archive" else "text/html")
        self.send_header("Set-Cookie", "ignored=1")
        self.end_headers()
        self.wfile.write(b"a" * (MAX_BYTES + 1) if self.path == "/large" else b"<p>Workspace</p>")


class PreviewTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.server = ThreadingHTTPServer(("127.0.0.1", 0), Page)
        self.server.seen = []
        self.addCleanup(self.server.server_close)
        self.addCleanup(self.server.shutdown)
        threading.Thread(
            target=self.server.serve_forever, kwargs={"poll_interval": 0.05}, daemon=True
        ).start()
        self.settings = Settings(
            projects={"Demo": self.root},
            previews={"Demo": f"http://127.0.0.1:{self.server.server_port}"},
            directory=self.root / "files",
        )
        self.app = create_app(self.root, self.settings)
        self.api = self.enterContext(TestClient(self.app))
        store = self.app.state.store

        def register(grant):
            return store.enroll(store.invite(self.settings, [grant])["code"], "phone")

        self.limited = {"Authorization": "Bearer " + register("sessions")["token"]}
        owner = register("preview")
        self.owner = owner["id"]
        self.headers = {"Authorization": "Bearer " + owner["token"], "Cookie": "private=1"}
        self.item = self.api.get("/api/previews", headers=self.headers).json()[0]
        self.url = "/api/previews/" + self.item["id"] + "/resource"

    def test_private_view_headers_and_access(self):
        self.assertEqual(self.item["name"], "Demo")
        self.assertEqual(self.api.get(self.url).status_code, 401)
        self.assertEqual(self.api.get(self.url, headers=self.limited).status_code, 403)
        self.assertEqual(self.api.post(self.url, headers=self.headers, json={}).status_code, 405)
        response = self.api.get(self.url, params={"path": "/assets/page?q=ok"}, headers=self.headers)
        self.assertEqual(response.text, "<p>Workspace</p>")
        self.assertEqual(response.headers["cache-control"], "no-store")
        self.assertNotIn("set-cookie", response.headers)
        path, upstream = self.server.seen[0]
        self.assertEqual(path, "/assets/page?q=ok")
        self.assertIsNone(upstream.get("Authorization"))
        self.assertIsNone(upstream.get("Cookie"))
        self.app.state.store.revoke(self.owner)
        self.assertEqual(self.api.get(self.url, headers=self.headers).status_code, 401)

    def test_rejects_unknown_origins_paths_redirects_and_archives(self):
        for path in (
            "https://example.invalid",
            "//other",
            "/../home",
            "/%2E%2e/private",
            "/%252e%252e/",
            "/.git/config",
            "/%2Fhost",
            "/.env",
            "/x.key",
            "/a#b",
            "/a\\b",
            "/@fs/private",
        ):
            self.assertEqual(
                self.api.get(self.url, params={"path": path}, headers=self.headers).status_code,
                400,
                path,
            )
        self.assertEqual(self.server.seen, [])
        for name, status in [("redirect", 502), ("archive", 415), ("large", 413)]:
            self.assertEqual(
                self.api.get(self.url, params={"path": "/" + name}, headers=self.headers).status_code,
                status,
            )
        self.assertEqual([x[0] for x in self.server.seen], ["/redirect", "/archive", "/large"])

    def test_configuration_and_live_discovery(self):
        for value in (
            "http://localhost:8000",
            "http://127.0.0.1:1234/user",
            "https://127.0.0.1:9000",
            "http://127.0.0.1:18789",
            "http://127.0.0.1:17443",
            "http://127.0.0.1:65536",
        ):
            with self.assertRaises(ValueError):
                Settings(previews={"app": value})
        home = self.root / "node"
        self.settings.initialize(home)
        update = self.settings.replace(home, previews={}, web_projects=["Demo"])
        self.assertEqual(update, Settings.load(home))
        with self.assertRaises(ValueError):
            self.settings.replace(home, previews={})
        proc = Mock(pid=100000000)
        if hasattr(os, "getuid"):
            proc.uids.return_value = NS(effective=os.getuid())
        proc.username.return_value = psutil.Process().username()
        proc.cmdline.return_value = ["python", "-m", "http.server"]
        proc.cwd.return_value = str(self.root)
        proc.net_connections.return_value = [
            NS(status=psutil.CONN_LISTEN, type=socket.SOCK_STREAM, laddr=("127.0.0.1", 8800))
        ]
        proc.create_time.return_value = 1
        with patch("device.web.psutil.process_iter", return_value=[proc]):
            first = apps(update)
            self.assertEqual(len(first), 1)
            proc.create_time.return_value = 2
            self.assertNotEqual(set(apps(update)), set(first))
            proc.cwd.return_value = str(self.root.parent)
            self.assertFalse(apps(update))
            if os.name == "posix":
                (self.root / "other/app").mkdir(parents=True)
                (self.root / "selected").symlink_to(self.root / "other", target_is_directory=True)
                update.projects["Demo"] = self.root / "selected/app"
                proc.cwd.return_value = str(self.root / "other/app")
                self.assertFalse(apps(update))
