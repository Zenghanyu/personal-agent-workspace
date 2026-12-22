"""Run the installation probe against disposable HTTPS listeners on loopback."""

import ssl
import tempfile
import threading
import unittest
from http.server import BaseHTTPRequestHandler, HTTPServer
from pathlib import Path

from deploy.check_node import check
from device.config import Settings
from device.identity import certificate


class Status(BaseHTTPRequestHandler):
    def do_GET(self):
        self.server.requests.append((self.path, self.headers.get("Authorization")))
        self.send_response(self.server.status)
        self.end_headers()

    def log_message(self, *args):
        pass


class ProbeTests(unittest.TestCase):
    def setUp(self):
        folder = tempfile.TemporaryDirectory()
        self.addCleanup(folder.cleanup)
        self.root = Path(folder.name)
        self.server = HTTPServer(("127.0.0.1", 0), Status)
        self.addCleanup(self.server.server_close)
        self.home = self.node("original")

    def node(self, name):
        home = self.root / name
        cfg = Settings(port=self.server.server_port, directory=home / "deliveries")
        cfg.initialize(home)
        certificate(home, cfg)
        return home

    def start(self, home, status=401):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(home / "identity.pem", home / "identity.key")
        self.server.socket = context.wrap_socket(self.server.socket, server_side=True)
        self.server.requests = []
        self.server.status = status
        thread = threading.Thread(target=self.server.serve_forever, args=(0.01,), daemon=True)
        thread.start()
        self.addCleanup(thread.join, 2)
        self.addCleanup(self.server.shutdown)

    def test_status_without_phone_token(self):
        self.start(self.home)
        check(self.home, wait=0)
        self.assertEqual(self.server.requests, [("/api/status", None)])

    def test_other_identity_on_same_address(self):
        self.start(self.node("other"))
        with self.assertRaisesRegex(SystemExit, "TLS"):
            check(self.home, wait=0)
        self.assertEqual(self.server.requests, [])

    def test_no_anonymous_success(self):
        self.start(self.home, status=200)
        with self.assertRaisesRegex(SystemExit, "HTTP 200"):
            check(self.home, wait=0)

    def test_offline(self):
        self.server.server_close()
        with self.assertRaisesRegex(SystemExit, "未就绪"):
            check(self.home, wait=0)

    def test_missing_identity_is_not_regenerated(self):
        cert = self.home / "identity.pem"
        cert.unlink()
        with self.assertRaisesRegex(SystemExit, "原节点目录"):
            check(self.home, wait=0)
        self.assertFalse(cert.exists())
