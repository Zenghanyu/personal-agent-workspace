"""Offscreen UI tests with disposable TLS identities, never a real Tailscale address."""

import io
import json
import os
import ssl
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx
import zxingcpp
from PIL import Image
from PySide6.QtCore import QBuffer, QIODevice
from PySide6.QtWidgets import QApplication

from desktop.__main__ import Window
from desktop.node import DesktopNode, SetupError
from desktop.test_node import ephemeral_settings


class WindowTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        os.environ["QT_QPA_PLATFORM"] = "offscreen"
        cls.app = QApplication.instance() or QApplication(["Workspace"])
        cls.app.setQuitOnLastWindowClosed(False)

    def setUp(self):
        home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve() / "test"
        self.enterContext(patch("desktop.node.local_address", return_value="127.0.0.1"))
        self.enterContext(patch("desktop.node.new_settings", ephemeral_settings))
        self.node = DesktopNode(home)
        self.win = Window(self.node)
        self.addCleanup(self.win.close)
        self.win.show()
        self.win.name.setText("工作电脑")
        self.app.processEvents()

    def settle(self, page):
        deadline = time.monotonic() + 12
        while self.win.job:
            self.app.processEvents()
            if time.monotonic() > deadline:
                self.fail("GUI operation timed out")
            time.sleep(0.02)
        self.app.processEvents()
        self.assertEqual(self.win.pages.currentIndex(), page, self.win.notice.text())

    def scan(self):
        self.win.make.click()
        self.settle(2)
        # Decode the actual displayed widget. Keep all QR data in memory.
        buffer = QBuffer()
        buffer.open(QIODevice.OpenModeFlag.WriteOnly)
        self.assertTrue(self.win.qr.grab().save(buffer, "PNG"))
        with Image.open(io.BytesIO(buffer.data().data())) as picture:
            decoded = zxingcpp.read_barcode(picture.convert("RGB"))
        self.assertIsNotNone(decoded)
        return json.loads(decoded.bytes)

    def test_scan_pair_and_revoke_from_ui(self):
        self.assertFalse(self.win.shell.isChecked() or self.win.screen.isChecked())
        self.win.connect_button.click()
        self.settle(1)
        self.assertFalse(any(option.isChecked() for option in self.win.options.values()))
        self.assertFalse(self.win.options["upload"].isEnabled())
        self.win.options["files"].click()
        self.win.options["upload"].click()
        invite = self.scan()
        self.assertEqual(invite["grants"], ["files", "upload"])
        self.assertEqual(invite["name"], "工作电脑")
        self.assertEqual(invite["pin"], self.node.pin)
        self.assertEqual(
            self.win.fingerprint.text(), "指纹  " + self.node.pin[:12] + "…" + self.node.pin[-12:]
        )
        tls = ssl.create_default_context(cafile=str(self.node.home / "identity.pem"))
        with httpx.Client(base_url=invite["endpoint"], verify=tls, trust_env=False) as client:
            body = dict(code=invite["code"], name="QA Phone")
            reply = client.post("/api/pair", json=body)
            self.assertEqual(reply.status_code, 200)
            auth = {"authorization": "Bearer " + reply.json()["token"]}
            self.assertEqual(client.get("/api/status", headers=auth).status_code, 200)
            self.win.tick()
            self.settle(3)
            self.assertTrue(self.win.qr.pixmap().isNull())
            self.assertEqual(self.win.phones.count(), 1)
            self.assertIn("QA Phone", self.win.phones.currentItem().text())
            self.win.edit.click()
            self.settle(1)
            self.assertTrue(self.win.options["upload"].isChecked())
            self.win.options["upload"].click()
            with patch.object(self.win, "confirm", return_value=False):
                self.win.make.click()
            self.assertEqual(
                client.get("/api/status", headers=auth).json()["grants"], ["files", "upload"]
            )
            with patch.object(self.win, "confirm", return_value=True):
                self.win.make.click()
            self.settle(3)
            self.assertEqual(client.get("/api/status", headers=auth).json()["grants"], ["files"])
            with patch.object(self.win, "confirm", return_value=False):
                self.win.revoke.click()
            self.assertEqual(client.get("/api/status", headers=auth).status_code, 200)
            with patch.object(self.win, "confirm", return_value=True):
                self.win.revoke.click()
            self.settle(3)
            self.assertEqual(self.win.phones.count(), 0)
            self.assertEqual(client.get("/api/status", headers=auth).status_code, 401)

    def test_cancel_expire_close_and_disabled_privileges(self):
        self.win.connect_button.click()
        self.settle(1)
        self.assertTrue(self.win.options["terminal"].isHidden())
        self.assertTrue(self.win.options["screen"].isHidden())
        self.win.options["files"].click()
        self.win.options["upload"].click()
        self.win.options["files"].click()
        self.assertFalse(self.win.options["upload"].isChecked())
        invite = self.scan()
        self.assertEqual(invite["grants"], [])
        self.win.cancel.click()
        self.settle(1)
        store = self.node.store
        self.assertIsNone(store.enroll(invite["code"], "QA"))
        expired = self.scan()
        with store.db() as db:
            db.execute("UPDATE invites SET expires=1")
        self.win.tick()
        self.settle(1)
        self.assertIn("过期", self.win.notice.text())
        self.assertIsNone(store.enroll(expired["code"], "QA"))
        code = self.scan()["code"]
        self.win.close()
        self.assertIsNone(store.enroll(code, "QA"))

    def test_declining_sensitive_permissions_does_not_issue_code(self):
        self.win.connect_button.click()
        self.settle(1)
        for key in ("screen", "terminal", "replies"):
            option = self.win.options[key]
            option.setChecked(True)
            with patch.object(self.win, "confirm", return_value=False) as dialog:
                self.win.make.click()
                dialog.assert_called_once()
            option.setChecked(False)
            self.assertEqual(self.node.remaining(), 0)
            self.assertIsNone(self.win.job)
            self.assertEqual(self.win.pages.currentIndex(), 1)

    def test_project_reply_permission_requires_discovery_and_confirmation(self):
        self.win.project = self.node.home.parent
        self.win.connect_button.click()
        self.settle(1)
        sessions = self.win.options["sessions"]
        replies = self.win.options["replies"]
        self.assertTrue(replies.isVisible())
        self.assertFalse(replies.isEnabled())
        sessions.click()
        replies.click()
        with patch.object(self.win, "confirm", return_value=False) as dialog:
            self.win.make.click()
            dialog.assert_called_once()
        self.assertEqual(self.node.remaining(), 0)
        sessions.click()
        self.assertFalse(replies.isChecked() or replies.isEnabled())
        sessions.click()
        replies.click()
        with patch.object(self.win, "confirm", return_value=True):
            self.assertEqual(self.scan()["grants"], ["replies", "sessions"])

    def test_startup_failure_allows_retry(self):
        with patch("desktop.node.local_address", side_effect=SetupError("offline")):
            self.win.connect_button.click()
            self.settle(0)
        self.assertEqual(self.win.notice.text(), "offline")
        self.assertFalse(self.node.home.exists())
        self.win.connect_button.click()
        self.settle(1)
        self.assertFalse(self.win.notice.text())
