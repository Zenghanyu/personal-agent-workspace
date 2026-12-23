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


class ProjectGrantTests(unittest.TestCase):
    def setUp(self):
        base = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.project = base / "项目"
        self.project.mkdir()
        self.home = base / "node"
        self.enterContext(patch("desktop.node.local_address", return_value="127.0.0.1"))
        self.enterContext(patch("desktop.node.new_settings", ephemeral_settings))
        self.enterContext(patch("device.catalog.roots", return_value={}))
        self.enterContext(patch("desktop.node.agent_command", return_value="fixture"))
        self.enterContext(patch("desktop.node.shutil.which", return_value="ruby"))
        self.planner = self.enterContext(patch("desktop.node.check_planner"))
        self.node = DesktopNode(self.home)
        self.addCleanup(self.node.close)
        self.node.start(name="Project", role="secondary", project=self.project)
        self.grants = {"sessions", "resume"}
        self.store = self.node.store
        self.config = self.node.settings

    def test_existing_client_upgrade_persists_only_for_selected_phone(self):
        for name in ("one", "two"):
            self.store.enroll(self.node.invite({"sessions"})["code"], name)
        one = next(item for item in self.store.clients() if item["name"] == "one")
        self.node.change_permissions(one, self.node.available(), self.grants)
        self.planner.assert_called_once()
        self.assertTrue(self.config.resume)
        self.node.close()
        self.node.start()
        self.assertTrue(self.node.settings.resume)
        clients = {item["name"]: item for item in self.node.store.clients()}
        self.assertEqual(set(clients["one"]["grants"]), self.grants)
        self.assertEqual(clients["two"]["grants"], ["sessions"])
        with patch("desktop.node.shutil.which", return_value=None):
            self.node.change_permissions(clients["one"], self.node.available(), set())
        self.assertFalse(any("resume" in item["grants"] for item in self.store.clients()))

    def test_no_implicit_activation_of_dormant_invite_or_phone(self):
        dormant = self.store.invite(self.config, self.grants)
        with self.assertRaisesRegex(SetupError, "已有接续"):
            self.node.invite(self.grants)
        phone = self.store.enroll(dormant["code"], "other")
        with self.assertRaisesRegex(SetupError, "已有接续"):
            self.node.invite(self.grants)
        self.assertFalse(self.config.resume or Settings.load(self.home).resume)
        self.store.revoke(phone["id"])
        self.store.invite(self.config, self.grants, ttl=-1)
        self.assertEqual(set(self.node.invite(self.grants)["grants"]), self.grants)

    def test_stale_or_invalid_edits_leave_service_read_only(self):
        self.store.enroll(self.node.invite({"sessions"})["code"], "one")
        record = self.store.clients()[0]
        for invalid in [{"resume"}, self.grants | {"upload"}]:
            with self.assertRaises(SetupError):
                self.node.change_permissions(record, self.node.available(), invalid)
        self.planner.assert_not_called()
        self.store.set_grants(record["id"], {"files"})
        with self.assertRaises(SetupError):
            self.node.change_permissions(record, self.node.available(), self.grants)
        self.config.replace(self.home, projects={})
        with self.assertRaises(SetupError):
            self.node.change_permissions(self.store.clients()[0], self.node.available(), self.grants)
        self.assertFalse(self.config.resume or Settings.load(self.home).resume)

    def test_missing_tools_changed_directory_and_failed_planner_allow_read_only(self):
        with self.assertRaises(ValueError):
            self.store.invite(self.config, {"resume"})
        with self.assertRaises(SetupError):
            self.node.invite({"resume"})
        with (
            patch("desktop.node.shutil.which", return_value=None),
            self.assertRaisesRegex(SetupError, "Ruby"),
        ):
            self.node.invite(self.grants)
        with (
            patch("desktop.node.agent_command", return_value=None),
            self.assertRaisesRegex(SetupError, "codex"),
        ):
            self.node.invite(self.grants)
        self.planner.side_effect = SetupError("planner")
        with self.assertRaisesRegex(SetupError, "planner"):
            self.node.invite(self.grants)
        self.project.rmdir()
        with self.assertRaisesRegex(SetupError, "目录"):
            self.node.invite(self.grants)
        self.assertFalse(self.config.resume or Settings.load(self.home).resume)
        self.assertEqual(self.node.invite({"sessions"})["grants"], ["sessions"])

    def test_external_service_and_invalid_roots_never_offer_activation(self):
        other = DesktopNode(self.home)
        self.addCleanup(other.close)
        other.start()
        self.assertFalse(other.can_extend_projects())
        with self.assertRaises(SetupError):
            other.preview_project(self.project, "outside")
        self.assertNotIn("resume", other.available())
        with self.assertRaises(SetupError):
            other.invite(self.grants)
        self.config.projects["second"] = self.home.parent
        self.assertNotIn("resume", self.node.available())
        self.assertFalse(self.config.resume or Settings.load(self.home).resume)

    def test_additional_project_keeps_credentials_and_inactive_grants_after_restart(self):
        second = self.home.parent / "Another" / self.project.name
        second.mkdir(parents=True)
        clients = []
        for grants in ({"sessions", "review"}, self.grants, {"files"}, {"terminal"}):
            code = self.store.invite(self.config, grants)["code"]
            clients.append(self.store.enroll(code, "same name"))
        self.store.invite(self.config, {"files"})
        review = self.node.preview_project(second, "  Other  ")
        self.assertFalse(review.resume)
        self.assertEqual(review.name, "Other")
        wanted = {c["id"]: tuple(c["grants"]) for c in clients if "files" not in c["grants"]}
        self.assertEqual(dict(review.phones), wanted)
        self.assertEqual(Settings.load(self.home).projects, {"项目": self.project})
        self.node.add_reviewed_project(review)
        self.node.close()
        self.node.start()
        self.assertEqual(self.node.settings.projects, {"项目": self.project, "Other": second})
        self.assertFalse(self.node.settings.resume)
        for client in clients:
            current = self.node.store.authenticate("Bearer " + client["token"])
            self.assertEqual(current["grants"], client["grants"])
        with self.assertRaisesRegex(SetupError, "已有接续"):
            self.node.invite(self.grants)

    def test_additional_project_rechecks_invites_permissions_and_replacement(self):
        second = self.home.parent / "Second"
        second.mkdir()
        review = self.node.preview_project(second, "Second")
        invite = self.store.invite(self.config, {"sessions"})
        with self.assertRaisesRegex(SetupError, "配对码"):
            self.node.add_reviewed_project(review)
        with self.assertRaisesRegex(SetupError, "配对码"):
            self.node.preview_project(second, "Second")
        phone = self.store.enroll(invite["code"], "after review")
        with self.assertRaisesRegex(SetupError, "权限"):
            self.node.add_reviewed_project(review)
        review = self.node.preview_project(second, "Second")
        self.store.set_grants(phone["id"], {"sessions", "replies"})
        with self.assertRaisesRegex(SetupError, "权限"):
            self.node.add_reviewed_project(review)
        for folder in (self.project, second):
            review = self.node.preview_project(second, "Second")
            folder.rename(folder.with_suffix(".old"))
            folder.mkdir()
            with self.assertRaisesRegex(SetupError, "目录"):
                self.node.add_reviewed_project(review)
        self.assertEqual(Settings.load(self.home).projects, {"项目": self.project})
        self.assertEqual(self.config.projects, {"项目": self.project})

    def test_aliases_overlaps_and_stale_configuration_do_not_replace_projects(self):
        second = self.home.parent / "Second"
        second.mkdir()
        self.node.add_reviewed_project(self.node.preview_project(second, "My Project"))
        nested = second / "Nested"
        nested.mkdir()
        third = self.home.parent / "Third"
        third.mkdir()
        for folder in (second, nested, self.home, self.home.parent):
            with self.subTest(folder=folder), self.assertRaises(SetupError):
                self.node.preview_project(folder, "Duplicate")
        for name in ("", "MY project ", "Ｍｙ Project", "A\nB", "A/B", "a\\b", "X" * 256):
            with self.subTest(name=name), self.assertRaises(SetupError):
                self.node.preview_project(third, name)
        self.node.invite(self.grants)
        self.assertTrue(self.config.resume)
        self.node.cancel()
        review = self.node.preview_project(third, "Third")
        self.config.replace(self.home, name="changed")
        with self.assertRaises(SetupError):
            self.node.add_reviewed_project(review)
        self.assertEqual(Settings.load(self.home).name, "changed")
        self.assertNotIn("Third", self.config.projects)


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

    def test_first_project_requires_owner_and_unchanged_config(self):
        project = self.home.parent / "Project"
        project.mkdir()
        other = DesktopNode(self.home)
        self.addCleanup(other.close)
        other.start()
        self.assertFalse(other.can_add_project())
        with self.assertRaises(SetupError):
            other.add_project(project)
        for invalid in (self.home, self.home.parent, self.config.directory, self.home / "missing"):
            with self.assertRaises(SetupError):
                self.node.add_project(invalid)
        self.config.replace(self.home, name="Other")
        with self.assertRaises(SetupError):
            self.node.add_project(project)
        self.assertEqual(Settings.load(self.home).name, "Other")
        self.assertFalse(self.config.projects or Settings.load(self.home).projects)

    def test_first_project_cannot_activate_any_previous_project_grant(self):
        project = self.home.parent / "Example"
        project.mkdir()
        for grants in ({"review"}, {"sessions"}, {"sessions", "replies"}, {"sessions", "resume"}):
            data = self.store.invite(self.config, grants)
            with self.assertRaisesRegex(SetupError, "项目相关"):
                self.node.add_project(project)
            phone = self.store.enroll(data["code"], "older")
            with self.assertRaisesRegex(SetupError, "项目相关"):
                self.node.add_project(project)
            self.assertFalse(self.config.projects or Settings.load(self.home).projects)
            self.store.revoke(phone["id"])
        self.store.invite(self.config, {"sessions"}, ttl=-1)
        self.node.add_project(project)
        self.assertFalse(self.node.can_add_project())
        replacement = self.home.parent / "Other"
        replacement.mkdir()
        with self.assertRaises(SetupError):
            self.node.add_project(replacement)
        self.assertEqual(Settings.load(self.home).projects, {"Example": project})
        self.assertFalse(self.config.resume)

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
