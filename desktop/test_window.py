"""Offscreen UI tests with disposable TLS identities, never a real Tailscale address."""

import io
import json
import os
import shutil
import sqlite3
import ssl
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

import httpx
import zxingcpp
from PIL import Image
from PySide6.QtCore import QBuffer, QIODevice, QTimer
from PySide6.QtWidgets import QApplication, QMessageBox

from desktop.__main__ import Window
from desktop.bundle_check import sample_session
from desktop.node import DesktopNode, SetupError
from desktop.peer_dialog import PeerDialog
from desktop.test_node import ephemeral_settings
from device import interactive
from device.cache_peers import CachePeer
from device.config import Settings
from device.identity import certificate
from device.test_task_files import SCRIPT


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

    def idle_button(self):
        idle = self.win.idle
        idle.available = True
        self.enterContext(patch("desktop.awake.supported", return_value=True))
        mac = SimpleNamespace(platform="darwin")
        self.enterContext(patch("desktop.awake.sys", mac))
        self.enterContext(patch("desktop.awake_menu.sys", mac))
        child = self.enterContext(patch("desktop.awake._MacRequest"))
        self.assertTrue(idle.isHidden())
        self.win.connect_button.click()
        self.settle(1)
        self.assertTrue(idle.isVisible())
        child.assert_not_called()
        return idle, child

    def test_countdown_minimize_expire_manual_end_and_exit(self):
        idle, child = self.idle_button()
        idle.choices[8].trigger()
        child.assert_called_once_with(28800)
        self.assertTrue(idle.end.isVisible())
        idle.timer.expires -= 90
        self.win.tick()
        self.app.processEvents()
        self.assertIn("7 小时 59 分钟", idle.text())
        self.assertGreaterEqual(idle.width(), idle.sizeHint().width())
        self.win.showMinimized()
        self.win.tick()
        child.return_value.stop.assert_not_called()
        idle.timer.expires -= 28800
        self.win.tick()
        self.assertTrue(idle.choices[4].isVisible())
        self.assertEqual(idle.text(), "防止休眠")
        child.return_value.stop.assert_called_once()
        self.win.showNormal()
        self.win.paired.click()
        self.settle(3)
        idle.choices[4].trigger()
        idle.end.trigger()
        self.assertEqual(child.return_value.stop.call_count, 2)
        self.assertTrue(self.node.serving)
        idle.choices[1].trigger()
        self.win.close()
        self.assertEqual(child.return_value.stop.call_count, 3)
        self.assertFalse(self.node.serving)

    def test_display_sleep_only_on_confirmation_while_valid_and_no_pairing_code(self):
        idle, child = self.idle_button()
        with patch("desktop.awake.displaysleep") as display, patch.object(
            self.win, "confirm", return_value=False
        ) as confirm:
            idle.sleep()
            confirm.assert_not_called()
            idle.choices[8].trigger()
            idle.sleep_display.trigger()
            confirm.assert_called_once()
            display.assert_not_called()
            confirm.return_value = True
            self.scan()
            self.assertFalse(idle.sleep_display.isEnabled())
            idle.sleep()
            display.assert_not_called()
            self.win.cancel.click()
            self.settle(1)
            idle.sleep_display.trigger()
            display.assert_called_once()
            display.side_effect = OSError("pmset failure")
            idle.sleep_display.trigger()
            self.assertIn("未能关闭显示器", self.win.notice.text())
            child.return_value.stop.assert_not_called()
            confirm.side_effect = lambda *_: (idle.stop() or True)
            idle.sleep_display.trigger()
            self.assertEqual(display.call_count, 2)
            child.return_value.stop.assert_called_once()

    def test_failed_request_and_listener_loss_clear_idle_indicator(self):
        idle, child = self.idle_button()
        child.side_effect = OSError("unavailable")
        idle.choices[1].trigger()
        self.assertIn("未能开启", self.win.notice.text())
        self.assertIsNone(idle.timer.request)
        child.side_effect = None
        idle.choices[1].trigger()
        self.assertEqual(self.win.notice.text(), "")
        self.node.server.should_exit = True
        self.node.thread.join(5)
        self.win.tick()
        self.assertTrue(idle.isHidden())
        self.assertEqual(self.win.badge.text(), "服务已停止")
        child.return_value.stop.assert_called_once()
        idle.start(8)
        self.assertIsNone(idle.timer.request)

    def test_external_listener_never_offers_idle_prevention(self):
        other = DesktopNode(self.node.home)
        self.addCleanup(other.close)
        other.start(name="Existing", role="primary")
        self.win.close()
        win = Window(DesktopNode(other.home))
        self.win = win
        self.addCleanup(win.close)
        win.idle.available = True
        win.show()
        win.connect_button.click()
        self.settle(1)
        self.assertFalse(win.node.owned)
        self.assertTrue(win.idle.isHidden())
        with patch.object(win.idle.timer, "start") as start:
            win.idle.start(1)
            start.assert_not_called()
        win.close()
        self.assertTrue(other.serving)

    def test_peer_dialog_local_preview_before_save_and_removal(self):
        self.win.connect_button.click()
        self.settle(1)
        phone = self.node.store.enroll(self.node.invite({"files"})["code"], "Phone")
        self.win.paired.click()
        self.settle(3)
        self.assertTrue(self.win.manage_links.isVisible())
        home = self.node.home.parent / "server"
        target = Settings(role="host", directory=home / "drop", port=17472)
        target.initialize(home)
        certificate(home, target)
        peer = CachePeer.describe(home, target)
        dialog = PeerDialog(self.win, self.win.clients[0])
        self.addCleanup(dialog.close)
        dialog.show()
        self.app.processEvents()
        dialog.purpose.setCurrentIndex(1)
        self.assertFalse(dialog.start.isEnabled())
        dialog.purpose.setCurrentIndex(0)
        tls = ssl.create_default_context(cafile=str(self.node.home / "identity.pem"))
        with httpx.Client(
            base_url=self.node.settings.endpoint, verify=tls,
            headers={"Authorization": "Bearer " + phone["token"]}, trust_env=False
        ) as client:
            for approve in (False, True):
                dialog.start.click()
                self.assertFalse(dialog.purpose.isEnabled())
                item = client.get("/api/peer-setup").raise_for_status().json()
                body = {"nonce": item["nonce"], "purpose": "cache", "peer": peer.model_dump()}
                client.post("/api/peer-setup", json=body).raise_for_status()
                dialog.tick()
                self.assertIn(peer.pin[-12:], dialog.details.text())
                self.assertEqual(self.node.links.entries("cache"), [])
                with patch.object(self.win, "confirm", return_value=approve):
                    dialog.accept_peer.click()
                self.assertEqual(bool(self.node.links.entries("cache")), approve)
                self.assertTrue(dialog.start.isVisible())
            dialog.servers.setCurrentRow(0)
            with patch.object(self.win, "confirm", return_value=True):
                dialog.remove.click()
            self.assertFalse(self.node.links.entries("cache"))
            dialog.start.click()
            with patch.object(self.node.links, "db", side_effect=sqlite3.OperationalError):
                dialog.tick()
                self.assertFalse(dialog.start.isEnabled())
                self.assertIsNone(self.node.links.review)
                self.assertFalse(dialog.timer.isActive())
            dialog.refresh()
            dialog.start.click()
            dialog.close()
            self.assertEqual(client.get("/api/peer-setup").status_code, 404)

    def test_picker_hint_always_waits_for_selection(self):
        with patch("desktop.__main__.QFileDialog.getExistingDirectory", return_value="") as choose, patch(
            "desktop.__main__.locate_node", side_effect=AssertionError
        ) as read:
            self.win.pick_original(initial=str(self.node.home))
            self.assertEqual(choose.call_args.args[2], str(self.node.home))
            read.assert_not_called()
            self.assertFalse(self.node.home.exists())
            self.assertIsNone(self.win.job)

    def test_open_original_node_cancel_check_permissions_and_reconnect(self):
        original = DesktopNode(self.node.home.parent / "原数据目录")
        self.addCleanup(original.close)
        original.start(name="Studio", role="primary")
        invite = original.invite({"files"})
        phone = original.store.enroll(invite["code"], "Existing iPhone")
        original.close()
        choose = "desktop.__main__.QFileDialog.getExistingDirectory"
        selected = original.home.parent if os.name == "posix" else original.home
        with patch(choose, return_value=str(selected)), patch.object(
            self.win, "confirm", return_value=False
        ) as confirm:
            self.win.restore_button.click()
            self.settle(0)
            details = confirm.call_args.args[1]
            for expected in ["Studio", "主设备", invite["pin"][:12], "1 台手机", "浏览与下载"]:
                self.assertIn(expected, details)
            self.assertNotIn(phone["token"], details)
            self.assertFalse(self.node.home.exists())
            self.assertIs(self.win.node, self.node)
        with patch(choose, return_value=str(original.home)), patch.object(
            self.win, "confirm", return_value=True
        ):
            self.win.restore_button.click()
            self.settle(3)
        self.assertEqual(self.win.node.pin, invite["pin"])
        self.assertEqual(self.win.phones.count(), 1)
        self.assertIn(phone["id"][-6:], self.win.phones.currentItem().text())
        self.assertEqual(self.win.client_details.text(), "浏览与下载")
        self.assertFalse(self.node.home.exists())
        self.assertFalse(self.win.recent.root.exists())

    def test_opt_in_shortcut_requires_confirmation_after_reopening(self):
        original = DesktopNode(self.node.home.parent / "原节点")
        self.addCleanup(original.close)
        original.start(name="Studio", role="primary")
        invite = original.invite({"files", "upload"})
        store = original.store
        phone = store.enroll(invite["code"], "iPhone")
        original.close()
        choose = "desktop.__main__.QFileDialog.getExistingDirectory"

        seen = []
        dialog_exec = QMessageBox.exec

        def remember(box):
            def accept():
                checkbox = box.checkBox()
                if checkbox is not None:
                    seen.append(checkbox.isChecked())
                    checkbox.click()
                next(b for b in box.buttons() if box.buttonRole(b) == QMessageBox.ButtonRole.AcceptRole).click()
            QTimer.singleShot(0, accept)
            return dialog_exec(box)

        with patch(choose, return_value=str(original.home)), patch.object(QMessageBox, "exec", remember):
            self.win.restore_button.click()
            self.settle(3)
        self.assertEqual(seen, [False])
        saved = self.win.recent.load()
        self.assertIsNotNone(saved)
        self.win.close()
        store.set_grants(phone["id"], {"files"})
        with patch("desktop.recent.preview_node", side_effect=AssertionError) as read:
            self.win = Window(self.node)
            self.addCleanup(self.win.close)
            self.win.show()
            self.settle(4)
            self.win.alternate.click()
            self.settle(0)
            self.win.return_recent.click()
            self.settle(4)
            read.assert_not_called()
        self.assertFalse(self.win.node.serving)
        with patch.object(self.win, "confirm", return_value=False) as confirm:
            self.win.reconnect.click()
            self.settle(4)
            details = confirm.call_args.args[1]
            self.assertIn(phone["id"][-6:], details)
            self.assertNotIn("上传文件", details)
            self.assertFalse(self.win.node.serving)
        with patch.object(self.win, "confirm", return_value=True):
            self.win.reconnect.click()
            self.settle(3)
        self.assertEqual(self.win.node.pin, invite["pin"])
        self.assertEqual(self.win.client_details.text(), "浏览与下载")
        self.assertEqual(self.win.recent.load(), saved)
        self.win.close()
        self.win = Window(self.node)
        self.addCleanup(self.win.close)
        self.win.show()
        with patch.object(self.win, "confirm", return_value=True), patch(
            "desktop.recent.preview_node", side_effect=AssertionError
        ) as read:
            self.win.forget_location.click()
            self.settle(0)
            read.assert_not_called()
        self.assertFalse(self.win.recent.file.exists())
        self.assertEqual(store.clients()[0]["id"], phone["id"])
        self.assertFalse(self.node.home.exists())

    def test_multiple_phone_preview_and_failed_launch_do_not_save(self):
        original = DesktopNode(self.node.home.parent / "Primary")
        self.addCleanup(original.close)
        original.start(name="Test", role="primary")
        first = original.store.enroll(original.invite({"files"})["code"], "One")
        second = original.store.enroll(original.invite(set())["code"], "Two")
        original.close()
        captured = []

        def accept(title, details, *, checkbox, breakdown):
            captured.append(breakdown)
            checkbox.setChecked(True)
            return True

        with (
            patch("desktop.__main__.QFileDialog.getExistingDirectory", return_value=str(original.home)),
            patch.object(self.win, "confirm", accept),
            patch("desktop.node.local_address", side_effect=SetupError("离线")),
        ):
            self.win.restore_button.click()
            self.settle(0)
        self.assertIn("离线", self.win.notice.text())
        self.assertEqual(set(captured[0].splitlines()), {
            f"手机  {first['id'][-6:]}    浏览与下载", f"手机  {second['id'][-6:]}    仅设备状态"
        })
        self.assertFalse(self.win.recent.root.exists())
        self.assertFalse(self.win.node.serving)

    def test_failed_original_selection_never_initializes_that_folder(self):
        empty = self.node.home.parent / "empty"
        empty.mkdir(mode=0o700)
        with patch("desktop.__main__.QFileDialog.getExistingDirectory", return_value=str(empty)):
            self.win.restore_button.click()
            self.settle(0)
        self.assertIn("原配置", self.win.notice.text())
        self.assertFalse(any(empty.iterdir()))
        self.win.connect_button.click()
        self.settle(1)
        self.assertEqual(self.win.node.home, self.node.home)
        self.assertFalse(any(empty.iterdir()))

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

    def test_add_project_after_pairing_requires_independent_consent_and_preserves_phone(self):
        project, roots = sample_session(self.node.home.parent)
        self.enterContext(patch("device.catalog.roots", return_value=roots))
        choose = self.enterContext(patch("desktop.__main__.QFileDialog.getExistingDirectory"))
        self.win.connect_button.click()
        self.settle(1)
        self.assertTrue(self.win.add_folder.isVisible())
        self.win.options["files"].click()
        invite = self.scan()
        tls = ssl.create_default_context(cafile=str(self.node.home / "identity.pem"))
        with httpx.Client(base_url=invite["endpoint"], verify=tls, trust_env=False) as client:
            phone = client.post("/api/pair", json=dict(code=invite["code"], name="existing")).json()
            client.headers["Authorization"] = "Bearer " + phone["token"]
            self.win.tick()
            self.settle(3)
            self.win.edit.click()
            self.settle(1)
            self.win.options["upload"].click()
            choose.return_value = ""
            with patch.object(self.win, "confirm", return_value=False) as dialog:
                self.win.add_folder.click()
                dialog.assert_not_called()
                choose.return_value = str(project)
                self.win.add_folder.click()
                self.assertIn(str(project), dialog.call_args.args[1])
                self.assertIn("终端", dialog.call_args.args[1])
            self.assertFalse(self.node.settings.projects)
            with patch.object(self.win, "confirm", return_value=True):
                self.win.add_folder.click()
                self.settle(1)
            self.assertFalse(self.win.add_folder.isVisible())
            self.assertEqual(self.win.editing["id"], phone["id"])
            self.assertTrue(self.win.options["files"].isChecked())
            self.assertTrue(self.win.options["upload"].isChecked())
            sessions = self.win.options["sessions"]
            self.assertTrue(sessions.isVisible())
            self.assertFalse(sessions.isChecked())
            self.assertIn("Example", self.win.notes["sessions"].text())
            status = client.get("/api/status").raise_for_status().json()
            self.assertEqual(status["projects"], [])
            self.assertEqual(status["grants"], ["files"])
            self.assertEqual(client.get("/api/sessions").status_code, 403)
            self.win.options["upload"].click()
            sessions.click()
            with patch.object(self.win, "confirm", return_value=True):
                self.win.make.click()
            self.settle(3)
            self.assertEqual(client.get("/api/status").json()["projects"], ["Example"])
            (session,) = client.get("/api/sessions").json()["sessions"]
            self.assertFalse(session["resumable"])
            self.win.edit.click()
            self.settle(1)
            sessions.click()
            with patch.object(self.win, "confirm", return_value=True):
                self.win.make.click()
            self.settle(3)
            status = client.get("/api/status").raise_for_status().json()
            self.assertEqual(status["projects"], [])
            self.assertEqual(status["grants"], ["files"])
            self.assertEqual(client.get("/api/files").status_code, 200)
            self.assertEqual(client.get("/api/sessions").status_code, 403)
            self.assertEqual(self.node.pin, invite["pin"])

    def test_second_project_previews_real_phones_and_refreshes_live_catalog(self):
        root = self.node.home.parent
        self.win.project, roots = sample_session(root)
        second, _ = sample_session(root, "Other", "qa-second")
        self.enterContext(patch("device.catalog.roots", return_value=roots))
        self.enterContext(patch.object(self.node, "resume_status", return_value=(True, "OMP")))
        self.enterContext(patch("desktop.__main__.QFileDialog.getExistingDirectory", return_value=str(second)))
        label = self.enterContext(patch("desktop.__main__.QInputDialog.getText", return_value=("Mobile", True)))
        self.win.connect_button.click()
        self.settle(1)
        self.assertTrue(self.win.more_projects.isVisible())
        self.win.options["sessions"].click()
        invite = self.scan()
        tls = ssl.create_default_context(cafile=str(self.node.home / "identity.pem"))
        with httpx.Client(base_url=invite["endpoint"], verify=tls, trust_env=False) as client:
            phone = client.post("/api/pair", json=dict(code=invite["code"], name="existing")).json()
            client.headers["Authorization"] = "Bearer " + phone["token"]
            self.win.tick()
            self.settle(3)
            self.win.edit.click()
            self.settle(1)
            self.win.options["replies"].click()
            read = self.node.store.enroll(self.node.invite({"sessions"})["code"], "two")
            files = self.node.store.enroll(self.node.invite({"files"})["code"], "three")
            self.assertEqual(len(client.get("/api/sessions").json()["sessions"]), 1)
            with patch.object(self.win, "confirm", return_value=False) as dialog:
                self.win.more_projects.click()
                self.settle(1)
                label.assert_called_once()
                self.assertIn("Mobile", dialog.call_args.args[0])
                details = dialog.call_args.args[1]
                for text in (str(second), phone["id"][-6:], read["id"][-6:], "发现项目会话"):
                    self.assertIn(text, details)
                self.assertNotIn(files["id"][-6:], details)
                self.assertEqual(client.get("/api/status").json()["projects"], ["Example"])
            with patch.object(self.win, "confirm", return_value=True):
                self.win.more_projects.click()
                self.settle(1)
            self.assertIn("2", self.win.project_list.text())
            self.assertTrue(self.win.options["replies"].isChecked())
            self.assertEqual(self.win.editing["id"], phone["id"])
            self.assertEqual(client.get("/api/status").json()["grants"], ["sessions"])
            rows = client.get("/api/sessions").json()["sessions"]
            self.assertEqual({row["project"] for row in rows}, {"Example", "Mobile"})
            self.win.options["resume"].click()
            with patch.object(self.win, "confirm", return_value=False) as dialog:
                self.win.make.click()
                for text in ("全部 2 个", str(second), str(self.win.project), "模型额度"):
                    self.assertIn(text, dialog.call_args.args[1])
            self.assertFalse(self.node.settings.resume)

    def test_missing_second_project_does_not_trap_a_phone_with_resume_access(self):
        root = self.node.home.parent
        self.win.project, roots = sample_session(root)
        self.enterContext(patch("device.catalog.roots", return_value=roots))
        self.enterContext(patch("desktop.node.shutil.which", return_value="ruby"))
        self.enterContext(patch("desktop.node.agent_command", return_value="fixture"))
        self.enterContext(patch("desktop.node.check_planner"))
        self.win.connect_button.click()
        self.settle(1)
        second = root / "Other"
        second.mkdir()
        self.node.add_reviewed_project(self.node.preview_project(second, "Other"))
        invite = self.node.invite({"sessions", "resume", "files"})
        phone = self.node.store.enroll(invite["code"], "existing")
        self.node.remaining()
        second.rename(root / "Moved")
        self.assertNotIn("resume", self.node.available())
        with self.assertRaises(SetupError):
            self.node.invite({"sessions", "resume"})
        self.win.show_clients()
        self.settle(3)
        self.win.edit.click()
        self.settle(1)
        option = self.win.options["resume"]
        self.assertTrue(option.isVisible() and option.isChecked() and option.isEnabled())
        self.assertIn("收回", self.win.notes["resume"].text())
        option.click()
        with patch.object(self.win, "confirm", return_value=True):
            self.win.make.click()
            self.settle(3)
        current = self.node.store.authenticate("Bearer " + phone["token"])
        self.assertEqual(current["grants"], ["files", "sessions"])
        self.win.edit.click()
        self.settle(1)
        self.assertFalse(option.isVisible())
        record = self.win.editing
        with self.assertRaises(SetupError):
            self.node.change_permissions(record, self.win.fields | {"resume"}, {"sessions", "resume"})
        self.win.options["sessions"].click()
        with patch.object(self.win, "confirm", return_value=True):
            self.win.make.click()
            self.settle(3)
        (saved,) = self.node.store.clients()
        self.assertEqual(saved["id"], phone["id"])
        self.assertEqual(saved["grants"], ["files"])

    def test_resume_needs_discovery_and_clear_project_confirmation(self):
        self.win.project, roots = sample_session(self.node.home.parent)
        self.enterContext(patch("device.catalog.roots", return_value=roots))
        self.enterContext(patch.object(self.node, "resume_status", return_value=(True, "OMP")))
        self.win.connect_button.click()
        self.settle(1)
        sessions = self.win.options["sessions"]
        resume = self.win.options["resume"]
        self.assertFalse(resume.isEnabled() or resume.isChecked())
        sessions.click()
        resume.click()
        with patch.object(self.win, "confirm", return_value=False) as dialog:
            self.win.make.click()
        warning = dialog.call_args.args[1]
        for text in (str(self.win.project), "模型额度", "执行命令", "其他手机"):
            self.assertIn(text, warning)
        self.assertFalse(self.node.settings.resume or self.node.remaining())
        sessions.click()
        self.assertFalse(resume.isEnabled() or resume.isChecked())

    @unittest.skipUnless(shutil.which("ruby"), "Ruby required to exercise the real planner")
    def test_scan_and_resume_approved_session_then_withdraw_access(self):
        self.win.project, roots = sample_session(self.node.home.parent)
        self.enterContext(patch("device.catalog.roots", return_value=roots))
        self.enterContext(patch.dict("device.sessions.COMMANDS", {"OMP": sys.executable}))
        adapter = self.enterContext(
            patch("device.interactive.adapter", return_value=(interactive.omp, ["-u", "-c", SCRIPT]))
        )
        self.win.connect_button.click()
        self.settle(1)
        self.win.options["sessions"].click()
        self.win.options["resume"].click()
        with patch.object(self.win, "confirm", return_value=True):
            invite = self.scan()
        self.assertEqual(invite["grants"], ["resume", "sessions"])
        tls = ssl.create_default_context(cafile=str(self.node.home / "identity.pem"))
        with httpx.Client(base_url=invite["endpoint"], verify=tls, trust_env=False) as client:
            body = dict(code=invite["code"], name="Test Phone")
            phone = client.post("/api/pair", json=body).raise_for_status().json()
            client.headers["Authorization"] = "Bearer " + phone["token"]
            self.win.tick()
            self.settle(3)
            (session,) = client.get("/api/sessions").json()["sessions"]
            self.assertTrue(session["resumable"])
            body = dict(
                id=str(uuid.uuid4()),
                thread=str(uuid.uuid4()),
                prompt="继续 OMP",
                mode="assisted",
                ref=session["ref"],
                project=session["project"],
            )
            task = client.post("/api/tasks", json=body).raise_for_status().json()
            self.assertEqual(task["state"], "waiting")
            adapter.assert_not_called()
            path = "/api/tasks/" + body["id"]
            client.post(path + "/approve", json={}).raise_for_status()
            deadline = time.monotonic() + 10
            while time.monotonic() < deadline:
                task = client.get(path).raise_for_status().json()
                if task["state"] in ("completed", "failed", "cancelled"):
                    break
                time.sleep(0.03)
            self.assertEqual(task["state"], "completed", task.get("error"))
            self.assertEqual(task["result"], "plain")
            self.win.edit.click()
            self.settle(1)
            self.win.options["resume"].click()
            with patch.object(self.win, "confirm", return_value=True):
                self.win.make.click()
            self.settle(3)
            (session,) = client.get("/api/sessions").json()["sessions"]
            self.assertFalse(session["resumable"])
            body["id"] = str(uuid.uuid4())
            self.assertIn(client.post("/api/tasks", json=body).status_code, (403, 409))
            adapter.assert_called_once()

    def test_project_reply_permission_requires_discovery_and_confirmation(self):
        self.win.project, roots = sample_session(self.node.home.parent)
        self.enterContext(patch("device.catalog.roots", return_value=roots))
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
