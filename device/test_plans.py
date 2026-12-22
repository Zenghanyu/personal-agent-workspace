import asyncio
import secrets
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

from fastapi import HTTPException
from fastapi.testclient import TestClient

from device.api import create_app
from device.config import Settings
from device.plan_worker import Hold
from device.plans import Pulse, lane, pairing, sha
from device.tasks import Submission
from device.test_cache import pair


def uid():
    return str(uuid.uuid4())


def graph(targets, parents):
    plan = dict(id=uid(), title="Two branches", steps=[])
    tokens = []
    for target, indices in zip(targets, parents, strict=True):
        token = secrets.token_hex(32)
        tokens.append(token)
        step = uid()
        plan["steps"].append(
            dict(
                id=step,
                target=target,
                tool="OpenClaw",
                project=None,
                lane=lane(None, step),
                proof=sha(token),
                after=[plan["steps"][n]["id"] for n in indices],
            )
        )
    return plan, tokens


def hold(plan, index, coordinator, secret, expiry, mode="autonomous"):
    step = plan["steps"][index]
    return dict(
        plan=plan["id"],
        tool=step["tool"],
        coordinator=coordinator,
        token=secret,
        expires=expiry,
        task=dict(
            id=step["id"], thread=step["id"], intent="chat", mode=mode, prompt=f"sample task {index}"
        ),
    )


class PlanTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory()))
        self.config = Settings(
            name="Plan QA", role="host", directory=self.root / "files", gateway=self.root / "gateway"
        )
        self.app = create_app(self.root, self.config)
        self.board = self.app.state.board
        self.owner, auth = pair(self.app, ["chat"])
        self.other, other = pair(self.app, ["chat"])
        self.client = TestClient(self.app, headers=auth)
        self.stranger = TestClient(self.app, headers=other)
        self.target = pairing(self.config, self.owner)
        self.plan, self.secrets = graph([self.target] * 3, [[], [], [0, 1]])

    def create(self):
        res = self.client.post("/api/plans", json=self.plan)
        self.assertEqual(res.status_code, 200, res.text)
        return res.json()

    @property
    def endpoint(self):
        return "/api/plans/" + self.plan["id"]

    def control(self, operation, **options):
        res = self.client.post(self.endpoint + "/control", json=dict(operation=operation, **options))
        self.assertEqual(res.status_code, 200, res.text)
        return res.json()

    def pulse(self, index, state="ready", attempt=1, issue=None, **flags):
        step = self.plan["steps"][index]
        report = {k: step[k] for k in ("target", "lane", "tool", "project")}
        req = Pulse(
            plan=self.plan["id"],
            step=step["id"],
            attempt=attempt,
            state=state,
            issue=issue,
            **report,
            **flags,
        )
        return self.board.pulse(self.secrets[index], req).order

    def test_one_step_only_with_trigger_and_legacy_list_compatibility(self):
        self.plan, self.secrets = graph([self.target], [[]])
        self.assertEqual(self.client.post("/api/plans", json=self.plan).status_code, 422)
        self.plan["steps"][0]["waitForIdle"] = True
        self.assertEqual(self.client.post("/api/plans", json=self.plan).status_code, 422)
        self.plan["steps"][0].pop("waitForIdle")
        self.plan["startAt"] = int(time.time()) + 300
        self.create()
        self.assertEqual(self.client.get("/api/plans").json(), [])
        self.assertEqual(self.client.get("/api/plans?single=true").json()[0]["id"], self.plan["id"])

    def test_predecessor_owner_registration_cancel_and_mismatched_worker(self):
        parent = self.create()["id"]
        previous = self.endpoint
        child, tokens = graph([self.target], [[]])
        child["afterPlan"] = child["id"]
        self.assertEqual(self.client.post("/api/plans", json=child).status_code, 422)
        child["afterPlan"] = parent
        self.assertEqual(self.client.post("/api/plans", json=child).status_code, 409)
        self.control("start")
        self.assertEqual(self.stranger.post("/api/plans", json=child).status_code, 404)
        self.plan, self.secrets = child, tokens
        self.assertEqual(self.create()["afterPlan"], parent)
        self.control("start")
        with self.assertRaises(HTTPException):
            self.pulse(0)
        self.assertEqual(self.pulse(0, afterPlan=parent), "hold")
        self.assertEqual(
            self.client.post(previous + "/control", json={"operation": "cancel"}).status_code, 200
        )
        self.assertEqual(self.pulse(0, afterPlan=parent), "discard")
        self.assertEqual(self.client.get(self.endpoint).json()["phase"], "cancelled")

    def test_predecessor_retry_schedule_restart_and_pause_all_gate_execution(self):
        parent = self.create()["id"]
        self.control("start")
        for i in range(3):
            self.pulse(i)
        self.assertEqual(self.pulse(0), "start")
        self.pulse(0, "failed")
        parent_plan, parent_tokens = self.plan, self.secrets
        child, tokens = graph([self.target], [[]])
        child.update(afterPlan=parent, startAt=int(time.time()) + 900)
        self.plan, self.secrets = child, tokens
        self.create()
        self.control("start")
        self.assertEqual(self.pulse(0, afterPlan=parent), "hold")
        with patch("device.plans.time.time", return_value=child["startAt"] + 1):
            self.assertEqual(self.pulse(0, afterPlan=parent), "hold")
        self.plan, self.secrets = parent_plan, parent_tokens
        self.control("retry", step=parent_plan["steps"][0]["id"], attempt=1)
        self.assertEqual(self.pulse(0, "failed"), "start")
        self.pulse(0, "completed", attempt=2)
        self.pulse(0, "failed")
        for i in [1, 2]:
            self.assertEqual(self.pulse(i), "start")
            self.pulse(i, "completed")
            self.pulse(i, "completed")
        self.plan, self.secrets = child, tokens
        self.board = create_app(self.root, self.config).state.board
        self.assertTrue(self.client.get(self.endpoint).json()["previousCompleted"])
        self.assertEqual(self.pulse(0, afterPlan=parent), "hold")
        self.control("pause")
        with patch("device.plans.time.time", return_value=child["startAt"] + 1):
            self.assertEqual(self.pulse(0, afterPlan=parent), "hold")
            self.control("resume")
            self.assertEqual(self.pulse(0, afterPlan=parent), "start")
            self.assertEqual(self.pulse(0, "completed", afterPlan=parent), "discard")
            self.assertEqual(self.pulse(0, afterPlan=parent), "discard")

    def test_busy_step_releases_slot_after_a_start_race(self):
        self.plan, self.secrets = graph([self.target] * 5, [[]] * 5)
        self.plan["steps"][0].update(tool="OMP", project="QA", waitForIdle=True)
        self.create()
        self.control("start")
        with self.assertRaises(HTTPException):
            self.pulse(0)
        self.assertEqual(self.pulse(0, idleReady=False), "hold")
        for i in range(1, 4):
            self.assertEqual(self.pulse(i), "hold")
        self.assertEqual(self.pulse(4), "start")
        self.assertEqual(self.pulse(0, idleReady=True), "start")
        for i in (1, 2):
            self.assertEqual(self.pulse(i), "start")
        self.assertEqual(self.pulse(3), "hold")
        self.assertEqual(self.pulse(0, idleReady=False), "hold")
        self.assertTrue(self.client.get(self.endpoint).json()["steps"][0]["waitingForIdle"])
        self.assertEqual(self.pulse(3), "start")
        self.assertEqual(self.pulse(0, idleReady=True), "hold")
        self.assertEqual(self.pulse(1, "completed"), "discard")
        self.assertEqual(self.pulse(0, idleReady=True), "start")

    def test_expired_parent_cannot_release_a_longer_lived_child(self):
        self.plan["hours"] = 1
        parent = self.create()
        self.control("start")
        for i in range(3):
            self.pulse(i)
        self.plan, self.secrets = graph([self.target], [[]])
        self.plan["afterPlan"] = parent["id"]
        self.create()
        self.control("start")
        self.assertEqual(self.pulse(0, afterPlan=parent["id"]), "hold")
        with patch("device.plans.time.time", return_value=parent["expires"] + 10):
            self.assertEqual(self.pulse(0, afterPlan=parent["id"]), "discard")
            self.assertEqual(self.client.get(self.endpoint).json()["phase"], "cancelled")

    def test_scheduled_board_persists_and_checks_dependencies_after_pause(self):
        start_at = int(time.time()) + 3600
        self.plan["startAt"] = start_at
        self.assertEqual(self.create()["startAt"], start_at)
        self.assertEqual(self.control("start")["phase"], "linking")
        self.assertEqual([self.pulse(i) for i in range(3)], ["hold"] * 3)
        self.board = create_app(self.root, self.config).state.board
        with patch("device.plans.time.time", return_value=start_at - 1):
            self.assertEqual(self.pulse(0), "hold")
            self.assertEqual(self.control("pause")["phase"], "paused")
        with patch("device.plans.time.time", return_value=start_at + 1):
            self.assertEqual(self.pulse(0), "hold")
            self.assertEqual(self.control("resume")["phase"], "running")
            self.assertEqual(self.pulse(0), "start")
            self.assertEqual(self.pulse(1), "start")
            self.assertEqual(self.pulse(2), "hold")
            self.pulse(0, "completed")
            self.pulse(1, "completed")
            self.assertEqual(self.pulse(2), "start")
            self.assertEqual(self.create()["startAt"], start_at)

    def test_cancel_before_scheduled_time_discards_all_steps(self):
        start_at = int(time.time()) + 3600
        self.plan["startAt"] = start_at
        self.create()
        self.control("start")
        self.assertEqual([self.pulse(i) for i in range(3)], ["hold"] * 3)
        self.assertEqual(self.control("cancel")["phase"], "cancelled")
        with patch("device.plans.time.time", return_value=start_at + 1):
            self.assertEqual([self.pulse(i) for i in range(3)], ["discard"] * 3)

    def test_schedule_window_and_reused_id(self):
        now = int(time.time())
        self.plan["hours"] = 1
        for scheduled, code in ((True, 422), ("later", 422), (now - 1, 409), (now + 3500, 409)):
            res = self.client.post("/api/plans", json={**self.plan, "startAt": scheduled})
            self.assertEqual(res.status_code, code)
        self.plan["startAt"] = now + 600
        self.create()
        self.plan["startAt"] += 1
        self.assertEqual(self.client.post("/api/plans", json=self.plan).status_code, 409)

    def test_executor_waits_even_if_board_releases_early(self):
        # Simulate an incorrect coordinator clock. The phone supplied an independent time to the worker.
        expiry = self.create()["expires"]
        worker = self.app.state.plan_worker
        start = int(time.time()) + 600
        body = hold(self.plan, 0, worker.local, self.secrets[0], expiry)
        body["startAt"] = start
        self.assertEqual(self.client.post("/api/plan-holds", json=body).status_code, 200)
        self.pulse(1)
        self.pulse(2)
        self.control("start")
        with worker.db() as db:
            row = db.execute("select * from plan_holds").fetchone()
        with patch.object(worker.engine, "submit") as submit:
            asyncio.run(worker.tick(row))
            submit.assert_not_awaited()
            with patch("device.plan_worker.time.time", return_value=start):
                asyncio.run(worker.tick(row))
                submit.assert_awaited_once()

    def test_start_barrier_parallel_dependencies_and_restart(self):
        created = self.create()
        self.assertEqual(created, self.create())
        self.assertEqual(self.pulse(0), "hold")
        self.assertEqual(self.control("start")["phase"], "linking")
        self.assertEqual(self.pulse(1), "hold")
        self.assertEqual(self.pulse(2), "hold")
        self.assertEqual(self.pulse(0), "start")
        self.assertEqual(self.pulse(1), "start")
        self.assertEqual(self.pulse(0, "running"), "hold")
        self.assertEqual(self.pulse(0, "waiting"), "hold")
        self.assertEqual(self.client.get(self.endpoint).json()["steps"][0]["state"], "running")
        self.assertEqual(self.pulse(1, "completed"), "discard")
        self.assertEqual(self.pulse(2), "hold")
        self.board = create_app(self.root, self.config).state.board
        self.assertEqual(self.pulse(0, "completed"), "discard")
        self.assertEqual(self.pulse(2), "start")
        self.assertEqual(self.pulse(2, "completed"), "discard")
        self.assertEqual(self.client.get(self.endpoint).json()["phase"], "completed")

    def test_owner_hidden_proofs_and_wrong_machine(self):
        self.create()
        self.assertEqual(self.stranger.get(self.endpoint).status_code, 404)
        self.assertEqual(self.stranger.get("/api/plans").json(), [])
        self.assertEqual(
            self.stranger.post(self.endpoint + "/control", json={"operation": "cancel"}).status_code, 404
        )
        step = self.plan["steps"][0]
        detail = self.client.get(self.endpoint)
        self.assertNotIn(step["proof"], detail.text)
        self.assertNotIn(self.secrets[0], detail.text)
        step["target"] = "0" * 64
        with self.assertRaises(HTTPException):
            self.pulse(0)
        step["target"] = self.target
        self.secrets[0] = "f" * 64
        with self.assertRaises(HTTPException):
            self.pulse(0)
        self.assertEqual(
            self.client.post("/api/plans", json={**self.plan, "title": "new"}).status_code, 409
        )

    def test_invalid_graph_and_reserved_session(self):
        step = self.plan["steps"][0]
        step["after"] = [self.plan["steps"][2]["id"]]
        self.assertEqual(self.client.post("/api/plans", json=self.plan).status_code, 422)
        step["after"] = []
        self.plan["steps"][1]["lane"] = step["lane"]
        self.assertEqual(self.client.post("/api/plans", json=self.plan).status_code, 422)
        self.plan["steps"][1]["after"] = [step["id"]]
        self.create()
        with self.assertRaises(HTTPException):
            self.pulse(0, "completed")

    def test_preview_uses_indexes_only_and_creates_no_work(self):
        request = dict(
            prompt="OMP 列出目录，同时 OpenClaw 拟定提纲，然后 Codex CLI 校验",
            candidates=[
                dict(device="Mac", tool="OMP", project="QA", updated=5, slot=3, available=True),
                dict(device="Home", tool="OpenClaw", updated=0, slot=9, available=True),
            ],
        )
        res = self.client.post("/api/plans/preview", json=request)
        self.assertEqual(res.status_code, 200, res.text)
        steps = res.json()["steps"]
        self.assertEqual([s["slot"] for s in steps], [3, 9, None])
        self.assertEqual(steps[2]["after"], [0, 1])
        self.assertNotIn('"device"', res.text)
        self.assertEqual(self.client.get("/api/plans").json(), [])
        self.assertEqual(self.client.get("/api/tasks").json(), [])
        request["candidates"][1]["slot"] = 3
        self.assertEqual(self.client.post("/api/plans/preview", json=request).status_code, 422)

    def test_failed_branch_retry_pause_and_cancel(self):
        self.create()
        self.control("start")
        for i in [0, 1, 2]:
            self.pulse(i)
        self.assertEqual(self.pulse(0), "start")
        self.assertEqual(self.pulse(1), "start")
        self.pulse(0, "failed", issue="private details")
        self.pulse(1, "completed")
        report = self.client.get(self.endpoint).json()
        self.assertTrue(report["steps"][2]["blocked"])
        self.assertIsNone(report["steps"][0]["issue"])
        self.assertEqual(report["phase"], "attention")
        self.control("pause")
        self.control("retry", step=report["steps"][0]["id"], attempt=1)
        self.assertEqual(self.pulse(0, "failed"), "hold")
        self.control("resume")
        self.assertEqual(self.pulse(0, "failed"), "start")
        self.pulse(0, "waiting", attempt=2)
        self.assertEqual(self.control("cancel")["phase"], "cancelling")
        self.assertEqual(self.pulse(0, "waiting", attempt=2), "cancel")
        self.assertEqual(self.pulse(0, "cancelled", attempt=2), "discard")
        self.assertEqual(self.client.get(self.endpoint).json()["phase"], "cancelled")

    def test_revocation_and_expiry(self):
        self.create()
        self.control("start")
        for i in [1, 2, 0]:
            self.pulse(i)
        self.app.state.store.revoke(self.owner)
        self.assertEqual(self.pulse(0, "running"), "cancel")
        self.assertEqual(self.pulse(0, "cancelled"), "discard")
        with patch("device.plans.time.time", return_value=time.time() + 86401):
            self.board.prune()
            self.assertEqual(self.pulse(1), "discard")

    def test_nothing_runs_after_expiry(self):
        expiry = self.create()["expires"]
        self.control("start")
        with patch("device.plans.time.time", return_value=expiry + 1):
            self.assertEqual(self.pulse(0), "discard")
            self.assertEqual(self.client.get(self.endpoint).json()["phase"], "expired")

    def test_long_pause_does_not_expire_a_linked_plan(self):
        self.create()
        for i in range(3):
            self.pulse(i)
        self.control("start")
        self.control("pause")
        with patch("device.plans.time.time", return_value=time.time() + 3600):
            self.assertEqual(self.control("resume")["phase"], "running")
            self.assertEqual(self.pulse(0), "start")

    def test_unfinished_plans_remain_in_view_ahead_of_newer_history(self):
        self.create()
        for _ in range(2):
            second, _ = graph([self.target] * 2, [[], [0]])
            self.assertEqual(self.client.post("/api/plans", json=second).status_code, 200)
            url = "/api/plans/" + second["id"] + "/control"
            self.assertEqual(self.client.post(url, json={"operation": "cancel"}).status_code, 200)
        (active,) = self.client.get("/api/plans?limit=1").json()
        self.assertEqual(active["id"], self.plan["id"])

    def test_local_cancellation_stops_an_approved_step_after_restart(self):
        expiry = self.create()["expires"]
        worker = self.app.state.plan_worker
        first = self.plan["steps"][0]["id"]
        body = hold(self.plan, 0, worker.local, self.secrets[0], expiry, mode="assisted")
        legacy = {**body, "task": Submission.model_validate(body["task"]).model_dump(mode="json")}
        self.assertEqual(Hold.model_validate(body).payload(), legacy)
        self.client.post("/api/plan-holds", json=body).raise_for_status()
        self.control("start")
        for index in (1, 2):
            self.pulse(index)
        with worker.db() as db:
            row = db.execute("SELECT * FROM plan_holds").fetchone()
        asyncio.run(worker.tick(row))
        with patch.object(worker.engine, "schedule"):
            for _ in range(2):
                response = self.client.post(f"/api/tasks/{first}/approve", json={})
                self.assertEqual(response.json()["state"], "queued")
        self.assertEqual(self.control("cancel")["phase"], "cancelling")
        restarted = create_app(self.root, self.config).state.plan_worker
        with patch("device.execution.chat") as execute:
            asyncio.run(restarted.engine.run(self.owner, first))
            execute.assert_not_called()
        self.assertEqual(restarted.job(self.owner, first, 1)["state"], "cancelled")
        asyncio.run(restarted.tick(row))
        self.assertEqual(self.client.get(self.endpoint).json()["phase"], "cancelled")

    def test_worker_executes_only_after_explicit_activation(self):
        expiry = self.create()["expires"]
        engine = self.app.state.engine
        worker = self.app.state.plan_worker
        requests = [hold(self.plan, i, worker.local, self.secrets[i], expiry) for i in range(3)]
        for payload in requests:
            for _ in range(2):
                res = self.client.post("/api/plan-holds", json=payload)
                self.assertEqual(res.status_code, 200, res.text)
        with worker.db() as db:
            self.assertEqual(db.execute("select count(*) from plan_holds").fetchone()[0], 3)
        self.assertNotIn(b"sample task", self.app.state.store.path.read_bytes())
        self.assertNotIn(self.secrets[0].encode(), self.app.state.store.path.read_bytes())
        sent = []

        async def fake(settings, owner, thread, prompt, *_):
            sent.append(prompt)
            return "done", 1

        async def process():
            with worker.db() as db:
                rows = db.execute("select * from plan_holds order by created").fetchall()
            for row in rows:
                await worker.tick(row)
            if engine.workers:
                await asyncio.gather(*list(engine.workers.values()))

        with patch("device.execution.chat", fake):
            asyncio.run(process())
            self.assertFalse(sent)
            self.control("start")
            asyncio.run(process())
            self.assertCountEqual(sent, ["sample task 0", "sample task 1"])
            asyncio.run(process())
            asyncio.run(process())
            self.assertEqual(sent[-1], "sample task 2")
            self.assertEqual(len(sent), 3)
        self.assertEqual(self.client.get(self.endpoint).json()["phase"], "completed")
        with worker.db() as db:
            self.assertEqual(db.execute("select count(*) from plan_holds").fetchone()[0], 0)
