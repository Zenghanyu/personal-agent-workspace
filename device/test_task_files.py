"""Real subprocess with a synthetic OMP transcript and disposable pairing identities."""

import hashlib
import json
import os
import sys
import time
import unittest
import uuid
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from fastapi.testclient import TestClient

from device import interactive
from device.api import create_app
from device.cache_peers import CachePeer
from device.config import Settings
from device.identity import certificate
from device.task_files import GRANTS

SCRIPT = r"""
import os, json, time
from pathlib import Path
assert json.loads(input())["type"] == "set_ask_dialog"
command = json.loads(input())
message = command["message"]
if "fixture double consent" in message:
    for key, expected in (("first",True),("second",False)):
        print(json.dumps(dict(type="extension_ui_request",id=key,method="confirm",
                              title="Synthetic " + key + " request",message="No external action")),flush=True)
        answer = json.loads(input())
        assert answer == dict(type="extension_ui_response", id=key, confirmed=expected)
if "fixture permission" in message:
    print(json.dumps(dict(type="extension_ui_request",id="publish",method="confirm",
                          title="Review publication",message="Synthetic report only")),flush=True)
    answer = json.loads(input())
    assert answer == dict(type="extension_ui_response", id="publish", confirmed=False)
    print(json.dumps(dict(type="prompt_result",id=command["id"],status="failed")),flush=True)
    raise SystemExit
if "fixture question" in message:
    print(json.dumps(dict(type="extension_ui_request",id="format",method="select",
                          title="Choose a report format",options=["Plain text","Markdown"])),flush=True)
    answer = json.loads(input())
    assert answer == dict(type="extension_ui_response", id="format", value="Markdown")
slot = os.environ.get("PAW_DELIVERY_DIR")
assert bool(slot) == ("PAW_DELIVERY_DIR" in message)
if slot and "empty" not in message:
    slot = Path(slot)
    assert slot.is_absolute() and slot.stat().st_mode & 0o077 == 0
    (slot / "项目报告.txt").write_text("only this output", encoding="utf-8")
    if "invalid" in message:
        (slot / "secret-link").symlink_to(Path.cwd() / "password")
        os.link(Path.cwd() / "password", slot / "secret-hard")
        (slot / ".hidden").write_text("secret")
        (slot / "folder").mkdir()
        (slot / "folder" / "private").write_text("secret")
        os.mkfifo(slot / "pipe")
        (slot / "bad:name").write_text("secret")
    if "extra" in message:
        (slot / "second.txt").write_bytes(b"123456")
    if "pause" in message:
        time.sleep(30)
    if "stream report" in message:
        preview = dict(messageId="preview", message=dict(role="assistant"))
        print(json.dumps(dict(type="message_start", **preview)), flush=True)
        for kind, part in [("thinking_delta","private"),("text_delta","正在"),("text_delta","生成报告")]:
            print(json.dumps(dict(type="message_update", **preview,
                                  assistantMessageEvent=dict(type=kind,delta=part))), flush=True)
        time.sleep(6)
    if "slow" in message:
        time.sleep(8)
print(json.dumps(dict(type="message_end",message=dict(role="assistant",
  content=[dict(type="text",text="result" if slot else "plain")]))),flush=True)
print(json.dumps(dict(type="prompt_result",id=command["id"],
  status="failed" if "fail" in message else "completed")),flush=True)
"""


