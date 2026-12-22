import contextlib
import io
import os
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

from fastapi.testclient import TestClient

from device.access import capabilities
from device.api import create_app
from device.config import MonitorSettings, MonitorSource, Settings, ensure_private
from device.monitor import (
    MAX_LINES,
    configure,
    container_states,
    key,
    processes,
    service_states,
)


class MonitorTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.sources = {
            "Web": MonitorSource(kind="service", name="internal-api"),
            "Tasks": MonitorSource(kind="container", name="internal-queue"),
            "Report": MonitorSource(kind="log", name="events.log"),
        }
        self.settings = Settings(
            directory=self.home / "files", monitor=MonitorSettings(sources=self.sources)
        )
        self.app = create_app(self.home, self.settings)
        self.api = self.enterContext(TestClient(self.app))
        self.store = self.app.state.store
        self.client, self.auth = self.enroll(["monitor"])
        _, self.unauthorized = self.enroll(["terminal", "sessions"])
        self.logs = self.home / "monitor-logs"
        ensure_private(self.logs)
        self.log = self.logs / "events.log"
        self.log.write_text("ready\n")
        self.log.chmod(0o600)
        self.route = "/api/monitor/logs/" + key("Report", self.sources["Report"])

    def enroll(self, grants):
        invite = self.store.invite(self.settings, grants)
        registered = self.store.enroll(invite["code"], "isolated")
        return registered["id"], {"Authorization": "Bearer " + registered["token"]}

    def test_no_implicit_access(self):
        self.assertNotIn("monitor", capabilities(Settings()))
        for path in ["/api/monitor", self.route]:
            self.assertEqual(self.api.get(path).status_code, 401)
            self.assertEqual(self.api.get(path, headers=self.unauthorized).status_code, 403)
            self.assertEqual(self.api.post(path, headers=self.auth, json={}).status_code, 405)
        self.assertEqual(
            self.api.get("/api/monitor/logs/events.log", headers=self.auth).status_code, 404
        )
        self.assertEqual(
            self.api.get(
                "/api/monitor/logs/" + key("Web", self.sources["Web"]), headers=self.auth
            ).status_code,
            404,
        )
        self.app.state.settings.monitor = None
        self.assertEqual(self.api.get(self.route, headers=self.auth).status_code, 403)

    def test_status_filters_source_and_caches(self):
        with (
            patch(
                "device.monitor.processes", return_value=dict(total=0, cores=1, processes=[])
            ) as sample,
            patch("device.monitor.service_states", return_value={"internal-api": "failed"}),
            patch("device.monitor.container_states", return_value={"internal-queue": "running"}),
        ):
            view = self.api.get("/api/monitor", headers=self.auth)
            self.assertEqual(view.status_code, 200)
            self.assertEqual(view.headers["cache-control"], "no-store")
            self.assertEqual(self.api.get("/api/monitor", headers=self.auth).json(), view.json())
            sample.assert_called_once()
            self.assertEqual(
                [s["state"] for s in view.json()["sources"]], ["failed", "running", "unknown"]
            )
            for value in ("internal-", "events.log", "ready", str(self.home)):
                self.assertNotIn(value, view.text)

    def test_revocation_during_collection(self):
        def revoke():
            self.store.set_grants(self.client, set())
            return {"total": 0, "cores": 1, "processes": []}

        with (
            patch("device.monitor.processes", side_effect=revoke),
            patch("device.monitor.sources", return_value=[]),
        ):
            response = self.api.get("/api/monitor", headers=self.auth)
            self.assertEqual(response.status_code, 403)
            self.assertNotIn("processes", response.text)
        self.assertEqual(self.api.get(self.route, headers=self.auth).status_code, 403)

    def test_log_limits_no_secret_lines(self):
        self.log.write_text(
            "x\n" * 22000 + "Authorization: Bearer sample\nprivate KEY\n"
            "https://service.local/path\nAPI_KEY=testing\n" + "y" * 420 + "\n连接成功\n",
            encoding="utf-8",
        )
        response = self.api.get(self.route, headers=self.auth)
        self.assertEqual(response.status_code, 200)
        self.assertTrue(response.json()["truncated"])
        self.assertEqual(len(response.json()["lines"]), MAX_LINES)
        self.assertEqual(response.json()["lines"][-1], "连接成功")
        self.assertTrue(all(len(line) <= 320 for line in response.json()["lines"]))
        for value in ("Bearer", "testing", "https", "KEY"):
            self.assertNotIn(value, response.text)

    @unittest.skipUnless(os.name == "posix", "Requires POSIX fd checks")
    def test_avoid_symlinks_private_files_and_devices(self):
        def denied():
            response = self.api.get(self.route, headers=self.auth)
            self.assertEqual(response.status_code, 409)
            self.assertNotIn("ready", response.text)

        self.log.chmod(0o644)
        denied()
        self.log.chmod(0o600)
        other = self.home / "private"
        os.link(self.log, other)
        denied()
        self.log.unlink()
        self.log.symlink_to(other)
        denied()
        self.log.unlink()
        os.mkfifo(self.log, 0o600)
        denied()
        self.log.unlink()
        self.log.write_bytes(b"test\x00hidden")
        self.log.chmod(0o600)
        denied()
        self.logs.rename(self.home / "elsewhere")
        self.logs.symlink_to(self.home / "elsewhere")
        denied()

    def test_services_and_containers_return_only_enrolled_names_and_finite_states(self):
        with (
            patch("device.monitor.sys.platform", "linux"),
            patch(
                "device.monitor.command",
                return_value=[
                    "Id=app.service",
                    "LoadState=loaded",
                    "ActiveState=active",
                    "",
                    "Id=no.service",
                    "LoadState=loaded",
                    "ActiveState=inactive",
                    "",
                    "Id=missing.service",
                    "LoadState=not-found",
                    "ActiveState=inactive",
                    "",
                ],
            ) as run,
        ):
            self.assertEqual(service_states({"app", "missing"}, True), {"app": "running"})
            self.assertIn("--user", run.call_args.args[0])
        with (
            patch("device.monitor.sys.platform", "darwin"),
            patch("device.monitor.command", return_value=["123\t0\tapp", "-\t1\tdaemon", "-\t0\tother"]),
        ):
            self.assertEqual(
                service_states({"app", "daemon"}, True), {"app": "running", "daemon": "failed"}
            )
        with (
            patch("device.monitor.shutil.which", return_value="/usr/bin/docker"),
            patch(
                "device.monitor.command", return_value=["app\trunning", "extra\tother", "b\tsecret"]
            ) as run,
        ):
            self.assertEqual(container_states({"app", "b"}), {"app": "running", "b": "unknown"})
            self.assertIn("unix:///var/run/docker.sock", run.call_args.args[0])

    def test_config_validated_and_removed(self):
        self.settings.initialize(self.home)
        for value in (
            "../private.log",
            "--all",
            "/etc/config.log",
            "other.conf",
            "one;two.log",
            "a/b.log",
        ):
            with self.assertRaises(ValueError):
                MonitorSource(kind="log", name=value)
        with contextlib.redirect_stdout(io.StringIO()):
            configure(self.home, self.settings, "remove", "Web")
            cfg = Settings.load(self.home)
            self.assertNotIn("Web", cfg.monitor.sources)
            configure(self.home, cfg, "disable")
        self.assertIsNone(Settings.load(self.home).monitor)

    def test_local_process_schema_is_minimal(self):
        result = processes()
        self.assertGreater(result["total"], 0)
        self.assertLessEqual(len(result["processes"]), 40)
        for row in result["processes"]:
            self.assertEqual(set(row), {"pid", "name", "cpu", "memory", "state"})
            self.assertNotIn("/", row["name"])
