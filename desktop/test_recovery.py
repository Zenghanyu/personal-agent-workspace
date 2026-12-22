"""Original directory selection using disposable identities and loopback TLS."""

import os
import socket
import ssl
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx

from desktop.node import DesktopNode, SetupError, verify_service
from desktop.recovery import preview_node
from desktop.test_node import ephemeral_settings
from device.config import Settings
from device.identity import Store, certificate


class OriginalNodeTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.home = self.root / "原节点 #2"
        self.local = self.enterContext(patch("desktop.node.local_address", return_value="127.0.0.1"))
        self.settings = ephemeral_settings(self.home, "127.0.0.1", "Studio", "primary")
        self.settings.initialize(self.home)
        self.store = Store(self.home)
        self.invite = self.store.invite(self.settings, ["files", "upload"])
        self.phone = self.store.enroll(self.invite["code"], "Phone")
        self.node = DesktopNode(self.home)
        self.addCleanup(self.node.close)

    def contents(self):
        return {f.name: f.read_bytes() for f in self.home.iterdir() if f.is_file()}

    def test_preview_no_writes_or_secrets_then_reconnect_with_original_credential(self):
        original = self.contents()
        preview = preview_node(self.home)
        self.assertEqual(preview.grants, {"files", "upload"})
        self.assertEqual(len(preview.phones), 1)
        self.assertEqual(preview.pin, self.invite["pin"])
        self.assertNotIn(self.phone["token"], repr(preview))
        self.assertEqual(self.contents(), original)
        self.local.assert_not_called()
        self.node.start(original=preview)
        self.assertTrue(self.node.owned)
        tls = ssl.create_default_context(cafile=str(self.home / "identity.pem"))
        headers = {"Authorization": "Bearer " + self.phone["token"]}
        with httpx.Client(verify=tls, trust_env=False, base_url=self.settings.endpoint) as client:
            status = client.get("/api/status", headers=headers).raise_for_status().json()
            self.assertEqual(status["id"], self.settings.id)
            self.assertEqual(status["grants"], ["files", "upload"])
            self.assertEqual(client.get("/api/sessions", headers=headers).status_code, 403)
        self.node.close()
        for name in ("config.json", "identity.pem", "identity.key"):
            self.assertEqual((self.home / name).read_bytes(), original[name])

    def test_missing_and_damaged_data_is_never_initialized(self):
        absent = self.root / "never-create"
        with self.assertRaises(SetupError):
            preview_node(absent)
        self.assertFalse(absent.exists())
        for name in ("config.json", "identity.pem", "identity.key", "workspace.sqlite"):
            file = self.home / name
            original = file.read_bytes()
            file.unlink()
            with self.assertRaises(SetupError):
                preview_node(self.home)
            self.assertFalse(file.exists())
            file.write_bytes(b"damaged")
            with self.assertRaises(SetupError):
                preview_node(self.home)
            self.assertEqual(file.read_bytes(), b"damaged")
            file.write_bytes(original)

    def test_certificate_from_another_node_and_substituted_key(self):
        other = self.root / "other"
        settings = Settings(directory=other / "files")
        certificate(other, settings)
        for name in ("identity.pem", "identity.key"):
            original = (self.home / name).read_bytes()
            (self.home / name).write_bytes((other / name).read_bytes())
            with self.assertRaises(SetupError):
                preview_node(self.home)
            (self.home / name).write_bytes(original)

    @unittest.skipUnless(os.name == "posix", "local symlinks")
    def test_links_in_directory_or_private_files_are_refused(self):
        link = self.root / "link"
        link.symlink_to(self.home, target_is_directory=True)
        with self.assertRaises(SetupError):
            preview_node(link)
        for name in ("identity.key", "workspace.sqlite", "workspace.sqlite-wal"):
            path = self.home / name
            target = self.root / "saved"
            if path.exists():
                path.rename(target)
            path.symlink_to(target)
            with self.assertRaises(SetupError):
                preview_node(self.home)
            path.unlink()
            if target.exists():
                target.rename(path)

    def test_change_between_confirmation_and_start_never_binds(self):
        for change in [
            lambda: self.store.set_grants(self.phone["id"], {"files"}),
            lambda: self.store.invite(self.settings, ["sessions"]),
            lambda: self.store.revoke(self.phone["id"]),
            lambda: self.settings.replace(self.home, name="New name"),
            lambda: (self.home / "workspace.sqlite").unlink(),
        ]:
            before = preview_node(self.home)
            change()
            with patch.object(self.node, "_serve") as serve, self.assertRaises(SetupError):
                self.node.start(original=before)
            serve.assert_not_called()
            self.assertIsNone(self.node.store)
        self.assertFalse((self.home / "workspace.sqlite").exists())

    def test_existing_service_is_verified_and_never_stopped(self):
        self.node.start()
        live = preview_node(self.home)
        second = DesktopNode(self.home)
        self.addCleanup(second.close)
        second.start(original=live)
        self.assertFalse(second.owned)
        second.close()
        verify_service(self.settings, self.home, live.pin)

    def test_old_capture_path_cannot_run_from_selected_directory(self):
        old = self.root / "old" / "helper"
        self.settings.replace(self.home, capture=old)
        with patch("desktop.node.capture_helper", return_value=None):
            self.node.start(original=preview_node(self.home))
        self.assertIsNone(self.node.settings.capture)
        self.node.verify_owned()
        self.assertEqual(Settings.load(self.home).capture, old)

    def test_address_or_port_failure_does_not_replace_data(self):
        initial = self.contents()
        before = preview_node(self.home)
        self.local.return_value = "100.79.12.23"
        with self.assertRaises(SetupError):
            self.node.start(original=before)
        self.local.return_value = self.settings.address
        with socket.socket() as occupied:
            occupied.bind((self.settings.address, self.settings.port))
            occupied.listen()
            with patch("desktop.node.verify_service", side_effect=SetupError("Other service")):
                with self.assertRaises(SetupError):
                    self.node.start(original=before)
        self.assertEqual(initial, self.contents())
        self.assertIsNone(self.node.store)
