import asyncio
import json
import os
import sys
import time
import unittest
import uuid
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from tempfile import TemporaryDirectory
from threading import Barrier
from unittest.mock import AsyncMock, patch

from fastapi.testclient import TestClient

from device import execution
from device.api import create_app
from device.config import Settings
from device.identity import Store
from device.sessions import scan
from device.tasks import Submission


def request(**options):
    return dict({"id": str(uuid.uuid4()), "thread": str(uuid.uuid4()), "prompt": "hello"}, **options)


class TaskTests(unittest.TestCase):
    def setUp(self):
        self.temp = TemporaryDirectory()
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name).resolve()
        self.settings = Settings(
            directory=self.root / "files",
            gateway=self.root / "stub.json",
            projects={"test": self.root},
            resume=True,
        )
        self.source = self.root / "omp"
        self.source.mkdir()
        self.enterContext(patch("device.catalog.roots", return_value={"OMP": self.source}))
        self.chat = self.enterContext(
            patch("device.execution.chat", new_callable=AsyncMock, return_value=("reply", 4))
        )
        self.app = create_app(self.root, self.settings)
        self.client = self.enterContext(TestClient(self.app))
        self.owner, self.client.headers["Authorization"] = self.login("chat", "sessions", "resume")

    def login(self, *grants):
        store = self.app.state.store
        invite = store.invite(self.settings, grants)
        client = store.enroll(invite["code"], "test")
        return client["id"], "Bearer " + client["token"]

    def submit(self, **kw):
        response = self.client.post("/api/tasks", json=request(**kw))
        self.assertEqual(response.status_code, 200, response.text)
        return response.json()

    def wait(self, job, expected="completed"):
        for _ in range(150):
            result = self.client.get("/api/tasks/" + job["id"]).json()
            if result["state"] == expected:
                return result
            time.sleep(0.02)
        self.fail(f"Expected {expected}, received {result['state']}: {result.get('error')}")

    def test_deduplication_isolation_and_reconnect(self):
        body = request()
        job = self.submit(**body)
        completed = self.wait(job)
        self.assertEqual(completed["result"], "reply")
        self.assertEqual(completed["tokens"], 4)
        self.assertEqual(self.submit(**body), completed)
        self.chat.assert_awaited_once()
        response = self.client.post("/api/tasks", json={**body, "prompt": "unrelated"})
        self.assertEqual(response.status_code, 409)
        events = self.client.get("/api/events").json()
        self.assertEqual([e["kind"] for e in events], ["queued", "running", "completed"])
        self.assertEqual(
            self.client.get("/api/events?after=" + str(events[0]["seq"])).json(), events[1:]
        )
        with TestClient(create_app(self.root, self.settings)) as mobile:
            mobile.headers["Authorization"] = self.client.headers["Authorization"]
            self.assertEqual(mobile.get("/api/tasks?thread=" + job["thread"]).json(), [completed])
            _, mobile.headers["Authorization"] = self.login("chat")
            self.assertEqual(mobile.get("/api/tasks").json(), [])
            self.assertEqual(mobile.get("/api/tasks/" + job["id"]).status_code, 404)
            self.assertEqual(mobile.post(f"/api/tasks/{job['id']}/cancel", json={}).status_code, 404)

    def test_downgrade_blocks_past_results_replay_and_controls(self):
        self.settings.directory.mkdir(mode=0o700, exist_ok=True)
        body = request(prompt="private question")
        job = self.wait(self.submit(**body))
        path = "/api/tasks/" + job["id"]
        pending = self.submit(mode="assisted")
        self.app.state.store.set_grants(self.owner, {"files"})
        for url in ("/api/tasks", "/api/tasks?thread=" + body["thread"], "/api/events"):
            self.assertEqual(self.client.get(url).json(), [])
        for response in [
            self.client.get(path),
            self.client.post("/api/tasks", json=body),
            self.client.post("/api/tasks", json=dict(body, prompt="changed")),
            self.client.post(path + "/cancel", json={}),
            self.client.post("/api/tasks/" + pending["id"] + "/approve", json={}),
        ]:
            self.assertEqual(response.status_code, 403)
            self.assertNotIn("private question", response.text)
            self.assertNotIn("reply", response.text)
        self.assertEqual(self.client.get("/api/files").status_code, 200)
        self.app.state.store.set_grants(self.owner, {"chat"})
        self.assertEqual(self.submit(**body), job)
        self.chat.assert_awaited_once()

    def test_history_filters_actions_before_pagination_and_confines_events(self):
        chat = self.wait(self.submit())
        jobs = self.app.state.engine.jobs
        newer = request(prompt="project secret", mode="assisted")
        jobs.insert(self.owner, newer, dict(action="resume", approval=True), None)
        self.assertEqual(self.client.get("/api/tasks?limit=1").json()[0]["id"], newer["id"])
        for grants, shown, hidden in [
            ({"sessions", "chat"}, chat, newer),
            ({"sessions", "resume"}, newer, chat),
        ]:
            self.app.state.store.set_grants(self.owner, grants)
            self.assertEqual(
                [v["id"] for v in self.client.get("/api/tasks?limit=1").json()], [shown["id"]]
            )
            self.assertEqual(self.client.get("/api/tasks?thread=" + hidden["thread"]).json(), [])
            self.assertEqual({e["item"] for e in self.client.get("/api/events").json()}, {shown["id"]})
            self.assertEqual(self.client.get("/api/tasks/" + hidden["id"]).status_code, 403)
        self.settings.resume = False
        self.assertEqual(self.client.get("/api/tasks").json(), [])
        self.assertEqual(self.client.get("/api/events").json(), [])
        self.assertEqual(self.client.get("/api/tasks/" + newer["id"]).status_code, 403)

    def test_withdrawal_while_planning_cannot_queue_an_operation(self):
        async def plan(*args):
            self.app.state.store.set_grants(self.owner, {"files"})
            return dict(action="chat", approval=False)

        with patch("device.execution.ruby", side_effect=plan):
            response = self.client.post("/api/tasks", json=request())
        self.assertEqual(response.status_code, 403)
        self.assertEqual(self.app.state.engine.jobs.pending(self.owner), [])
        self.app.state.store.set_grants(self.owner, {"chat"})
        self.assertEqual(self.client.get("/api/tasks").json(), [])
        self.chat.assert_not_called()

    def test_public_steps_are_bounded_and_scoped(self):
        async def outline(_settings, _client, _thread, _prompt, progress, activity, context):
            activity("approach", "Use the published prices.")
            activity("approach", "Use the published prices.")
            activity("plan", "password=fixture")
            activity("internal", "hidden")
            activity("command", "never persist arguments")
            for _ in range(30):
                activity("edit")
                activity("read")
            progress("partial")
            return "answer", 2

        self.chat.side_effect = outline
        result = self.wait(self.submit())
        self.assertEqual(result["result"], "answer")
        steps = result["steps"]
        self.assertEqual(len(steps), 24)
        self.assertEqual(steps[0]["detail"], "Use the published prices.")
        self.assertEqual(steps[1]["kind"], "command")
        self.assertTrue(all(s["detail"] is None for s in steps[1:]))
        path = "/api/tasks?thread=" + result["thread"]
        self.assertEqual(self.client.get(path).json()[0]["steps"], steps)
        self.assertNotIn("steps", self.client.get("/api/tasks").json()[0])
        _, self.client.headers["Authorization"] = self.login("chat")
        self.assertEqual(self.client.get(path).json(), [])

    def test_route_is_not_authorization(self):
        candidate = dict(
            ref="f" * 32, tool="Codex CLI", state="idle", project="project", updated=40, resumable=True
        )
        _, self.client.headers["Authorization"] = self.login("sessions")
        reply = self.client.post("/api/route", json=dict(prompt="继续刚才的工作", sessions=[candidate]))
        self.assertEqual(reply.json().get("ref"), candidate["ref"])
        self.assertEqual(self.client.get("/api/tasks").json(), [])
        self.assertEqual(
            self.client.post("/api/tasks", json=request(ref=candidate["ref"])).status_code, 409
        )

    def test_busy_preview_identifies_a_candidate_but_cannot_grant_or_enqueue(self):
        candidate = dict(
            ref="b" * 32, tool="OMP", state="busy", project="example", updated=200, resumable=False
        )
        _, self.client.headers["Authorization"] = self.login("chat")

        def preview(*rows):
            return self.client.post("/api/route", json=dict(prompt="继续 OMP", sessions=rows))

        self.assertEqual(preview(candidate).json(), {"action": "blocked", "reason": "session_busy"})
        waiting = dict(candidate, canWaitForIdle=True)
        idle = dict(candidate, state="idle", updated=100, ref="a" * 32, resumable=True)
        self.assertEqual(
            preview(idle, waiting).json(),
            {"action": "blocked", "reason": "session_busy", "busyRef": candidate["ref"]},
        )
        self.assertEqual(
            preview(waiting, dict(idle, updated=199)).json(),
            {"action": "blocked", "reason": "ambiguous_session"},
        )
        self.assertEqual(preview(dict(waiting, canWaitForIdle="true")).status_code, 422)
        self.assertEqual(self.client.get("/api/tasks").json(), [])
        self.assertEqual(
            self.client.post("/api/tasks", json=request(ref=candidate["ref"])).status_code, 409
        )

    def test_decline_only_resolves_a_waiting_job(self):
        first = self.submit(mode="assisted")
        path = "/api/tasks/" + first["id"]
        _, other = self.login("chat")
        self.assertEqual(
            self.client.post(
                path + "/decline", headers={"Authorization": other}
            ).status_code,
            404,
        )
        self.assertEqual(self.client.get(path).json()["state"], "waiting")
        for action in ("decline", "decline", "approve"):
            self.assertEqual(
                self.client.post(path + "/" + action).json()["state"], "cancelled"
            )
        self.chat.assert_not_awaited()

        second = self.submit(mode="assisted")
        path = "/api/tasks/" + second["id"]
        with patch.object(self.app.state.engine, "schedule") as schedule:
            for action in ("approve", "approve", "decline"):
                self.assertEqual(
                    self.client.post(path + "/" + action).json()["state"], "queued"
                )
            schedule.assert_called_once_with(self.owner, second["id"])
            self.assertTrue(
                self.app.state.engine.jobs.move(
                    self.owner, second["id"], ("queued",), "running"
                )
            )
            self.assertEqual(
                self.client.post(path + "/decline").json()["state"], "running"
            )
            self.assertEqual(
                self.client.post(path + "/cancel").json()["state"], "cancelled"
            )

        finished = self.wait(self.submit())
        for action in ("decline", "approve"):
            self.assertEqual(
                self.client.post("/api/tasks/" + finished["id"] + "/" + action).json(),
                finished,
            )
        self.chat.assert_awaited_once()

    def test_approval_and_decline_race_has_one_winner(self):
        job = self.submit(mode="assisted")
        path = "/api/tasks/" + job["id"]
        start = Barrier(3, timeout=10)

        def decide(action):
            start.wait()
            return (
                self.client.post(path + "/" + action).raise_for_status().json()["state"]
            )

        with (
            patch.object(self.app.state.engine, "schedule") as schedule,
            ThreadPoolExecutor(3) as pool,
        ):
            outcomes = list(pool.map(decide, ["approve", "decline", "approve"]))
            final = self.client.get(path).json()["state"]
            self.assertIn(final, {"queued", "cancelled"})
            self.assertEqual(outcomes, [final] * 3)
            self.assertEqual(schedule.call_count, int(final == "queued"))
            self.assertEqual(
                [v["kind"] for v in self.client.get("/api/events").json()],
                ["waiting", final],
            )

    def test_regrant_never_revives_waiting_or_queued_work(self):
        store = Store(self.root)
        jobs = self.app.state.engine.jobs
        waiting = self.submit(mode="assisted")
        queued = self.submit(mode="assisted")
        resume = request(mode="assisted")
        jobs.insert(self.owner, resume, {"action": "resume", "approval": True}, None)
        other, _ = self.login("chat")
        jobs.insert(other, waiting, {"action": "chat", "approval": True}, None)
        with patch.object(self.app.state.engine, "schedule") as schedule:
            self.client.post(
                "/api/tasks/" + queued["id"] + "/approve"
            ).raise_for_status()
            store.set_grants(self.owner, {"sessions", "resume"})
            self.assertEqual(jobs.get(self.owner, resume["id"])["state"], "waiting")
            self.assertEqual(
                self.client.post(
                    "/api/tasks/" + waiting["id"] + "/decline"
                ).status_code,
                403,
            )
            store.set_grants(self.owner, {"chat", "sessions", "resume"})
            for job in [waiting, queued]:
                late = self.client.post("/api/tasks/" + job["id"] + "/approve").json()
                self.assertEqual(late["state"], "cancelled")
                self.assertEqual(late["error"], "withdrawn_before_start")
                self.assertFalse(
                    jobs.move(self.owner, job["id"], ("queued",), "running")
                )
            schedule.assert_called_once_with(self.owner, queued["id"])
        self.assertEqual(jobs.get(other, waiting["id"])["state"], "waiting")
        store.set_grants(self.owner, {"chat"})
        store.set_grants(self.owner, {"chat", "sessions", "resume"})
        self.assertEqual(jobs.get(self.owner, resume["id"])["state"], "cancelled")
        events = [
            v["item"]
            for v in self.client.get("/api/events").json()
            if v["kind"] == "cancelled"
        ]
        self.assertCountEqual(events, [waiting["id"], queued["id"], resume["id"]])
        store.revoke(other)
        self.assertEqual(jobs.get(other, waiting["id"])["state"], "cancelled")
        self.chat.assert_not_awaited()

    def test_assisted_custom_and_scope(self):
        waiting = self.submit(mode="assisted")
        self.assertEqual(waiting["state"], "waiting")
        busy = self.client.post("/api/tasks", json=request(thread=waiting["thread"]))
        self.assertEqual(busy.json()["detail"], "writer_busy")
        self.chat.assert_not_called()
        self.client.post(f"/api/tasks/{waiting['id']}/approve", json={}).raise_for_status()
        self.wait(waiting)
        self.wait(self.submit(mode="custom", automatic=["chat"]))
        guarded = self.submit(mode="custom", automatic=[])
        self.assertEqual(guarded["state"], "waiting")
        self.client.post(f"/api/tasks/{guarded['id']}/cancel", json={}).raise_for_status()
        self.wait(guarded, "cancelled")
        self.assertEqual(self.chat.await_count, 2)
        _, self.client.headers["Authorization"] = self.login("sessions")
        self.assertEqual(self.client.post("/api/tasks", json=request()).status_code, 403)

    def test_last_fragment_is_flushed_while_waiting_and_cleared_on_cancel(self):
        async def pause(settings, owner, thread, prompt, progress, *args):
            for message in ("开", "开始", "开始处理", "开始处理"):
                progress(message)
            await asyncio.sleep(20)

        self.chat.side_effect = pause
        jobs = self.app.state.engine.jobs
        with patch.object(jobs, "progress", wraps=jobs.progress) as saved:
            path = "/api/tasks/" + self.submit()["id"]
            deadline = time.monotonic() + 5
            while time.monotonic() < deadline:
                current = self.client.get(path).json()
                if current["result"] == "开始处理":
                    break
                time.sleep(0.03)
            self.assertEqual(current["state"], "running")
            self.assertEqual(current["result"], "开始处理")
            self.assertEqual([call.args[-1] for call in saved.call_args_list], ["开", "开始处理"])
            stopped = self.client.post(path + "/cancel", json={}).json()
            self.assertEqual(stopped["state"], "cancelled")
            self.assertIsNone(stopped["result"])

    def test_pending_fragment_never_replaces_or_rewrites_a_final_answer(self):
        async def finish(settings, owner, thread, prompt, progress, *args):
            progress("draft")
            progress("stale")
            return "final", 0

        self.chat.side_effect = finish
        jobs = self.app.state.engine.jobs
        with patch.object(jobs, "progress", wraps=jobs.progress) as saved:
            job = self.wait(self.submit())
            self.assertEqual(job["result"], "final")
            time.sleep(0.85)
            saved.assert_called_once_with(self.owner, job["id"], "draft")
            self.assertEqual(self.client.get("/api/tasks/" + job["id"]).json(), job)

    def test_cancel_on_revoke(self):
        async def slow(*args):
            await asyncio.sleep(60)

        self.chat.side_effect = slow
        job = self.submit()
        self.wait(job, "running")
        self.assertEqual(self.client.delete("/api/pair").status_code, 204)
        saved = self.app.state.engine.jobs.get(self.owner, job["id"])
        self.assertEqual(saved["state"], "cancelled")
        self.assertEqual(self.client.get("/api/tasks").status_code, 401)

    def test_recover_interrupted_without_replaying(self):
        jobs = self.app.state.engine.jobs
        body = Submission(**request()).model_dump(mode="json")
        jobs.insert(self.owner, body, dict(action="chat", approval=False), None)
        jobs.move(self.owner, body["id"], ("queued",), "running")
        with TestClient(create_app(self.root, self.settings)) as mobile:
            mobile.headers["Authorization"] = self.client.headers["Authorization"]
            (record,) = mobile.get("/api/tasks").json()
            self.assertEqual(record["state"], "interrupted")
            self.assertEqual(record["error"], "check_before_retry")
            self.chat.assert_not_called()

    def test_bounded_errors(self):
        self.chat.side_effect = RuntimeError("private secret")
        failure = self.wait(self.submit(), "failed")
        self.assertNotIn("private secret", json.dumps(failure))
        self.assertEqual(failure["error"], "execution_failed")
        self.assertEqual(
            self.client.post("/api/tasks", json=request(prompt="继续 OMP 任务")).json()["detail"],
            "session_missing",
        )
        self.assertEqual(self.client.post("/api/tasks", json=request(project="other")).status_code, 403)

    def test_fresh_session_preview_observes_a_turn_started_during_the_cache_window(self):
        path = self.source / "handoff.jsonl"
        path.write_text(
            json.dumps({"type": "session", "id": "omp-writing", "cwd": str(self.root)})
            + '\n{"type":"message","message":{"role":"assistant","stopReason":"stop"}}\n'
        )
        os.utime(path, (time.time() - 60,) * 2)
        with patch("device.sessions.agent_command", return_value=sys.executable):
            (original,) = self.client.get("/api/sessions").json()["sessions"]
            self.assertTrue(original["resumable"])
            with path.open("a") as output:
                output.write('{"type":"message","message":{"role":"user","content":"not public"}}\n')
            with patch("device.sessions.scan", wraps=scan) as refresh:
                (latest,) = self.client.get("/api/sessions?fresh=true").json()["sessions"]
                refresh.assert_called_once()
                self.assertEqual((latest["ref"], latest["state"]), (original["ref"], "busy"))
                self.assertFalse(latest["resumable"])
                self.assertNotIn("not public", str(latest))
                self.assertEqual(self.client.get("/api/sessions").json()["sessions"], [latest])
                refresh.assert_called_once()
                _, self.client.headers["Authorization"] = self.login("chat")
                self.assertEqual(self.client.get("/api/sessions?fresh=true").status_code, 403)
                refresh.assert_called_once()

    def test_torn_tail_never_starts_even_with_matching_timestamp(self):
        path = self.source / "writing.jsonl"
        path.write_text(
            json.dumps(dict(type="session", id="omp-writing", cwd=str(self.root)))
            + '\n{"type":"message","message":{"role":"assistant","stopReason":"stop"}}\n'
        )
        os.utime(path, (time.time() - 60,) * 2)
        with patch("device.sessions.agent_command", return_value=sys.executable):
            (entry,) = self.client.get("/api/sessions").json()["sessions"]
            self.assertTrue(entry["resumable"])
            original = path.stat()
            with path.open("ab") as output:
                output.write(b'{"type":"message","message":')
            os.utime(path, ns=(original.st_atime_ns, original.st_mtime_ns))
            task = request(ref=entry["ref"], project="test", sessionUpdated=entry["updated"])
            with patch("device.tasks.Engine.schedule") as start:
                refused = self.client.post("/api/tasks", json=task)
                self.assertEqual((refused.status_code, refused.json()["detail"]), (409, "read_only"))
                self.assertEqual(self.client.get("/api/tasks").json(), [])
                start.assert_not_called()

    def test_direct_handoff_rechecks_even_a_warm_catalog_and_preserves_retries(self):
        path = self.source / "handoff.jsonl"
        path.write_text(
            json.dumps(dict(type="session", id="omp-handoff", cwd=str(self.root)))
            + '\n{"type":"message","message":{"role":"assistant","stopReason":"stop"}}\n'
        )
        initial = time.time() - 120
        os.utime(path, (initial,) * 2)
        with patch("device.sessions.shutil.which", return_value=sys.executable):
            self.assertTrue(self.client.get("/api/status").json()["sessionVersionCheck"])
            (entry,) = self.client.get("/api/sessions").json()["sessions"]
            task = request(
                ref=entry["ref"], project="test", sessionUpdated=entry["updated"], mode="assisted"
            )
            os.utime(path, (initial + 10,) * 2)
            rejected = self.client.post("/api/tasks", json=task)
            self.assertEqual((rejected.status_code, rejected.json()["detail"]), (409, "session_changed"))
            self.assertEqual(self.client.get("/api/tasks").json(), [])
            task["sessionUpdated"] = path.stat().st_mtime
            waiting = self.submit(**task)
            self.assertEqual((waiting["state"], waiting["ref"]), ("waiting", entry["ref"]))
            os.utime(path, (initial + 30,) * 2)
            self.assertEqual(self.submit(**task), waiting)
            task["sessionUpdated"] = path.stat().st_mtime
            self.assertEqual(self.client.post("/api/tasks", json=task).status_code, 409)
            self.assertEqual(len(self.client.get("/api/tasks").json()), 1)
            self.chat.assert_not_called()

    def test_direct_handoff_requires_exact_writable_target_and_numeric_revision(self):
        task = request(project="test", ref="1" * 32, sessionUpdated=1)
        for change in (
            dict(project=None), dict(ref=None), dict(intent="chat"),
            dict(sessionUpdated=True), dict(sessionUpdated=-1), dict(sessionUpdated="1"),
        ):
            self.assertEqual(self.client.post("/api/tasks", json={**task, **change}).status_code, 422)
        _, self.client.headers["Authorization"] = self.login("sessions")
        self.assertFalse(self.client.get("/api/status").json()["sessionVersionCheck"])
        self.assertEqual(self.client.post("/api/tasks", json=task).status_code, 403)
        self.chat.assert_not_called()

    def test_resume_and_no_overwrite(self):
        path = self.source / "a.jsonl"
        path.write_text(
            "\n".join(
                map(
                    json.dumps,
                    [
                        dict(type="session", id="omp-test", cwd=str(self.root)),
                        dict(type="message", message=dict(role="assistant", stopReason="stop")),
                    ],
                )
            )
            + "\n"
        )
        os.utime(path, (time.time() - 60,) * 2)
        with (
            patch("device.sessions.shutil.which", return_value=sys.executable),
            patch(
                "device.execution.resume", new_callable=AsyncMock, return_value=("ok", None)
            ) as invoke,
        ):
            job = self.wait(self.submit(prompt="继续 OMP 任务"))
            self.assertEqual(job["action"], "resume")
            self.assertEqual(invoke.await_args.args[0].identifier, "omp-test")
            waiting = self.submit(prompt="继续 OMP", mode="assisted")
            path.write_text(path.read_text() + '{"type":"message","message":{"role":"user"}}\n')
            self.client.post(f"/api/tasks/{waiting['id']}/approve", json={}).raise_for_status()
            self.assertEqual(self.wait(waiting, "failed")["error"], "session_changed")
            invoke.assert_awaited_once()


class CommandTests(unittest.IsolatedAsyncioTestCase):
    @unittest.skipUnless(os.name == "posix", "POSIX process groups")
    async def test_exit_during_signal_does_not_mask_output_limit(self):
        with patch("device.execution.os.killpg", side_effect=PermissionError) as signal_group:
            with self.assertRaisesRegex(execution.ExecutionError, "output_limit"):
                await execution.command(
                    [sys.executable, "-c", "import time;print('x'*1000, flush=True);time.sleep(.05)"],
                    b"",
                    limit=10,
                )
            signal_group.assert_called_once()

    async def test_input_and_limits(self):
        out = await execution.command(
            [sys.executable, "-c", "import sys;print(sys.stdin.read())"], "中文 $()".encode()
        )
        self.assertEqual(out.decode().strip(), "中文 $()")
        with self.assertRaisesRegex(execution.ExecutionError, "output_limit"):
            await execution.command([sys.executable, "-c", "print('x'*1000)"], b"", limit=10)
        with self.assertRaises(TimeoutError):
            await execution.command(
                [sys.executable, "-c", "import time;time.sleep(10)"], b"", timeout=0.2
            )
