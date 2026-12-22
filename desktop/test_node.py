"""Test pairing entirely on disposable loopback TLS nodes."""

import socket
import ssl
import subprocess
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx

from desktop.node import (
    DesktopNode,
    SetupError,
    local_address,
    new_settings,
    verify_service,
)
from device.config import Settings


def ephemeral_settings(*args, **kwargs):
    settings = new_settings(*args, **kwargs)
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        settings.port = sock.getsockname()[1]
    return settings


class SetupTests(unittest.TestCase):
    def setUp(self):
        self.base = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.home = self.base / "test"

    def test_no_public_or_loopback_fallback_on_missing_vpn(self):
        for result in ("0.0.0.0", "127.0.0.1", "192.168.0.10", "100.128.1.1", "invalid"):
            with patch("desktop.node.tailnet_ip", return_value=result), self.assertRaises(SetupError):
                DesktopNode(self.home).start(name="test", role="primary")
        with patch("desktop.node.tailnet_ip", side_effect=subprocess.TimeoutExpired("test", 3)):
            with self.assertRaises(SetupError):
                local_address()
        with patch("desktop.node.tailnet_ip", return_value="100.100.20.20"):
            self.assertEqual(local_address(), "100.100.20.20")
        self.assertFalse(self.home.exists())

    def test_setup_scopes_only_selected_project(self):
        project = self.base / "项目"
        project.mkdir()
        settings = new_settings(self.home, "100.80.1.1", " 测试 ", "primary", project)
        self.assertEqual(settings.projects, {"项目": project})
        self.assertEqual(settings.name, "测试")
        self.assertFalse(settings.terminal or settings.resume or settings.capture or settings.skydive)
        for path in [self.home, Path.home(), Path(self.home.anchor), Path("relative")]:
            with self.assertRaises(SetupError):
                new_settings(self.home, "100.80.1.1", "test", "primary", path)
        for name in ("", " ", "a\nb", "x" * 81):
            with self.assertRaises(SetupError):
                new_settings(self.home, "100.80.1.1", name, "primary")

    def test_incomplete_or_nonmatching_homes_are_never_reset(self):
        self.home.mkdir(mode=0o700)
        old = self.home / "workspace.sqlite"
        old.write_bytes(b"untouched")
        with patch("desktop.node.local_address", return_value="127.0.0.1"):
            with self.assertRaises(SetupError):
                DesktopNode(self.home).start(name="test", role="primary")
            self.assertFalse((self.home / "config.json").exists())
            Settings(address="100.70.1.2", directory=self.home / "drop").initialize(self.home)
            with self.assertRaises(SetupError):
                DesktopNode(self.home).start()
        self.assertEqual(old.read_bytes(), b"untouched")
        self.assertFalse((self.home / "identity.pem").exists())


class PairingTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve() / "node"
        self.enterContext(patch("desktop.node.local_address", return_value="127.0.0.1"))
        self.enterContext(patch("desktop.node.new_settings", ephemeral_settings))
        self.node = DesktopNode(self.home)
        self.addCleanup(self.node.close)
        self.node.start(name="测试电脑", role="primary")
        self.config = self.node.settings
        self.store = self.node.store
        self.assertTrue(self.node.owned)

    def test_changes_preserve_advanced_grants_and_refuse_stale_edits(self):
        invitation = self.store.invite(self.config, ["chat", "sessions", "resume", "files"])
        phone = self.store.enroll(invitation["code"], "QA")
        token = "Bearer " + phone["token"]
        record = self.store.clients()[0]
        fields = self.node.available()
        self.node.change_permissions(record, fields, {"files", "upload"})
        expected = {"chat", "sessions", "resume", "files", "upload"}
        self.assertEqual(set(self.store.authenticate(token)["grants"]), expected)
        with self.assertRaises(SetupError):
            self.node.change_permissions(record, fields, set())
        current = self.store.clients()[0]
        with self.assertRaises(SetupError):
            self.node.change_permissions(current, fields | {"terminal"}, {"terminal"})
        self.assertEqual(set(self.store.authenticate(token)["grants"]), expected)
        self.store.revoke(current["id"])
        with self.assertRaises(SetupError):
            self.node.change_permissions(current, fields, {"files"})
        self.assertIsNone(self.store.authenticate(token))

    def test_replace_and_cancel_only_current_unused_code(self):
        first = self.node.invite({"files"})["code"]
        self.assertTrue(0 < self.node.remaining() <= 300)
        other = self.store.invite(self.config, ["files"])["code"]
        second = self.node.invite({"files"})["code"]
        self.assertIsNone(self.store.enroll(first, "Test"))
        self.node.cancel()
        self.node.cancel()
        self.assertEqual(self.node.remaining(), 0)
        self.assertIsNone(self.store.enroll(second, "Test"))
        self.assertIsNotNone(self.store.enroll(other, "Test"))

    def test_paired_phone_retains_access_after_restarting(self):
        invite = self.node.invite({"files", "upload"})
        self.assertEqual(invite["grants"], ["files", "upload"])
        ctx = ssl.create_default_context(cafile=str(self.home / "identity.pem"))
        with httpx.Client(base_url=invite["endpoint"], verify=ctx, trust_env=False) as client:
            body = {"name": "Phone", "code": invite["code"]}
            reply = client.post("/api/pair", json=body)
            self.assertEqual(reply.status_code, 200)
            self.assertEqual(client.post("/api/pair", json=body).status_code, 401)
            auth = {"authorization": "Bearer " + reply.json()["token"]}
            self.assertEqual(self.node.remaining(), 0)
        self.node.close()
        self.node.start()
        with httpx.Client(base_url=invite["endpoint"], verify=ctx, trust_env=False) as client:
            status = client.get("/api/status", headers=auth)
            self.assertEqual(status.json()["id"], self.config.id)
            self.assertEqual(status.json()["grants"], ["files", "upload"])
            self.assertEqual(self.node.pin, invite["pin"])
            self.assertEqual(client.get("/api/terminals", headers=auth).status_code, 403)
            self.assertTrue(self.store.revoke(reply.json()["id"]))
            self.assertEqual(client.get("/api/status", headers=auth).status_code, 401)

    def test_existing_service_is_not_reconfigured_or_stopped(self):
        config_path = self.home / "config.json"
        original = config_path.read_bytes()
        other = DesktopNode(self.home)
        self.addCleanup(other.close)
        with self.assertRaises(SetupError):
            other.start(name="replacement", role="secondary")
        other.start()
        self.assertFalse(other.owned)
        code = other.invite(set())["code"]
        other.close()
        self.assertEqual(config_path.read_bytes(), original)
        self.assertIsNone(self.store.enroll(code, "Expired"))
        verify_service(self.config, self.home, self.node.pin)
        with self.assertRaises(SetupError):
            verify_service(self.config, self.home, "0" * 64)

    def test_expiry_permissions_and_network_changes(self):
        for grants in ({"upload"}, {"sessions"}, {"terminal"}, {"skydive"}, {"files", "chat"}):
            with self.assertRaises(SetupError):
                self.node.invite(grants)
        code = self.node.invite(set())["code"]
        with self.store.db() as db:
            db.execute("UPDATE invites SET expires=1")
        self.assertEqual(self.node.remaining(), 0)
        self.assertIsNone(self.store.enroll(code, "Expired"))
        with (
            patch("desktop.node.local_address", return_value="100.80.2.3"),
            self.assertRaises(SetupError),
        ):
            self.node.invite({"files"})
        self.assertEqual(self.node.remaining(), 0)
