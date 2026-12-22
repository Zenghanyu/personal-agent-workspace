import asyncio
import importlib.util
import json
import logging
import os
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import AsyncMock, patch

import httpx
from cryptography.hazmat.primitives import serialization
from cryptography.hazmat.primitives.asymmetric import ec
from fastapi.testclient import TestClient

from device.api import create_app
from device.config import PushSettings, Settings
from device.push import Alert, HidePushSecrets, Provider
from device.reviews import Prompt

PUSH_AVAILABLE = all(importlib.util.find_spec(module) for module in ("jwt", "h2"))


class LocalOnlyTests(unittest.TestCase):
    def test_no_push_by_default(self):
        with tempfile.TemporaryDirectory() as temp:
            home = Path(temp)
            settings = Settings(directory=home / "files", projects={"test": home})
            app = create_app(home, settings)
            store = app.state.store
            user = store.enroll(store.invite(settings, ["review"])["code"], "test")
            headers = {"Authorization": "Bearer " + user["token"]}
            with TestClient(app) as api:
                self.assertNotIn("pushEnvironment", api.get("/api/status", headers=headers).json())
                response = api.post(
                    "/api/notifications",
                    headers=headers,
                    json={"environment": "development", "token": "f0" * 32},
                )
                self.assertEqual(409, response.status_code)
                self.assertFalse(app.state.reviews.present(user["id"]))


