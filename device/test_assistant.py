import json
import tempfile
import time
import unittest
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

import httpx
from fastapi.testclient import TestClient

from device.api import create_app
from device.assistant import INITIAL, ChatContext
from device.config import Settings
from device.execution import chat

FLASH = "deepseek/deepseek-flash"
PRO = "deepseek/deepseek-v4-pro"


def config(path):
    path.write_text(
        json.dumps(
            {
                "agents": {
                    "entries": {
                        "paw": {"model": FLASH, "tools": {"profile": "minimal", "deny": ["gateway"]}}
                    }
                },
                "gateway": {"auth": {"token": "test-only"}, "port": 17777},
            }
        )
    )


class AssistantSettingsTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.settings = Settings(
            gateway=self.root / "gateway.json", directory=self.root / "files", chat_models=[PRO]
        )
        config(self.settings.gateway)
        self.app = create_app(self.root, self.settings)
        self.client = self.enterContext(TestClient(self.app))
        self.store = self.app.state.store
        self.one = self.enroll(["chat"])
        self.two = self.enroll(["chat"])
        self.locked = self.enroll(["sessions"])
        self.seen = []

        async def echo(settings, owner, thread, prompt, progress, activity, context):
            self.seen.append(context)
            context.receive(
                {
                    "prompt_tokens": 1200,
                    "completion_tokens": 200,
                    "total_tokens": 1400,
                    "prompt_tokens_details": {"cached_tokens": 1000},
                }
            )
            return "reply", 1400

        self.enterContext(patch("device.execution.chat", echo))

    def enroll(self, grants):
        reg = self.store.enroll(self.store.invite(self.settings, grants)["code"], "isolated")
        return {"Authorization": "Bearer " + reg["token"]}

    def profile(self, headers=None):
        res = self.client.get("/api/assistant", headers=headers or self.one)
        self.assertEqual(res.status_code, 200)
        return res.json()

    def change(self, **input):
        return self.client.post(
            "/api/assistant",
            json=dict({"version": self.profile()["version"]}, **input),
            headers=self.one,
        )

    def submit(self, **props):
        payload = dict(id=str(uuid4()), thread=str(uuid4()), prompt="question", intent="chat", **props)
        res = self.client.post("/api/tasks", json=payload, headers=self.one)
        self.assertEqual(res.status_code, 200)
        return "/api/tasks/" + payload["id"]

    def wait(self, path):
        end = time.monotonic() + 5
        while time.monotonic() < end:
            result = self.client.get(path, headers=self.one).json()
            if result["state"] in ("failed", "completed"):
                return result
            time.sleep(0.02)
        self.fail("chat did not finish")

    def test_opt_in_and_revocation(self):
        self.assertEqual(self.client.get("/api/assistant").status_code, 401)
        for path in ("/api/assistant", "/api/assistant/usage"):
            self.assertEqual(self.client.get(path, headers=self.locked).status_code, 403)
        self.assertEqual(
            self.client.post(
                "/api/assistant", headers=self.locked, json={"version": INITIAL}
            ).status_code,
            403,
        )
        initial = self.profile()
        self.assertEqual(initial["defaultModel"], FLASH)
        self.assertEqual(initial["choices"], ["default", PRO])
        self.assertFalse(initial["enabled"])
        phrase = "test-only-private-preference"
        result = self.change(notes=phrase, enabled=True, model=PRO)
        self.assertEqual(result.status_code, 200)
        self.assertEqual(self.profile()["notes"], phrase)
        self.assertEqual(self.profile(self.two)["notes"], "")
        self.assertNotIn(phrase.encode(), self.store.path.read_bytes())
        self.assertFalse((self.root / "assistant.key").stat().st_mode & 0o077)
        self.client.delete("/api/pair", headers=self.one).raise_for_status()
        with self.store.db() as db:
            self.assertEqual(db.execute("select count(*) from assistant_preferences").fetchone()[0], 0)

    def test_no_raw_override_and_no_settings_conflict(self):
        self.assertEqual(self.change(model=FLASH).status_code, 403)
        self.assertEqual(self.change(model="unlisted/one").status_code, 422)
        self.assertEqual(self.change(notes="a" * 1801).status_code, 422)
        self.assertEqual(self.change(notes=" ", enabled=True).status_code, 422)
        self.assertEqual(self.change(enabled="true", notes="abc").status_code, 422)
        first = self.change(notes="new").json()
        self.assertEqual(self.change(version=INITIAL, notes="stale").status_code, 409)
        self.assertEqual(self.profile()["version"], first["version"])
        self.assertEqual(self.profile()["notes"], "new")
        (self.root / "assistant.key").write_bytes(b"invalid")
        self.assertEqual(self.client.get("/api/assistant", headers=self.one).status_code, 503)
        self.assertEqual(self.profile(self.two)["notes"], "")

    def test_waiting_turn_cannot_switch_context(self):
        path = self.submit(mode="assisted")
        self.change(notes="different", enabled=True).raise_for_status()
        self.client.post(path + "/approve", headers=self.one, json={}).raise_for_status()
        result = self.wait(path)
        self.assertEqual(result["error"], "preferences_changed")
        self.assertFalse(self.seen)
        self.change(model=PRO).raise_for_status()
        self.settings.chat_models.clear()
        self.assertEqual(self.wait(self.submit())["error"], "model_not_granted")
        self.assertFalse(self.seen)
        self.change().raise_for_status()

    def test_pairing_specific_memory_costs_and_clear(self):
        self.change(model=PRO, notes="prefer concise replies", enabled=True).raise_for_status()
        result = self.wait(self.submit())
        self.assertEqual(result["state"], "completed")
        self.assertEqual(self.seen[0].notes, "prefer concise replies")
        self.assertNotIn("concise", json.dumps(result))
        self.assertNotIn("concise", self.client.get("/api/tasks", headers=self.one).text)
        self.assertEqual(self.seen[0].active, PRO)
        self.assertTrue(self.wait(self.submit(omitMemory=True))["omitMemory"])
        self.assertTrue(self.seen[-1].omit)
        self.assertEqual(self.seen[-1].notes, "")
        self.change().raise_for_status()
        self.wait(self.submit())
        self.assertEqual(self.seen[-1].notes, "")
        self.assertNotEqual(self.seen[-1].version, self.seen[0].version)
        self.assertNotEqual(self.seen[-1].version, INITIAL)
        report = self.client.get("/api/assistant/usage", headers=self.one).json()
        a, b = report["models"]
        self.assertEqual(a["model"], PRO)
        self.assertEqual(a["tokens"], 2800)
        self.assertEqual(a["low"], 2 * (1000 * 22 + 200 * 660 + 200 * 1980))
        self.assertEqual(a["high"], a["low"] * 2)
        self.assertEqual(a["priced"], 2)
        self.assertEqual(b["model"], FLASH)
        self.assertEqual(b["low"], 1000 * 3 + 200 * 150 + 200 * 600)
        self.assertEqual(self.client.get("/api/assistant/usage", headers=self.two).json()["models"], [])
        self.assertEqual(
            self.client.get("/api/assistant/usage?days=900", headers=self.one).status_code, 422
        )

    def test_missing_cache_counts_are_bounded_not_fabricated(self):
        ctx = ChatContext(INITIAL, "default", FLASH)
        self.assertEqual(ctx.cost(), (None, None))
        ctx.receive(dict(prompt_tokens=-2, completion_tokens=3))
        self.assertFalse(ctx.usage)
        ctx.receive(dict(prompt_tokens=5, completion_tokens=4, total_tokens=4))
        self.assertFalse(ctx.usage)
        ctx.receive(dict(prompt_tokens=5, completion_tokens=4, total_tokens=9))
        self.assertEqual(ctx.cost(), (5 * 3 + 4 * 600, 2 * (5 * 150 + 4 * 600)))
        ctx.active = "gateway"
        self.assertEqual(ctx.cost(), (None, None))


