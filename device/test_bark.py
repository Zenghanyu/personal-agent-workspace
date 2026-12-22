import asyncio
import json
import os
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import AsyncMock, patch

import httpx
from fastapi.testclient import TestClient

from device.api import create_app
from device.bark import DESTINATION, Bark, configure, fingerprint, load_secret, url_for
from device.config import Settings
from device.reviews import Prompt


class BarkTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.settings = Settings(
            name="private machine",
            projects={"private project": self.home},
            directory=self.home / "out",
            gateway=self.home / "local.json",
        )
        configure(self.home, True)
        self.app = create_app(self.home, self.settings)
        self.store = self.app.state.store
        self.queue = self.app.state.reviews
        self.relay = self.app.state.push
        self.service = self.relay.bark
        self.enterContext(patch.object(self.relay, "run", new_callable=AsyncMock))
        self.outbound = self.enterContext(
            patch.object(self.service, "post", new_callable=AsyncMock, return_value="sent")
        )
        self.api = self.enterContext(TestClient(self.app))
        self.owner, self.auth = self.pair(["review", "chat"])
        self.other, self.other_auth = self.pair(["review"])
        _, self.read_only = self.pair(["sessions"])
        self.queue.route(self.owner, "private project")
        self.base = "/api/notifications/bark"
        self.key = "sample-key-for-local-tests"

    def pair(self, grants):
        invite = self.store.invite(self.settings, grants)
        result = self.store.enroll(invite["code"], "test phone")
        return result["id"], {"Authorization": "Bearer " + result["token"]}

    def status(self):
        return self.api.get("/api/status", headers=self.auth).json()["bark"]

    def start(self):
        response = self.api.post(self.base + "/start", json={"key": self.key}, headers=self.auth)
        self.assertEqual(response.status_code, 200)
        self.assertNotIn(self.key, response.text)
        pending = response.json()
        args = self.outbound.await_args.args
        self.assertEqual(args[1], self.key)
        self.assertTrue(args[4].startswith("paw-workspace://verify/" + pending["ticket"] + "/"))
        code = args[4].split("/")[-1]
        self.assertEqual(self.outbound.await_args.kwargs["ttl"], 300)
        self.assertEqual(len(code), 6)
        self.assertNotIn("code", pending)
        return dict(ticket=pending["ticket"], code=code)

    def bind(self):
        verification = self.start()
        result = self.api.post(self.base + "/confirm", json=verification, headers=self.auth)
        self.assertEqual(result.status_code, 200)
        self.assertTrue(self.status()["active"])
        self.assertTrue(self.queue.present(self.owner))
        self.assertIsNone(self.status()["pending"])
        return verification

    def create(self, question=False):
        prompt = Prompt(kind="permission", title="private title", detail="private operation")
        if question:
            prompt = Prompt(
                kind="question",
                title="private title",
                questions=[{"id": "q", "text": "private question", "allowText": True}],
            )
        return self.queue.create(self.owner, "private project", "Codex CLI", prompt, timeout=90)

    def preference(self, mode, auth=None):
        return self.api.post(self.base + "/results", json={"mode": mode}, headers=auth or self.auth)

    def result(self, state="completed", *, output=None):
        item = str(uuid.uuid4())
        job = dict(id=item, thread=str(uuid.uuid4()), prompt="private request", mode="autonomous")
        if output:
            job.update(project="private project", collect=True)
        jobs = self.app.state.engine.jobs
        jobs.insert(self.owner, job, dict(action="resume" if output else "chat", approval=False), None)
        if output:
            with self.store.db() as db:
                db.execute(
                    "UPDATE job_outputs SET state=? WHERE owner=? AND item=?", (output, self.owner, item)
                )
        self.assertTrue(jobs.move(self.owner, item, ("queued",), state, result="private reply"))
        return item

    def test_result_preferences_are_opt_in_and_do_not_backfill(self):
        self.assertEqual(self.preference("all").status_code, 409)
        self.bind()
        self.assertEqual(self.status()["resultMode"], "off")
        self.assertEqual(self.preference("all", self.read_only).status_code, 403)
        self.assertEqual(self.preference("public").status_code, 422)
        self.result("failed")
        with patch("device.push.time.time", return_value=time.time() + 10):
            self.assertIsNone(self.relay.next_alert())
        self.assertEqual(self.preference("important").json(), {"mode": "important"})
        self.result()
        self.result("cancelled")
        failed = self.result("failed")
        self.assertIsNone(self.relay.next_alert())
        with patch("device.push.time.time", return_value=time.time() + 10):
            alert = self.relay.next_alert()
            self.assertEqual((alert.item, alert.kind), (failed, "result"))
            self.assertEqual(asyncio.run(self.service.send(None, alert)), "sent")
            args = self.outbound.await_args.args
            self.assertEqual(args[4], f"paw-workspace://result/{failed}/{fingerprint(alert.route)}")
            self.assertNotIn(self.owner, str(args[2:]))
            for forbidden in ("private", "failed", "失败", "文件", "项目"):
                self.assertNotIn(forbidden, str(args[2:]))
            self.relay.finish(alert, "sent")
            self.assertIsNone(self.relay.next_alert())

    def test_only_explicitly_subscribed_results_and_exact_seen_suppression(self):
        self.bind()
        self.preference("all").raise_for_status()
        self.assertEqual(self.status()["resultMode"], "all")
        first, second = self.result(), self.result("interrupted")
        seen = {"items": [dict(kind="result", id=first)]}
        self.api.post(self.base + "/seen", headers=self.auth, json=seen).raise_for_status()
        self.preference("all").raise_for_status()
        with patch("device.push.time.time", return_value=time.time() + 10):
            self.assertEqual(self.relay.next_alert().item, second)
            self.assertIsNone(self.relay.next_alert())
        self.preference("off").raise_for_status()
        self.result("failed")
        review = self.create()
        with patch("device.push.time.time", return_value=time.time() + 9):
            self.assertEqual(self.relay.next_alert().item, review)
            self.assertIsNone(self.relay.next_alert())
        self.assertEqual(self.status()["resultMode"], "off")

    def test_file_results_respect_grants_scope_and_rebinding(self):
        self.settings.resume = True
        self.settings.directory.mkdir(mode=0o700)
        self.store.set_grants(self.owner, ["sessions", "resume", "review", "files"])
        self.bind()
        self.preference("important").raise_for_status()
        fresh = self.result(output="ready")
        self.result(output="empty")
        with patch("device.push.time.time", return_value=time.time() + 10):
            self.assertEqual(self.relay.next_alert().item, fresh)
            self.assertIsNone(self.relay.next_alert())
        self.assertEqual(
            create_app(self.home, self.settings).state.push.status(
                self.store.authenticate(self.auth["Authorization"])
            )["bark"]["resultMode"],
            "important",
        )
        self.store.set_grants(self.owner, ["sessions", "resume", "review"])
        self.assertEqual(self.status()["resultMode"], "off")
        self.preference("all").raise_for_status()
        with patch("device.bark.time.time", return_value=time.time() + 45):
            self.bind()
        self.assertEqual(self.status()["resultMode"], "off")
        self.preference("important").raise_for_status()
        self.api.delete(self.base, headers=self.auth).raise_for_status()
        with self.store.db() as db:
            self.assertFalse(db.execute("SELECT * FROM bark_results").fetchall())

    def age(self):
        with self.store.db() as db:
            db.execute("UPDATE push_targets SET since=since-10")
            db.execute("UPDATE reviews SET created=created-5")
            db.execute("UPDATE jobs SET created=created-5")

    def test_explicit_consent_validation_and_scope(self):
        for body in (
            {"key": "short"},
            {"key": "YOUR_KEY"},
            {"key": "your_device_key"},
            {"key": "https://example.org/untrusted"},
            {"key": "someurl?x=1"},
            {"key": self.key, "endpoint": "https://example.org"},
            {"key": self.key, "owner": self.other},
        ):
            result = self.api.post(self.base + "/start", json=body, headers=self.auth)
            self.assertEqual(result.status_code, 422)
            self.assertNotIn(self.key, result.text)
        self.assertEqual(self.api.post(self.base + "/start", json={"key": self.key}).status_code, 401)
        self.assertEqual(
            self.api.post(
                self.base + "/start", json={"key": self.key}, headers=self.read_only
            ).status_code,
            403,
        )
        self.outbound.assert_not_called()
        ticket = self.start()
        self.assertFalse(self.status()["active"])
        self.assertFalse(self.queue.present(self.owner))
        self.assertEqual(
            self.api.post(self.base + "/confirm", json=ticket, headers=self.other_auth).status_code, 409
        )
        self.assertEqual(
            self.api.post(self.base + "/start", json={"key": self.key}, headers=self.auth).status_code,
            429,
        )
        self.assertEqual(
            self.api.post(self.base + "/confirm", json=ticket, headers=self.auth).status_code, 200
        )
        self.assertEqual(
            self.api.post(self.base + "/confirm", json=ticket, headers=self.auth).status_code, 409
        )
        self.assertNotIn(self.key, json.dumps(self.status()))
        with self.store.db() as db:
            self.assertNotIn(self.key, db.execute("SELECT token FROM push_targets").fetchone()[0])

    def test_wrong_codes_expire_and_do_not_register(self):
        ticket = self.start()
        wrong = "123456" if ticket["code"] != "123456" else "654321"
        for _ in range(5):
            result = self.api.post(
                self.base + "/confirm", headers=self.auth, json=dict(ticket, code=wrong)
            )
            self.assertEqual(result.status_code, 422)
        self.assertIsNone(self.status()["pending"])
        self.assertEqual(
            self.api.post(self.base + "/confirm", headers=self.auth, json=ticket).status_code, 409
        )
        self.assertFalse(self.status()["active"])

    def test_no_bark_before_confirmation_or_when_registration_expires(self):
        ticket = self.start()
        self.create()
        self.assertIsNone(self.relay.next_alert())
        with self.store.db() as db:
            db.execute("UPDATE bark_pending SET expires=0")
        self.assertEqual(
            self.api.post(self.base + "/confirm", headers=self.auth, json=ticket).status_code, 409
        )
        self.assertFalse(self.queue.present(self.owner))

    def test_rejected_binding_never_leaks_a_key(self):
        self.outbound.return_value = "rejected"
        result = self.api.post(self.base + "/start", json={"key": self.key}, headers=self.auth)
        self.assertEqual(result.status_code, 502)
        self.assertNotIn(self.key, result.text)
        self.assertIsNone(self.status()["pending"])

    def test_only_exact_request_delivered_after_grace(self):
        self.bind()
        permission = self.create()
        question = self.create(True)
        self.assertIsNone(self.relay.next_alert())
        self.age()
        self.outbound.reset_mock()
        for expected in (permission, question):
            alert = self.relay.next_alert()
            self.assertEqual(alert.item, expected)
            self.assertEqual(alert.transport, "bark")
            self.assertEqual(asyncio.run(self.service.send(None, alert)), "sent")
            args = self.outbound.await_args.args
            self.assertEqual(args[1], self.key)
            self.assertEqual(args[4], f"paw-workspace://review/{expected}/{fingerprint(alert.route)}")
            self.assertNotIn("private", str(args[2:]))
            self.assertNotIn(self.owner, str(args[2:]))
            self.assertNotIn(self.key, repr(alert))
            self.assertIn("等你回答" if expected == question else "需要你授权", args[2])
            self.assertTrue(0 < self.outbound.await_args.kwargs["ttl"] <= 90)
            self.relay.finish(alert, "sent")
        self.assertIsNone(self.relay.next_alert())
        self.assertEqual(self.outbound.await_count, 2)
        self.assertIsNone(self.queue.poll(permission))
        self.assertIsNone(self.queue.poll(question))

    def test_foreground_seen_suppresses_only_this_users_duplicate(self):
        self.bind()
        first = self.create()
        second = self.create(True)
        mark = {"items": [dict(kind="review", id=first)]}
        self.assertEqual(
            self.api.post(self.base + "/seen", headers=self.auth, json=mark).status_code, 200
        )
        self.api.post(
            self.base + "/seen",
            headers=self.other_auth,
            json={"items": [dict(kind="review", id=second)]},
        )
        self.age()
        self.assertEqual(self.relay.next_alert().item, second)
        self.assertIsNone(self.relay.next_alert())
        self.assertIsNone(self.queue.poll(first))

    def test_waiting_job_and_grant_removal(self):
        self.bind()
        job = dict(id=str(uuid.uuid4()), thread=str(uuid.uuid4()), prompt="private job", mode="assisted")
        self.app.state.engine.jobs.insert(self.owner, job, dict(action="chat", approval=True), None)
        self.age()
        alert = self.relay.next_alert()
        self.assertEqual(alert.kind, "job")
        self.assertEqual(url_for(alert), f"paw-workspace://job/{job['id']}/{fingerprint(alert.route)}")
        self.store.set_grants(self.owner, ["sessions"])
        self.relay.renew()
        self.assertFalse(self.queue.present(self.owner))
        self.assertIsNone(self.relay.next_alert())

    def test_persists_across_service_restart_then_revokes(self):
        self.bind()
        second = create_app(self.home, self.settings)
        relay = second.state.push
        relay.renew()
        self.assertTrue(self.queue.present(self.owner))
        self.create()
        self.age()
        self.assertIsNotNone(relay.next_alert())
        self.store.revoke(self.owner)
        self.assertFalse(self.queue.present(self.owner))
        with self.store.db() as db:
            self.assertFalse(db.execute("SELECT 1 FROM push_targets").fetchone())
            self.assertFalse(db.execute("SELECT 1 FROM push_attempts").fetchone())

    def test_disabling_cannot_affect_another_phone(self):
        self.bind()
        self.api.delete(self.base, headers=self.other_auth)
        self.api.delete("/api/notifications", headers=self.auth)
        self.assertTrue(self.status()["active"])
        self.assertEqual(self.api.delete(self.base, headers=self.auth).status_code, 204)
        self.assertFalse(self.status()["active"])
        self.assertFalse(self.queue.present(self.owner))
        configure(self.home, False)
        other = create_app(self.home, self.settings)
        self.assertFalse(other.state.push.bark.secret)

    def test_http_transport_uses_one_fixed_destination_and_post_body(self):
        captured = []

        def respond(req):
            captured.append(req)
            return httpx.Response(200, json={"code": 200})

        async def exercise():
            async with httpx.AsyncClient(transport=httpx.MockTransport(respond)) as http:
                return await Bark.post(http, self.key, "title", "body", "paw-workspace://example", "id")

        self.assertEqual(asyncio.run(exercise()), "sent")
        request = captured[0]
        self.assertEqual(request.method, "POST")
        self.assertEqual(str(request.url), DESTINATION)
        self.assertNotIn(self.key, str(request.url))
        body = json.loads(request.content)
        self.assertEqual(body["device_key"], self.key)
        self.assertEqual(body["isArchive"], "0")

    def test_missed_banner_is_recoverable_only_for_bounded_time(self):
        requests = []

        def respond(request):
            requests.append(json.loads(request.content))
            return httpx.Response(200, json={"code": 200})

        async def exercise():
            async with httpx.AsyncClient(transport=httpx.MockTransport(respond)) as http:
                for ttl in (60, 86400, 0):
                    await Bark.post(
                        http, self.key, "title", "text", "paw-workspace://example", "id", ttl=ttl
                    )

        asyncio.run(exercise())
        self.assertEqual([x.get("ttl") for x in requests], ["60", "300", None])
        self.assertEqual([x["isArchive"] for x in requests], ["1", "1", "0"])

    @unittest.skipUnless(os.name == "posix", "POSIX mode")
    def test_private_file_protection(self):
        path = self.home / "bark.key"
        self.assertEqual(path.stat().st_mode & 0o777, 0o600)
        path.chmod(0o644)
        with self.assertRaises(ValueError):
            load_secret(self.home)


if __name__ == "__main__":
    unittest.main()
