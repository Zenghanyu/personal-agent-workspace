"""All desktop and screen interactions use synthetic disposable helpers."""

import os
import sys
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from types import SimpleNamespace
from unittest.mock import patch

from fastapi.testclient import TestClient
from starlette.websockets import WebSocketDisconnect

from device.api import create_app
from device.config import Settings
from device.skydive import GRANTS, disable, identify
from device.test_cache import pair
from device.test_screen import FAKE, INDEX

BRIDGE = r"""
import json,os,sys,time
from pathlib import Path

root=Path(__file__).parent
if sys.argv[1:]==["probe"]:
    print('{"status":"ready"}')
    sys.exit(0)
assert sys.argv[1:]==["run"]
line=sys.stdin.readline()
if not line:
    sys.exit(0)
order=json.loads(line)
assert set(order)=={"nonce","prompt","seconds"}
assert os.getenv("WORKSPACE_PRIVATE_TEST") is None
with (root/"attempts").open("a") as f:
    f.write("started\n")

def event(phase,**extra):
    print(json.dumps(dict(phase=phase,**extra)),flush=True)

event("opening")
if "malformed" in order["prompt"]:
    event("ended",issue=order["prompt"])
    sys.exit(0)
event("sent")
if "unclear" not in order["prompt"]:
    event("working")
if "hold" in order["prompt"]:
    while sys.stdin.readline().strip()=="watch":
        pass
elif "pause" in order["prompt"]:
    time.sleep(1)
event("closing")
exitOK="orphan" not in order["prompt"]
(root/"stopped").write_text("done")
event("ended",sent=True,closed=exitOK,forced=False)
"""


def order(prompt="sensitive sample", **changes):
    return dict(
        {
            "id": str(uuid.uuid4()),
            "seconds": 30,
            "prompt": prompt,
            "reason": "visualCheck",
            "confirmed": True,
        },
        **changes,
    )


def make_stub(folder, name, body):
    path = folder / name
    path.write_text("#!" + sys.executable + "\n" + body)
    path.chmod(0o700)
    return path