class GatewayContextTests(unittest.IsolatedAsyncioTestCase):
    async def test_model_header_user_level_notes_and_revision(self):
        with tempfile.TemporaryDirectory() as root:
            settings = Settings(gateway=Path(root) / "gateway.json", chat_models=[PRO])
            config(settings.gateway)
            seen = []

            def handler(request):
                seen.append((dict(request.headers), json.loads(request.content)))
                return httpx.Response(
                    200,
                    json={
                        "choices": [{"message": {"content": "OK"}}],
                        "usage": {"prompt_tokens": 4, "completion_tokens": 1, "total_tokens": 5},
                    },
                )

            client = httpx.AsyncClient(transport=httpx.MockTransport(handler))
            ctx = ChatContext("1" * 32, PRO, PRO, "user note")
            with patch("device.execution.httpx.AsyncClient", return_value=client):
                self.assertEqual(
                    await chat(settings, "owner", "thread", "actual", context=ctx), ("OK", 5)
                )
            headers, payload = seen[0]
            self.assertEqual(headers["x-openclaw-model"], PRO)
            self.assertEqual(payload["model"], "openclaw:paw")
            self.assertTrue(payload["user"].endswith("1" * 32))
            messages = payload["messages"]
            self.assertEqual([m["role"] for m in messages], ["system", "user", "user"])
            self.assertNotIn("user note", messages[0]["content"])
            self.assertIn("user note", messages[1]["content"])
            self.assertEqual(messages[-1]["content"], "actual")
            self.assertEqual(ctx.usage["inputs"], 4)