@unittest.skipUnless(PUSH_AVAILABLE, "Install device/push-requirements.txt to test APNs")
class PushTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.signature = ec.generate_private_key(ec.SECP256R1())
        self.key = self.root / "local.p8"
        self.key.write_bytes(
            self.signature.private_bytes(
                serialization.Encoding.PEM,
                serialization.PrivateFormat.PKCS8,
                serialization.NoEncryption(),
            )
        )
        self.key.chmod(0o600)
        self.push = PushSettings(
            environment="development", team_id="TEAM123456", key_id="TESTKEY123", key=self.key
        )
        self.settings = Settings(
            directory=self.root / "files",
            projects={"test": self.root},
            gateway=self.root / "gateway.json",
            push=self.push,
        )
        self.app = create_app(self.root, self.settings)
        self.store = self.app.state.store
        self.queue = self.app.state.reviews
        self.relay = self.app.state.push
        self.provider = self.relay.provider
        # No external network access. Drive the outbox one step at a time.
        self.enterContext(patch.object(self.relay, "run", new_callable=AsyncMock))
        self.api = self.enterContext(TestClient(self.app))
        self.owner, self.headers = self.pair(["chat", "review"])
        self.other, self.read_only = self.pair(["sessions"])
        self.queue.route(self.owner, "test")
        self.token = "ef" * 32

    def pair(self, grants):
        peer = self.store.enroll(self.store.invite(self.settings, grants)["code"], "test")
        return peer["id"], {"Authorization": "Bearer " + peer["token"]}

    def subscribe(self, headers=None, **options):
        body = {"environment": "development", "token": self.token}
        return self.api.post(
            "/api/notifications", headers=headers or self.headers, json={**body, **options}
        )

    def request(self):
        return self.queue.create(
            self.owner,
            "test",
            "Codex CLI",
            Prompt(kind="permission", title="Do not expose", detail="private content"),
        )

    def test_registration_scope_and_no_token_leaks(self):
        self.assertEqual(self.subscribe(self.read_only).status_code, 403)
        self.assertEqual(self.subscribe(environment="production").status_code, 409)
        self.assertEqual(self.subscribe(owner=self.other).status_code, 422)
        self.assertEqual(self.subscribe(token="../untrusted").status_code, 422)
        self.assertEqual(self.subscribe().json(), {"registered": True})
        self.assertEqual(self.subscribe().status_code, 200)
        status = self.api.get("/api/status", headers=self.headers)
        self.assertTrue(status.json()["pushSubscribed"])
        self.assertNotIn(self.token, status.text)
        self.assertNotIn("pushEnvironment", self.api.get("/api/status", headers=self.read_only).json())
        self.relay.renew()
        self.assertTrue(self.queue.present(self.owner))
        self.assertFalse(self.queue.present(self.other))
        self.assertEqual(self.api.delete("/api/notifications", headers=self.read_only).status_code, 204)
        self.assertTrue(self.queue.present(self.owner))
        self.assertEqual(self.api.delete("/api/notifications", headers=self.headers).status_code, 204)
        self.assertFalse(self.queue.present(self.owner))

    def test_outbox_stops_on_close_expiry_removed_grant_and_revoke(self):
        old = self.request()
        self.subscribe()
        self.assertIsNone(self.relay.next_alert())
        self.queue.poll(old)
        item = self.request()
        self.relay.renew()
        alert = self.relay.next_alert()
        self.assertEqual(alert.item, item)
        self.assertEqual(alert.owner, self.owner)
        self.assertIsNone(self.relay.next_alert())
        self.relay.finish(alert, "retry")
        self.assertIsNone(self.relay.next_alert())
        with self.store.db() as db:
            db.execute("UPDATE push_attempts SET next_try=0")
        again = self.relay.next_alert()
        self.assertEqual(again.attempts, 2)
        self.assertEqual(alert.route, again.route)
        self.relay.finish(again, "sent")
        self.assertIsNone(self.relay.next_alert())
        answered = self.request()
        self.api.post(f"/api/reviews/{answered}/reply", headers=self.headers, json={"action": "deny"})
        self.assertIsNone(self.relay.next_alert())
        expired = self.request()
        with self.store.db() as db:
            db.execute("UPDATE reviews SET expires=0 WHERE id=?", (expired,))
        self.assertIsNone(self.relay.next_alert())
        self.request()
        self.store.set_grants(self.owner, ["chat"])
        self.assertIsNone(self.relay.next_alert())
        self.relay.renew()
        self.assertFalse(self.queue.present(self.owner))
        self.store.revoke(self.owner)
        with self.store.db() as db:
            self.assertEqual(db.execute("SELECT COUNT(*) FROM push_targets").fetchone()[0], 0)
            self.assertEqual(db.execute("SELECT COUNT(*) FROM push_attempts").fetchone()[0], 0)

    def test_only_waiting_tasks_and_matching_question_route(self):
        self.subscribe()
        jobs = self.app.state.engine.jobs
        task = dict(
            id=str(uuid.uuid4()), thread=str(uuid.uuid4()), prompt="private job", mode="assisted"
        )
        jobs.insert(self.owner, task, dict(action="chat", approval=True), None)
        alert = self.relay.next_alert()
        self.assertEqual(alert.kind, "job")
        self.assertNotIn("private job", json.dumps(alert.payload()))
        jobs.move(self.owner, task["id"], ["waiting"], "cancelled")
        prompt = Prompt(
            kind="question",
            title="internal",
            questions=[{"id": "q", "text": "private", "allowText": True}],
        )
        identifier = self.queue.create(self.owner, "test", "Claude Code", prompt)
        notice = self.relay.next_alert()
        self.assertTrue(notice.question)
        self.assertEqual(notice.route, f"workspace.{self.owner}.review.{identifier}")
        self.assertNotIn("private", json.dumps(notice.payload()))
        self.relay.finish(notice, "unregistered")
        self.assertFalse(self.api.get("/api/status", headers=self.headers).json()["pushSubscribed"])

    def test_registration_rotation_and_ttl(self):
        self.subscribe()
        self.request()
        alert = self.relay.next_alert()
        self.subscribe(token="f1" * 32)
        self.relay.finish(alert, "unregistered")
        self.assertTrue(self.api.get("/api/status", headers=self.headers).json()["pushSubscribed"])
        with self.store.db() as db:
            db.execute("UPDATE push_targets SET expires=0")
        self.request()
        self.assertIsNone(self.relay.next_alert())
        self.relay.renew()
        self.assertFalse(self.queue.present(self.owner))

    def test_apple_headers_signature_redaction_and_statuses(self):
        import jwt

        alert = Alert(self.owner, "review", str(uuid.uuid4()), False, time.time() + 90, self.token, 1)
        captured = []
        outcomes = [
            (200, {}),
            (410, {"reason": "Unregistered"}),
            (400, {"reason": "BadDeviceToken"}),
            (403, {"reason": "InvalidProviderToken"}),
            (429, {}),
            (503, {}),
        ]

        def handler(request):
            captured.append(request)
            status, data = outcomes.pop(0)
            return httpx.Response(status, json=data)

        async def run():
            async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as http:
                return [await self.provider.send(http, alert) for _ in range(6)]

        self.assertEqual(
            asyncio.run(run()), ["sent", "unregistered", "unregistered", "rejected", "retry", "retry"]
        )
        request = captured[0]
        self.assertEqual(request.url.host, "api.sandbox.push.apple.com")
        self.assertEqual(request.headers["apns-topic"], "app.personalagent.workspace")
        self.assertEqual(request.headers["apns-push-type"], "alert")
        self.assertLessEqual(len(request.headers["apns-collapse-id"]), 64)
        self.assertEqual(request.headers["apns-expiration"], str(int(alert.expires)))
        self.assertEqual(request.headers["authorization"], captured[-1].headers["authorization"])
        token = request.headers["authorization"].split()[1]
        claims = jwt.decode(token, self.signature.public_key(), algorithms=["ES256"])
        self.assertEqual(claims["iss"], self.push.team_id)
        self.assertEqual(jwt.get_unverified_header(token)["kid"], self.push.key_id)
        self.assertNotIn(self.token, request.content.decode())
        self.assertEqual(json.loads(request.content)["workspace"], alert.route)
        self.assertFalse(
            HidePushSecrets().filter(
                logging.LogRecord("httpx", logging.INFO, "", 1, "%s", (str(request.url),), None)
            )
        )
        prod = Provider(self.push.model_copy(update={"environment": "production"}))
        self.assertEqual(prod.endpoint, "https://api.push.apple.com")

    @unittest.skipUnless(os.name == "posix", "POSIX key permissions")
    def test_refuse_shared_or_linked_provider_key(self):
        self.key.chmod(0o644)
        with self.assertRaises(ValueError):
            Provider(self.push)
        self.key.chmod(0o600)
        link = self.root / "link"
        link.symlink_to(self.key)
        with self.assertRaises(ValueError):
            Provider(self.push.model_copy(update={"key": link}))


if __name__ == "__main__":
    unittest.main()