@unittest.skipUnless(os.name == "posix", "Private directory descriptors")
class TaskFileTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.files = self.root / "delivery"
        self.files.mkdir(mode=0o700)
        self.settings = Settings(projects={"QA": self.root}, resume=True, directory=self.files)
        (self.root / "password").write_text("not an artifact")
        source = self.root / "thread.jsonl"
        source.write_text(
            json.dumps(dict(type="session", id="test-omp", cwd=str(self.root)))
            + "\n"
            + json.dumps(dict(type="message", message=dict(role="assistant", stopReason="stop")))
            + "\n"
        )
        os.utime(source, (time.time() - 60,) * 2)
        self.enterContext(patch("device.catalog.roots", return_value={"OMP": self.root}))
        self.enterContext(patch.dict("device.sessions.COMMANDS", {"OMP": sys.executable}))
        self.enterContext(
            patch("device.interactive.adapter", return_value=(interactive.omp, ["-u", "-c", SCRIPT]))
        )
        self.app = create_app(self.root, self.settings)
        self.client = self.enterContext(TestClient(self.app))
        self.owner, self.headers = self.phone()
        _, self.other = self.phone()
        self.client.headers.update(self.headers)

    def phone(self, grants=GRANTS):
        store = self.app.state.store
        code = store.invite(self.settings, grants)["code"]
        identity = store.enroll(code, "phone")
        return identity["id"], {"Authorization": "Bearer " + identity["token"]}

    @staticmethod
    def request(suffix="", **kw):
        return {
            **dict(
                id=str(uuid.uuid4()), thread=str(uuid.uuid4()), prompt="继续 OMP " + suffix, collect=True
            ),
            **kw,
        }

    def issue(self, body):
        response = self.client.post("/api/tasks", json=body)
        self.assertEqual(response.status_code, 200, response.text)
        return response.json()

    def wait(self, body, state="completed"):
        for _ in range(200):
            item = self.client.get("/api/tasks/" + body["id"]).json()
            if item["state"] == state:
                return item
            if item["state"] in ("failed", "cancelled"):
                break
            time.sleep(0.03)
        self.fail(f"Expected {state}, got {item.get('state')} {item.get('error')}")

    def run_job(self, suffix="", state="completed"):
        body = self.request(suffix)
        self.issue(body)
        return self.wait(body, state)

    def listing(self, **kwargs):
        response = self.client.get("/api/files", **kwargs)
        self.assertEqual(response.status_code, 200)
        return response.json()

    def test_grants_explicit_request_and_existing_clients(self):
        self.assertTrue(self.client.get("/api/status").json()["taskFiles"])
        for grants in (["sessions", "resume"], ["files", "sessions"]):
            _, limited = self.phone(grants)
            self.assertFalse(self.client.get("/api/status", headers=limited).json()["taskFiles"])
            self.assertEqual(
                self.client.post("/api/tasks", json=self.request(), headers=limited).status_code, 403
            )
        self.assertEqual(
            self.client.post("/api/tasks", json=self.request(collect="yes")).status_code, 422
        )
        self.assertEqual(
            self.client.post("/api/tasks", json=self.request(collect="/etc")).status_code, 422
        )
        old = self.request()
        del old["collect"]
        with patch.dict(os.environ, {"PAW_DELIVERY_DIR": str(self.root / "never")}):
            self.issue(old)
            result = self.wait(old)
        self.assertNotIn("output", result)
        self.assertEqual(result["result"], "plain")
        self.assertEqual(self.issue({**old, "collect": False}), result)
        self.assertEqual(self.client.post("/api/tasks", json={**old, "collect": True}).status_code, 409)
        self.assertEqual(list(self.files.iterdir()), [])

    def test_verified_private_index_and_idempotency(self):
        body = self.request("deliver")
        self.issue(body)
        result = self.wait(body)
        self.assertEqual(result["output"], "ready")
        self.assertEqual(self.issue(body), result)
        self.assertEqual(result["prompt"], body["prompt"])
        (item,) = self.listing()
        self.assertEqual(item["job"], body["id"])
        self.assertEqual(item["project"], "QA")
        self.assertEqual(item["tool"], "OMP")
        self.assertEqual(item["name"], "项目报告.txt")
        self.assertEqual(item["sha256"], hashlib.sha256(b"only this output").hexdigest())
        self.assertEqual(item["published"], result["updated"])
        self.assertNotIn(str(self.root), str(item) + str(result))
        self.assertNotIn(".paw-job-", str(item) + str(result))
        link = "/api/files/" + item["id"]
        self.assertEqual(self.client.get(link + "?offset=5&length=4").content, b"this")
        self.assertEqual(self.client.get(link + "?offset=16").status_code, 416)
        self.assertEqual(self.listing(headers=self.other), [])
        self.assertEqual(self.client.get(link, headers=self.other).status_code, 404)
        with TestClient(create_app(self.root, self.settings)) as fresh:
            self.assertEqual(fresh.get("/api/files", headers=self.headers).json(), [item])
            self.assertEqual(fresh.get(link, headers=self.headers).content, b"only this output")
        self.assertEqual(self.client.get("/api/tasks").json()[0]["output"], "ready")
        self.app.state.store.set_grants(self.owner, ["files"])
        self.assertEqual(self.listing(), [])
        self.assertEqual(self.client.get(link).status_code, 404)

    def test_private_recovery_rechecks_project_before_contacting_receiver(self):
        self.run_job("deliver")
        (report,) = self.listing()
        target = self.root / "receiver"
        config = Settings(role="host", directory=target / "files")
        config.initialize(target)
        certificate(target, config)
        peer = CachePeer.describe(target, config)
        source = self.app.state.forwarding
        source.peers.trust(peer)
        copy = "a" * 64
        data = {
            "copy": copy, "ticket": "b" * 64, "original": report["id"],
            "target": peer.marker, "autoResume": True,
        }
        key = (self.owner, copy)
        with patch.object(CachePeer, "connect", side_effect=ConnectionError) as connect:
            self.assertEqual(self.client.post("/api/transfers", headers=self.other, json=data).status_code, 404)
            self.assertEqual(self.client.post("/api/transfers", json=data).status_code, 202)
            for _ in range(100):
                row = source.queue.find(key)
                if row is not None and row["failures"] == 1:
                    break
                time.sleep(0.03)
            connect.assert_called_once()
            self.assertEqual(row["failures"], 1)
            with patch.dict(self.settings.projects, {"QA": self.root / "different"}):
                with self.app.state.store.db() as db:
                    db.execute("UPDATE pending_transfers SET retry=0")
                self.client.portal.call(source.wake.set)
                for _ in range(100):
                    if source.queue.find(key) is None:
                        break
                    time.sleep(0.03)
                self.assertIsNone(source.queue.find(key))
                connect.assert_called_once()
                self.assertEqual(self.client.get("/api/transfers/" + copy).json()["state"], "failed")

    def test_missing_and_modified_objects(self):
        self.run_job()
        (file,) = self.listing()
        link = "/api/files/" + file["id"]
        with patch.dict(self.settings.projects, {"QA": self.root / "other"}):
            self.assertEqual(self.listing(), [])
            self.assertEqual(self.client.get(link).status_code, 404)
        (folder,) = self.files.iterdir()
        (folder / "unpublished.txt").write_text("not from this job")
        self.assertEqual(self.listing(), [file])
        (folder / file["name"]).write_text("changed")
        self.assertEqual(self.client.get(link).status_code, 409)
        self.assertEqual(self.listing(), [])
        folder.rename(self.root / "moved")
        folder.symlink_to(self.root / "moved")
        self.assertEqual(self.client.get(link).status_code, 409)
        self.assertEqual(self.listing(), [])

    def test_hidden_unsafe_or_excess_files_are_never_published(self):
        self.assertEqual(self.run_job("invalid")["output"], "partial")
        (safe,) = self.listing()
        self.assertEqual(safe["name"], "项目报告.txt")
        self.assertEqual(self.run_job("empty")["output"], "empty")
        self.assertEqual(len(list(self.files.iterdir())), 1)
        with patch("device.task_files.MAX_FILES", 1):
            self.assertEqual(self.run_job("extra")["output"], "partial")
        self.assertEqual(len(self.listing()), 2)
        with patch("device.task_files.MAX_BYTES", 2):
            self.assertEqual(self.run_job("extra")["output"], "partial")
        self.assertEqual(len(self.listing()), 2)

    def test_approval_cancellation_failure_and_revocation(self):
        body = self.request("pause", mode="assisted")
        self.assertEqual(self.issue(body)["state"], "waiting")
        self.assertEqual(list(self.files.iterdir()), [])
        path = "/api/tasks/" + body["id"]
        self.client.post(path + "/approve", json={}).raise_for_status()
        self.wait(body, "running")
        for _ in range(100):
            if list(self.files.glob(".paw-job-*/*.txt")):
                break
            time.sleep(0.03)
        self.assertTrue(list(self.files.glob(".paw-job-*/*.txt")))
        self.assertEqual(self.listing(), [])
        self.assertEqual(self.client.post(path + "/cancel", json={}).json()["state"], "cancelled")
        self.assertEqual(self.listing(), [])
        self.run_job("fail", "failed")
        self.assertEqual(self.listing(), [])
        pending = self.request(mode="assisted")
        self.issue(pending)
        self.app.state.store.set_grants(self.owner, ["sessions", "resume"])
        self.client.post("/api/tasks/" + pending["id"] + "/approve", json={}).raise_for_status()
        final = self.wait(pending)
        self.assertEqual((final["result"], final["output"]), ("plain", "unavailable"))
        self.app.state.store.set_grants(self.owner, GRANTS)
        self.assertEqual(self.listing(), [])
