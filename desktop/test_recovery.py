"""Original directory selection using disposable identities and loopback TLS."""

import json
import os
import shutil
import socket
import ssl
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx

from desktop.node import DesktopNode, SetupError, verify_service
from desktop.recent import RecentNode
from desktop.recovery import locate_node, preview_node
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

    @unittest.skipUnless(os.name == "posix", "macOS parent directory picker")
    def test_hidden_node_depth_limit_and_multiple_backups(self):
        before = self.contents()
        selected = self.root / "项目"
        nested = selected / "repo" / ".private" / "node"
        nested.parent.mkdir(parents=True)
        self.home.rename(nested)
        with self.assertRaisesRegex(SetupError, "未找到"):
            locate_node(self.root)
        self.assertEqual(locate_node(selected).pin, self.invite["pin"])
        self.assertEqual(locate_node(nested).home, nested)
        self.assertEqual({p.name: p.read_bytes() for p in nested.iterdir() if p.is_file()}, before)
        shutil.copytree(nested, selected / ".backup")
        with patch("desktop.recovery.preview_node", side_effect=AssertionError):
            with self.assertRaisesRegex(SetupError, "多个"):
                locate_node(selected)
        self.local.assert_not_called()

    @unittest.skipUnless(os.name == "posix", "macOS parent directory picker")
    def test_picker_never_uses_link_or_backup_of_damaged_node(self):
        selected = self.root / "项目"
        selected.mkdir()
        link = selected / ".node"
        link.symlink_to(self.home, target_is_directory=True)
        with self.assertRaises(SetupError):
            locate_node(link)
        with self.assertRaisesRegex(SetupError, "未找到"):
            locate_node(selected)
        shutil.copytree(self.home, selected / "backup")
        (selected / "workspace.sqlite").touch()
        with self.assertRaisesRegex(SetupError, "缺少"):
            locate_node(selected)
        self.local.assert_not_called()

    @unittest.skipUnless(os.name == "posix", "macOS parent directory picker")
    def test_picker_checks_identity_again_after_scan(self):
        def replace(path):
            path.rename(self.root / "old")
            shutil.copytree(self.root / "old", path)
            return preview_node(path)

        with patch("desktop.recovery.preview_node", side_effect=replace):
            with self.assertRaisesRegex(SetupError, "变化"):
                locate_node(self.root)
        self.local.assert_not_called()

    def test_shortcut_has_no_credentials_and_refreshes_current_permissions(self):
        folder = self.root / "local"
        shortcut = RecentNode(folder)
        self.assertIsNone(shortcut.load())
        self.assertFalse(folder.exists())
        original = preview_node(self.home)
        saved = shortcut.save(original, None)
        raw = shortcut.file.read_text(encoding="utf8")
        self.assertEqual(set(json.loads(raw)), {"identity", "location"})
        for private in [self.phone["token"], self.phone["id"], self.invite["code"],
                        original.pin, self.settings.name, self.settings.address, "upload"]:
            self.assertNotIn(private, raw)
        if os.name == "posix":
            self.assertFalse(shortcut.file.stat().st_mode & 0o077)
        self.store.set_grants(self.phone["id"], {"files"})
        self.store.invite(self.settings, ["sessions"])
        live = RecentNode(folder).open(saved)
        self.assertEqual(live.grants, {"files"})
        self.assertEqual(len(live.invites), 1)
        self.local.assert_not_called()
        self.node.start(original=live)
        self.assertEqual(self.node.pin, original.pin)
        self.assertEqual(self.node.store.clients()[0]["id"], self.phone["id"])
        shortcut.forget(saved)
        self.assertIsNone(shortcut.load())
        self.assertTrue(self.node.serving)

    def test_missing_original_and_restored_copy_require_explicit_selection(self):
        shortcut = RecentNode(self.root / "local")
        saved = shortcut.save(preview_node(self.home), None)
        moved = self.home.rename(self.root / "moved")
        with self.assertRaises(SetupError):
            shortcut.open(saved)
        self.assertFalse(self.home.exists())
        shutil.copytree(moved, self.home)
        self.assertEqual(preview_node(self.home).pin, self.invite["pin"])
        with self.assertRaisesRegex(SetupError, "已变化"):
            shortcut.open(saved)
        self.local.assert_not_called()
        with patch("desktop.recent.preview_node", side_effect=AssertionError):
            shortcut.forget(saved)
        self.assertTrue(moved.is_dir() and self.home.is_dir())

    def test_shortcut_rejects_changes_of_identity_or_replacement_while_open(self):
        shortcut = RecentNode(self.root / "local")
        saved = shortcut.save(preview_node(self.home), None)
        self.settings.replace(self.home, port=17445 if self.settings.port != 17445 else 17446)
        with self.assertRaisesRegex(SetupError, "已变化"):
            shortcut.open(saved)
        current = preview_node(self.home)
        second = shortcut.save(current, saved)
        with self.assertRaises(SetupError):
            shortcut.forget(saved)
        with self.assertRaises(SetupError):
            shortcut.save(current, saved)
        with self.assertRaises(SetupError):
            shortcut.open(saved)
        self.assertEqual(shortcut.load(), second)
        self.local.assert_not_called()

    def test_invalid_shortcuts_never_redirect_reads_or_writes(self):
        shortcut = RecentNode(self.root / "local")
        node = preview_node(self.home)
        record = shortcut.save(node, None)
        with patch("desktop.recent.preview_node", side_effect=AssertionError):
            for contents in [b"broken", b" " * 65537, json.dumps(
                {"location": "../relative", "identity": record.identity}
            ).encode()]:
                shortcut.file.write_bytes(contents)
                with self.assertRaises(SetupError):
                    shortcut.open(record)
                with self.assertRaises(SetupError):
                    shortcut.save(node, record)
                self.assertEqual(shortcut.file.read_bytes(), contents)
            if os.name == "posix":
                shortcut.file.unlink()
                shortcut.file.symlink_to(self.home / "config.json")
                before = self.contents()
                with self.assertRaises(SetupError):
                    shortcut.forget(record)
                with self.assertRaises(SetupError):
                    shortcut.save(node, record)
                self.assertEqual(self.contents(), before)
        self.assertEqual(list(shortcut.root.iterdir()), [shortcut.file])

    def test_busy_shortcut_is_not_changed_by_a_second_window(self):
        shortcut = RecentNode(self.root / "local")
        profile = preview_node(self.home)
        saved = shortcut.save(profile, None)
        other = RecentNode(shortcut.root)
        with shortcut._edit(saved):
            with self.assertRaises(SetupError):
                other.forget(saved)
            with self.assertRaises(SetupError):
                other.save(profile, saved)
        self.assertEqual(other.load(), saved)
        other.forget(saved)
        self.assertIsNone(shortcut.load())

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
