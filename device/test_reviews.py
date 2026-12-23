import asyncio
import json
import shlex
import subprocess
import tempfile
import time
import unittest
import uuid
from pathlib import Path

from fastapi.testclient import TestClient
from pydantic import ValidationError

from device.api import create_app
from device.bridge import CLAUDE, CODEX, manage
from device.config import Settings
from device.hooks import authorized_project, claude_questions, handle, permission
from device.reviews import Prompt, Question


class ReviewTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name).resolve()
        self.project = self.root / "work" / "app"
        self.project.mkdir(parents=True)
        self.settings = Settings(
            directory=self.root / "files",
            projects={"work": self.project.parent, "mobile": self.project},
            resume=True,
        )
        self.app = create_app(self.root, self.settings)
        self.client = self.enterContext(TestClient(self.app))
        self.store = self.app.state.store
        self.queue = self.app.state.reviews
        self.owner, self.headers = self.phone(["review", "sessions"])
        self.queue.route(self.owner, "mobile")
        self.second, self.other = self.phone(["review"])
        self.read, self.restricted = self.phone(["sessions", "resume"])
        self.operation = permission("Bash", {"command": "git status", "description": "检查项目状态"})

    def phone(self, grants):
        invite = self.store.invite(self.settings, grants)
        data = self.store.enroll(invite["code"], "phone")
        return data["id"], {"Authorization": "Bearer " + data["token"]}

    def post(self, identifier, action, answers=None, headers=None):
        return self.client.post(
            f"/api/reviews/{identifier}/reply",
            headers=headers or self.headers,
            json=dict(action=action, answers=answers or {}),
        )

    def test_scoping_and_single_decision(self):
        item = self.queue.create(self.owner, "mobile", "Codex CLI", self.operation)
        self.assertEqual(self.client.get("/api/reviews").status_code, 401)
        for headers in [self.other, self.restricted]:
            self.assertEqual(self.client.get("/api/reviews", headers=headers).json(), [])
            self.assertEqual(self.post(item, "allow", headers=headers).status_code, 404)
        payload = self.client.get("/api/reviews", headers=self.headers).json()[0]
        self.assertEqual(
            (payload["tool"], payload["project"], payload["kind"]), ("Codex CLI", "mobile", "permission")
        )
        self.assertIn("git status", payload["detail"])
        self.assertNotIn(self.owner, json.dumps(payload))
        self.assertEqual(self.post(item, "answer", {"0": ["1"]}).status_code, 422)
        self.assertEqual(self.post(item, "always").status_code, 422)
        self.assertEqual(self.post(item, "allow").status_code, 200)
        self.assertEqual(self.post(item, "deny").status_code, 409)
        self.assertEqual(self.queue.poll(item).action, "allow")
        self.assertEqual(self.queue.poll(item).action, "deny")
        self.assertEqual(self.client.get("/api/reviews", headers=self.headers).json(), [])
        receipt = self.client.get("/api/reviews?history=true", headers=self.headers).json()[0]
        self.assertEqual(receipt["state"], "received")
        self.assertNotIn("git status", json.dumps(receipt))

    def test_no_revival_or_stale_read_after_grant_changes(self):
        snapshot = self.store.authenticate(self.headers["Authorization"])
        waiting = self.queue.create(self.owner, "mobile", "Codex CLI", self.operation)
        sent = self.queue.create(self.owner, "mobile", "Codex CLI", self.operation)
        self.assertEqual(len(self.queue.items(snapshot)), 2)
        self.assertTrue(self.queue.present(self.owner))
        self.post(sent, "allow").raise_for_status()
        self.store.set_grants(self.owner, {"sessions"})
        self.assertEqual(self.queue.items(snapshot, history=True), [])
        self.assertFalse(self.queue.present(self.owner))
        self.store.set_grants(self.owner, {"sessions", "review"})
        self.assertEqual(self.queue.poll(sent).action, "deny")
        self.assertEqual(self.post(waiting, "allow").status_code, 409)
        self.assertEqual(self.queue.poll(waiting).action, "deny")
        with self.store.db() as db:
            rows = db.execute("SELECT state,reply,payload FROM reviews WHERE owner=?", (self.owner,))
            self.assertEqual([tuple(r) for r in rows], [("cancelled", None, None)] * 2)
        fresh = self.queue.create(self.owner, "mobile", "Codex CLI", self.operation)
        self.post(fresh, "allow").raise_for_status()
        self.store.revoke(self.owner)
        self.assertEqual(self.queue.items(snapshot, history=True), [])
        self.assertEqual(self.queue.poll(fresh).action, "deny")

    def running_job(self, action="resume"):
        seed = {
            "id": str(uuid.uuid4()), "thread": str(uuid.uuid4()), "prompt": "sample",
            "mode": "assisted", "project": "mobile",
        }
        jobs = self.app.state.engine.jobs
        ref = uuid.uuid4().hex
        jobs.insert(self.owner, seed, {"action": action, "ref": ref, "approval": True}, None)
        jobs.move(self.owner, seed["id"], ("waiting",), "running")
        return seed["id"], ref

    def test_resumed_review_stays_bound_to_the_exact_running_session(self):
        self.store.set_grants(self.owner, {"review", "resume", "sessions"})
        job, ref = self.running_job()
        other, other_ref = self.running_job()
        chat, chat_ref = self.running_job("chat")

        def create(task, session):
            return self.queue.create(self.owner, "mobile", "OMP", self.operation, job=task, ref=session)

        for task, session in [(job, other_ref), (other, ref), (job, None), (chat, chat_ref)]:
            with self.subTest(task=task, session=session), self.assertRaises(PermissionError):
                create(task, session)
        sent = create(job, ref)
        pending = create(job, ref)
        independent = create(other, other_ref)
        self.post(sent, "allow").raise_for_status()
        with self.store.db() as db:
            db.execute("UPDATE jobs SET ref=? WHERE owner=? AND id=?", (uuid.uuid4().hex, self.owner, job))
        visible = self.client.get("/api/reviews", headers=self.headers).json()
        self.assertEqual([item["id"] for item in visible], [independent])
        self.assertEqual(self.post(pending, "allow").status_code, 409)
        self.assertEqual(self.queue.poll(sent).action, "deny")
        self.queue.cleanup()
        self.assertEqual(self.queue.poll(pending).action, "deny")
        self.post(independent, "allow").raise_for_status()
        self.assertEqual(self.queue.poll(independent).action, "allow")

    def test_withdrawal_does_not_cancel_unrelated_reviews(self):
        all_grants = {"review", "resume", "sessions"}
        self.store.set_grants(self.owner, all_grants)
        job, ref = self.running_job()
        desktop = self.queue.create(self.owner, "mobile", "Codex CLI", self.operation)
        resumed = self.queue.create(self.owner, "mobile", "OMP", self.operation, job=job, ref=ref)
        self.store.set_grants(self.owner, all_grants | {"files"})
        self.assertEqual(len(self.client.get("/api/reviews", headers=self.headers).json()), 2)
        self.post(resumed, "allow").raise_for_status()
        self.store.set_grants(self.owner, {"sessions", "review"})
        self.store.set_grants(self.owner, all_grants)
        self.assertEqual(self.queue.poll(resumed).action, "deny")
        self.post(desktop, "allow").raise_for_status()
        self.assertEqual(self.queue.poll(desktop).action, "allow")
        self.assertEqual(self.queue.poll(desktop).action, "deny")

    def test_targeted_receipts_remain_scoped_and_omit_content(self):
        def fetch(key, headers=None):
            return self.client.get(
                "/api/reviews", params={"identifier": key, "history": "true"}, headers=headers or self.headers
            )

        item = self.queue.create(self.owner, "mobile", "OMP", self.operation)
        self.assertEqual(fetch("bad").status_code, 422)
        self.assertEqual(fetch(item, self.other).json(), [])
        self.assertEqual(fetch(item, self.restricted).json(), [])
        self.assertIn("git status", fetch(item).json()[0]["detail"])
        self.assertFalse(self.queue.present(self.owner))
        self.post(item, "allow").raise_for_status()
        sent, = fetch(item).json()
        self.assertEqual((sent["state"], sent["decision"], sent["detail"]), ("sent", "allow", ""))
        self.assertEqual(self.queue.poll(item).action, "allow")
        # A notification can be opened after the history page has moved on.
        for _ in range(81):
            self.queue.cancel(self.queue.create(self.owner, "mobile", "OMP", self.operation))
        page = self.client.get("/api/reviews?history=true", headers=self.headers).json()
        self.assertNotIn(item, [r["id"] for r in page])
        receipt, = fetch(item).json()
        self.assertEqual((receipt["id"], receipt["state"], receipt["decision"]), (item, "received", "allow"))
        self.assertNotIn("git status", json.dumps(receipt))
        self.assertNotIn("reply", receipt)
        self.assertEqual(fetch(item, self.other).json(), [])
        stale = self.queue.create(self.owner, "mobile", "OMP", self.operation)
        self.post(stale, "allow").raise_for_status()
        with self.store.db() as db:
            db.execute("UPDATE reviews SET heartbeat=0 WHERE id=?", (stale,))
        self.assertEqual(fetch(stale).json()[0]["state"], "expired")
        self.assertEqual(self.queue.poll(stale).action, "deny")

    def test_questions_only_allow_verified_options_and_matching_ids(self):
        prompt = Prompt(
            kind="question",
            title="发布到哪里？",
            questions=[
                Question(id="target", text="环境", choices=[{"label": "开发"}, {"label": "预览"}]),
                Question(id="version", text="版本", allowText=True),
            ],
        )
        item = self.queue.create(self.owner, "mobile", "Codex App", prompt)
        self.assertEqual(self.post(item, "allow").status_code, 422)
        for answers in (
            {"version": ["4"]},
            {"target": ["上线"], "version": ["4"]},
            {"target": ["开发", "预览"], "version": ["4"]},
            {"target": ["开发"], "version": [" "]},
            {"target": ["开发"], "version": ["token=confidential"]},
        ):
            self.assertEqual(self.post(item, "answer", answers).status_code, 422)
        answers = {"target": ["开发"], "version": ["4"]}
        self.assertEqual(self.post(item, "answer", answers).status_code, 200)
        self.assertEqual(self.queue.poll(item).answers, answers)
        with self.store.db() as db:
            row = db.execute("SELECT reply,payload FROM reviews WHERE id=?", (item,)).fetchone()
            self.assertEqual(tuple(row), (None, None))

    def test_dead_bridge_timeout_cancellation_and_revoke(self):
        for reason in ["heartbeat", "expires", "cancel", "revoke"]:
            item = self.queue.create(self.owner, "mobile", "OMP", self.operation)
            if reason == "cancel":
                self.queue.cancel(item)
            elif reason == "revoke":
                self.post(item, "allow").raise_for_status()
                self.store.set_grants(self.owner, {"sessions"})
            else:
                with self.store.db() as db:
                    db.execute(f"UPDATE reviews SET {reason}=? WHERE id=?", (time.time() - 60, item))
            self.assertIn(self.post(item, "allow").status_code, (404, 409))
            self.assertEqual(self.queue.poll(item).action, "deny")
        with self.assertRaises(PermissionError):
            self.queue.create(self.owner, "mobile", "OMP", self.operation)

    def test_fail_closed_sensitive_and_ambiguous_events(self):
        for value in ["password=secret", "git status\u202e", "--token private", "a" * 17000, ""]:
            with self.assertRaises(ValidationError):
                permission("Bash", {"command": value})
        with self.assertRaises(ValueError):
            claude_questions({"questions": [{"question": "私人回答", "isSecret": True}]})
        with self.assertRaises(ValueError):
            claude_questions({"questions": [{"question": "重复"}, {"question": "重复"}]})
        with self.assertRaises(PermissionError):
            self.queue.create(self.read, "mobile", "Claude Code", self.operation)

    def test_parent_redirect_neither_routes_prompts_nor_installs_project_hooks(self):
        parent = self.project.parent
        parent.rename(self.root / "original")
        other = self.root / "elsewhere"
        (other / "app").mkdir(parents=True)
        parent.symlink_to(other, target_is_directory=True)
        self.assertIsNone(authorized_project(self.settings, str(self.project)))
        with self.assertRaisesRegex(ValueError, "authorized project"):
            manage(self.store, self.settings, "mobile", self.owner)
        self.assertEqual(list((other / "app").iterdir()), [])

    def test_local_project_installer_without_side_effects_on_siblings(self):
        self.settings.initialize(self.root)
        sibling = self.project.parent / "sibling"
        sibling.mkdir()
        manage(self.store, self.settings, "mobile", self.owner)
        for name in (CODEX, CLAUDE):
            path = self.project / name
            self.assertTrue(path.is_file())
            self.assertFalse((sibling / name).exists())
            self.assertNotIn(self.owner, path.read_text())
        command = json.loads((self.project / CODEX).read_text())["hooks"]["PermissionRequest"][0][
            "hooks"
        ][0]["command"]
        data = dict(
            hook_event_name="PermissionRequest",
            tool_name="Bash",
            tool_input=dict(command="git status"),
            session_id=str(uuid.uuid4()),
            cwd=str(self.project),
        )

        def invoke():
            return subprocess.run(
                shlex.split(command),
                input=json.dumps(data),
                text=True,
                capture_output=True,
                cwd=self.project,
                timeout=8,
                check=True,
            )

        # Before the phone is online the computer keeps the original prompt.
        self.assertEqual(json.loads(invoke().stdout), {})
        self.client.get("/api/reviews", headers=self.headers).raise_for_status()
        data["cwd"] = str(sibling)
        self.assertEqual(json.loads(invoke().stdout), {})
        data["cwd"] = str(self.project)
        with subprocess.Popen(
            shlex.split(command),
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            cwd=self.project,
        ) as proc:
            try:
                proc.stdin.write(json.dumps(data))
                proc.stdin.close()
                for _ in range(100):
                    pending = self.client.get("/api/reviews", headers=self.headers).json()
                    if pending:
                        break
                    time.sleep(0.05)
                self.assertEqual(len(pending), 1)
                self.assertEqual(pending[0]["project"], "mobile")
                self.post(pending[0]["id"], "deny").raise_for_status()
                self.assertEqual(proc.wait(8), 0)
                self.assertEqual(
                    json.loads(proc.stdout.read())["hookSpecificOutput"]["decision"]["behavior"], "deny"
                )
            finally:
                if proc.poll() is None:
                    proc.kill()
        with self.assertRaises(ValueError):
            manage(self.store, self.settings, "mobile", self.owner)
        manage(self.store, self.settings, "mobile", self.owner, remove=True)
        self.assertFalse((self.project / CODEX).exists())
        self.assertFalse((self.project / CLAUDE).exists())
        with self.assertRaises(PermissionError):
            self.queue.create(self.owner, "mobile", "Codex CLI", self.operation)

    def test_installer_preserves_existing_local_files(self):
        self.settings.initialize(self.root)
        path = self.project / CLAUDE
        path.parent.mkdir()
        path.write_text("existing")
        with self.assertRaises(ValueError):
            manage(self.store, self.settings, "mobile", self.owner)
        self.assertEqual(path.read_text(), "existing")
        self.assertFalse((self.project / CODEX).exists())
        with self.assertRaises(PermissionError):
            self.queue.create(self.owner, "work", "Codex App", self.operation)

    def test_hook_round_trip_real_database(self):
        base = dict(
            cwd=str(self.project),
            session_id=str(uuid.uuid4()),
            hook_event_name="PermissionRequest",
            tool_name="Bash",
            tool_input={"command": "git status"},
        )

        async def run():
            async def call(event, tool, action, answers=None):
                task = asyncio.create_task(handle(self.store, self.settings, self.owner, tool, event))
                try:
                    await asyncio.sleep(0.03)
                    rows = self.client.get("/api/reviews", headers=self.headers).json()
                    self.assertEqual(len(rows), 1)
                    self.assertEqual(rows[0]["project"], "mobile")
                    self.post(rows[0]["id"], action, answers).raise_for_status()
                    return (await asyncio.wait_for(task, 2))["hookSpecificOutput"]
                finally:
                    task.cancel()
                    await asyncio.gather(task, return_exceptions=True)

            out = await call(base, "Codex CLI", "allow")
            self.assertEqual(out["decision"], {"behavior": "allow"})
            out = await call(base, "Codex App", "deny")
            self.assertEqual(out["decision"], {"behavior": "deny"})
            questions = [
                dict(
                    question="选择平台",
                    header="平台",
                    options=[dict(label="Mac"), dict(label="iOS")],
                    multiSelect=True,
                )
            ]
            event = {
                **base,
                "hook_event_name": "PreToolUse",
                "tool_name": "AskUserQuestion",
                "tool_input": dict(questions=questions),
            }
            out = await call(event, "Claude Code", "answer", {"0": ["Mac", "iOS"]})
            self.assertEqual(
                out["updatedInput"], dict(questions=questions, answers={"选择平台": "Mac, iOS"})
            )
            for extra in (dict(cwd=str(self.root)), dict(hook_event_name="PostToolUse"), dict(cwd=".")):
                result = await handle(
                    self.store, self.settings, self.owner, "Claude Code", {**base, **extra}
                )
                self.assertEqual(result, {})

        asyncio.run(run())