@unittest.skipUnless(os.name == "posix", "Disposable executable fixtures")
class DesktopTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.helper = make_stub(self.home, "WorkspaceSkydive", BRIDGE)
        screen = make_stub(self.home, "display", FAKE)
        (self.home / "index").write_text(INDEX)
        self.enterContext(patch("device.access.sys", SimpleNamespace(platform="darwin")))
        self.enterContext(patch.dict(os.environ, {"WORKSPACE_PRIVATE_TEST": "not allowed in the child"}))
        settings = Settings(
            role="primary", capture=screen, skydive=identify(self.helper), directory=self.home / "files"
        )
        self.app = create_app(self.home, settings)
        self.client = self.enterContext(TestClient(self.app))
        self.owner, self.auth = pair(self.app, GRANTS)
        self.other, self.also = pair(self.app, GRANTS)
        _, self.limited = pair(self.app, ["screen"])
        self.path = "/api/skydive/run"
        self.display = "/api/displays/42/stream?profile=detail"

    def connect(self, headers=None):
        return self.client.websocket_connect(self.path, headers=headers or self.auth)

    def view(self):
        stream = self.enterContext(self.client.websocket_connect(self.display, headers=self.auth))
        self.assertTrue(stream.receive_bytes().startswith(b"\xff\xd8"))
        self.assertIsNotNone(self.app.state.view_lease)
        return stream

    def submit(self, body, auth=None):
        with self.connect(auth) as ws:
            ws.send_json(body)
            events = []
            while len(events) < 6:
                event = ws.receive_json()
                events.append(event)
                if event["phase"] == "ended":
                    return events
            self.fail("No terminal status")

    def test_screen_grant_alone_is_read_only_and_live_view_is_required(self):
        self.assertEqual(self.client.get("/api/skydive", headers=self.limited).status_code, 403)
        for headers in [self.limited, {**self.auth, "Origin": "https://example.org"}]:
            with self.assertRaises(WebSocketDisconnect), self.connect(headers):
                pass
        self.assertEqual(self.submit(order())[-1]["issue"], "screenRequired")
        self.view()
        self.assertEqual(self.submit(order(), self.also)[-1]["issue"], "screenRequired")
        with self.assertRaises(ValueError):
            self.app.state.store.set_grants(self.owner, ["skydive"])
        self.assertFalse((self.home / "attempts").exists())

    def test_one_submission_and_minimal_per_owner_history(self):
        self.view()
        self.assertEqual(self.client.get("/api/skydive", headers=self.auth).json()["status"], "ready")
        payload = order()
        events = self.submit(payload)
        self.assertEqual(
            [step["phase"] for step in events], ["opening", "sent", "working", "closing", "ended"]
        )
        self.assertTrue(events[-1]["closed"])
        self.assertNotIn("issue", events[-1])
        self.assertEqual(self.submit(payload)[-1]["issue"], "alreadyUsed")
        self.assertEqual((self.home / "attempts").read_text(), "started\n")
        response = self.client.get("/api/skydive", headers=self.auth)
        self.assertNotIn(payload["prompt"], response.text)
        self.assertNotIn(payload["prompt"].encode(), self.app.state.store.path.read_bytes())
        (record,) = response.json()["history"]
        self.assertEqual(record["reason"], payload["reason"])
        self.assertEqual(record["id"], payload["id"])
        self.assertTrue(record["closed"])
        self.assertIsNone(record["issue"])
        self.assertEqual(self.client.get("/api/skydive", headers=self.also).json()["history"], [])

    def test_disconnect_receipt_is_private_and_does_not_probe_or_restart_gui(self):
        self.view()
        payload = order("hold this")
        path = "/api/skydive/runs/" + payload["id"]
        ws = self.enterContext(self.connect())
        ws.send_json(payload)
        for phase in ["opening", "sent", "working"]:
            self.assertEqual(ws.receive_json()["phase"], phase)
        with patch("device.skydive.spawn", side_effect=AssertionError("must not launch")):
            self.assertIsNone(self.client.get(path, headers=self.auth).json()["elapsed"])
            self.assertEqual(self.client.get(path, headers=self.also).status_code, 404)
            self.assertEqual(self.client.get(path, headers=self.limited).status_code, 403)
            ws.close()
            for _ in range(100):
                result = self.client.get(path, headers=self.auth)
                if result.json()["elapsed"] is not None:
                    break
                time.sleep(0.03)
            self.assertEqual(result.json()["id"], payload["id"])
            self.assertEqual(result.json()["issue"], "connectionLost")
            self.assertTrue(result.json()["closed"])
            self.assertNotIn(payload["prompt"], result.text)
            self.assertEqual((self.home / "attempts").read_text(), "started\n")
            self.app.state.store.set_grants(self.owner, ["screen"])
            self.assertEqual(self.client.get(path, headers=self.auth).status_code, 403)

    def test_explicit_consent_duration_and_executable_pin(self):
        self.view()
        for body in [
            order(confirmed=False),
            order(seconds=600),
            order(reason="unattended"),
            order(command="extra"),
            order("token=placeholder"),
        ]:
            self.assertEqual(self.submit(body)[-1]["issue"], "invalidRequest")
        with self.helper.open("a") as f:
            f.write("\n# Different version\n")
        self.assertEqual(self.submit(order())[-1]["issue"], "helperChanged")
        self.assertFalse((self.home / "attempts").exists())

    def test_exit_confirmation_and_no_raw_child_output(self):
        self.view()
        for text, issue in [
            ("orphan", "exitUnconfirmed"),
            ("unclear", "unconfirmed"),
            ("malformed private fields", "exitUnconfirmed"),
        ]:
            events = self.submit(order(text))
            self.assertEqual(events[-1]["issue"], issue)
            self.assertNotIn(text, str(events))

    def open_active(self):
        ws = self.enterContext(self.connect())
        ws.send_json(order("hold"))
        self.assertEqual([ws.receive_json()["phase"] for _ in range(3)], ["opening", "sent", "working"])
        return ws

    def test_revoke_while_running(self):
        self.view()
        ws = self.open_active()
        self.app.state.store.set_grants(self.owner, ["screen"])
        self.assertEqual(ws.receive_json()["phase"], "closing")
        end = ws.receive_json()
        self.assertEqual(end["issue"], "not_granted")
        self.assertTrue(end["closed"])
        self.assertTrue((self.home / "stopped").exists())

    def test_stop_or_take_over_only_the_current_run(self):
        self.view()
        for command, expected in [("cancel", "cancelled"), ("takeover", "takeover")]:
            ws = self.open_active()
            self.assertEqual(self.submit(order())[-1]["issue"], "busy")
            ws.send_text(command)
            self.assertEqual(ws.receive_json()["phase"], "closing")
            end = ws.receive_json()
            self.assertEqual(end["issue"], expected)
            self.assertTrue(end["closed"])

    def test_stop_on_view_disconnect(self):
        screen = self.view()
        ws = self.open_active()
        screen.close()
        self.assertEqual(ws.receive_json()["phase"], "closing")
        event = ws.receive_json()
        self.assertTrue(event["closed"])
        self.assertEqual(event["issue"], "connectionLost")

    def test_stop_on_control_disconnect(self):
        self.view()
        ws = self.open_active()
        ws.close()
        for _ in range(120):
            if (self.home / "stopped").exists():
                break
            time.sleep(0.025)
        self.assertTrue((self.home / "stopped").is_file())

    def test_lost_heartbeat_releases_the_helper(self):
        self.view()
        ws = self.open_active()
        self.assertEqual(ws.receive_json()["phase"], "closing")
        end = ws.receive_json()
        self.assertEqual(end["issue"], "connectionLost")
        self.assertTrue(end["closed"])

    def test_switching_off_revokes_only_desktop_access_and_stale_invitations(self):
        store = self.app.state.store
        stale = store.invite(self.app.state.settings, GRANTS)
        screen = store.invite(self.app.state.settings, ["screen"])
        self.assertEqual(disable(store), 2)
        self.assertEqual(disable(store), 0)
        self.assertIsNone(store.enroll(stale["code"], "phone"))
        self.assertEqual(store.enroll(screen["code"], "phone")["grants"], ["screen"])
        for headers in [self.auth, self.also, self.limited]:
            self.assertEqual(self.client.get("/api/skydive", headers=headers).status_code, 403)
            self.assertEqual(
                self.client.get("/api/status", headers=headers).json()["grants"], ["screen"]
            )
