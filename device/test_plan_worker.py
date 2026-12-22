"""Two paired nodes, one pinned loopback link and a disposable coding session."""

import asyncio
import json
import os
import socket
import ssl
import sys
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx
import uvicorn
from fastapi.testclient import TestClient

from device import interactive
from device.api import create_app
from device.cache_peers import CachePeer
from device.config import Settings
from device.identity import certificate
from device.plans import job_id, lane, pairing
from device.test_cache import pair
from device.test_plans import graph, hold
from device.test_task_files import SCRIPT


@unittest.skipUnless(os.name == "posix", "Synthetic local coding session")
class LinkedTests(unittest.TestCase):
    def setUp(self):
        root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.mac = root / "client"
        self.vps = root / "host"
        project = root / "qa"
        project.mkdir()
        transcript = project / "thread.jsonl"
        transcript.write_text(
            json.dumps(dict(type="session", id="test-omp", cwd=str(project)))
            + "\n"
            + json.dumps(dict(type="message", message=dict(role="assistant", stopReason="stop")))
            + "\n"
        )
        os.utime(transcript, (time.time() - 90,) * 2)
        self.enterContext(patch("device.catalog.roots", return_value={"OMP": project}))
        self.enterContext(patch.dict("device.sessions.COMMANDS", {"OMP": sys.executable}))
        self.enterContext(
            patch("device.interactive.adapter", return_value=(interactive.omp, ["-u", "-c", SCRIPT]))
        )
        self.chats = []

        async def answer(settings, owner, thread, prompt, *args):
            self.chats.append(prompt)
            return "host result", 3

        self.enterContext(patch("device.execution.chat", answer))
        listener = socket.socket()
        self.addCleanup(listener.close)
        listener.bind(("127.0.0.1", 0))
        self.origin = Settings(
            role="primary", directory=self.mac / "delivery", resume=True, projects={"QA": project}
        )
        self.host = Settings(
            role="host",
            directory=self.vps / "delivery",
            gateway=self.vps / "fake",
            port=listener.getsockname()[1],
        )
        self.origin.initialize(self.mac)
        self.host.initialize(self.vps)
        certificate(self.vps, self.host)
        self.peer = CachePeer.describe(self.vps, self.host)
        self.service = create_app(self.vps, self.host)
        self.cloud, headers = pair(self.service, ["chat"])
        self.node = create_app(self.mac, self.origin)
        self.local, self.local_headers = pair(self.node, ["sessions", "resume", "files"])
        self.phone = TestClient(self.node, headers=self.local_headers)
        self.addCleanup(self.phone.close)
        self.worker = self.node.state.plan_worker
        self.worker.trusted.trust(self.peer)
        self.remote = self.service.state.plan_worker
        server = uvicorn.Server(
            uvicorn.Config(
                self.service,
                host="127.0.0.1",
                port=self.host.port,
                ssl_keyfile=str(self.vps / "identity.key"),
                ssl_certfile=str(self.vps / "identity.pem"),
                log_level="error",
                access_log=False,
                proxy_headers=False,
                lifespan="off",
            )
        )
        thread = threading.Thread(target=server.run, kwargs=dict(sockets=[listener]), daemon=True)
        thread.start()

        def stop():
            server.should_exit = True
            thread.join(timeout=10)

        self.addCleanup(stop)
        for _ in range(400):
            if server.started:
                break
            time.sleep(0.01)
        self.assertTrue(server.started)
        self.control = self.enterContext(
            httpx.Client(
                base_url=self.host.endpoint,
                verify=ssl.create_default_context(cafile=str(self.vps / "identity.pem")),
                headers=headers,
                trust_env=False,
            )
        )
        (session,) = self.phone.get("/api/sessions").json()["sessions"]
        self.ref = session["ref"]
        self.reviewed = session["updated"]
        self.prepare_plan()

    def prepare_plan(self, start_at=None, *, wait=False):
        targets = [pairing(self.origin, self.local), pairing(self.host, self.cloud)]
        self.plan, tokens = graph(targets, [[], [0]])
        if start_at is not None:
            self.plan["startAt"] = start_at
        self.first, self.last = self.plan["steps"]
        self.first.update(tool="OMP", project="QA", lane=lane(self.ref, self.first["id"]))
        if wait:
            self.first["waitForIdle"] = True
        outcome = self.control.post("/api/plans", json=self.plan)
        self.assertEqual(outcome.status_code, 200, outcome.text)
        self.path = "/api/plans/" + self.plan["id"]
        self.expiry = outcome.json()["expires"]
        self.left, self.right = (
            hold(self.plan, i, self.peer.marker, tokens[i], self.expiry) for i in range(2)
        )
        if start_at is not None:
            self.assertEqual(outcome.json()["startAt"], start_at)
            self.left["startAt"] = self.right["startAt"] = start_at
        self.left["task"].update(
            intent="auto", ref=self.ref, project="QA", collect=True, prompt="private coding task"
        )
        if wait:
            self.left["waitForIdle"] = True

    def order(self, name, **kwargs):
        result = self.control.post(self.path + "/control", json=dict(operation=name, **kwargs))
        self.assertEqual(result.status_code, 200, result.text)
        return result.json()

    @staticmethod
    def step(*workers):
        async def pump():
            for worker in workers:
                with worker.db() as db:
                    rows = db.execute("select * from plan_holds order by created").fetchall()
                for row in rows:
                    await worker.tick(row)
                if worker.engine.workers:
                    await asyncio.gather(*list(worker.engine.workers.values()))

        asyncio.run(pump())

    def register(self):
        for client, body in ((self.phone, self.left), (self.control, self.right)):
            res = client.post("/api/plan-holds", json=body)
            self.assertEqual(res.status_code, 200, res.text)
        self.step(self.remote, self.worker)
        self.assertEqual(self.control.get(self.path).json()["phase"], "draft")
        self.assertEqual(self.phone.get("/api/tasks").json(), [])
        self.assertEqual(self.chats, [])
        expected = "linking" if "startAt" in self.plan else "running"
        self.assertEqual(self.order("start")["phase"], expected)

    def advance_session(self):
        path = self.origin.projects["QA"] / "thread.jsonl"
        with path.open("a") as file:
            message = {"type": "message", "message": {"role": "assistant", "stopReason": "stop"}}
            file.write(json.dumps(message) + "\n")
        os.utime(path, (self.reviewed + 15,) * 2)

    def test_same_idle_session_changed_while_reviewing_never_reserves_a_job(self):
        self.assertTrue(self.phone.get("/api/status").json()["planSessionVersionCheck"])
        self.assertFalse(self.control.get("/api/status").json()["planSessionVersionCheck"])
        self.left["task"]["sessionUpdated"] = self.reviewed
        self.advance_session()
        result = self.phone.post("/api/plan-holds", json=self.left)
        self.assertEqual(result.status_code, 409)
        self.assertEqual(result.json()["detail"], "session_changed")
        with self.worker.db() as db:
            self.assertEqual(db.execute("SELECT count(*) FROM reserved_jobs").fetchone()[0], 0)
        entry = self.phone.get("/api/sessions").json()["sessions"][0]
        self.assertEqual(entry["ref"], self.ref)
        self.assertTrue(entry["resumable"])
        self.left["task"]["sessionUpdated"] = entry["updated"]
        self.register()
        self.step(self.worker, self.worker, self.remote, self.remote)
        self.assertEqual(len(self.phone.get("/api/tasks").json()), 1)
        self.assertEqual(self.chats, ["sample task 1"])

    def test_restart_preserves_reviewed_session_and_retry_requires_new_approval(self):
        self.left["task"]["sessionUpdated"] = self.reviewed
        self.register()
        self.advance_session()
        self.assertEqual(self.phone.post("/api/plan-holds", json=self.left).status_code, 200)
        del self.left["task"]["sessionUpdated"]
        result = self.phone.post("/api/plan-holds", json=self.left)
        self.assertEqual(result.status_code, 409)
        self.assertEqual(result.json()["detail"], "id_already_used")
        worker = create_app(self.mac, self.origin).state.plan_worker
        self.step(worker, worker, self.remote)
        status = self.control.get(self.path)
        self.assertNotIn("sessionUpdated", status.text)
        self.assertEqual(status.json()["steps"][0]["issue"], "session_changed")
        self.assertTrue(status.json()["steps"][1]["blocked"])
        self.assertEqual(self.phone.get("/api/tasks").json(), [])
        self.order("retry", step=self.first["id"], attempt=1)
        self.step(worker, worker, self.remote)
        (job,) = self.phone.get("/api/tasks").json()
        self.assertEqual((job["mode"], job["state"]), ("assisted", "waiting"))
        self.assertEqual(self.chats, [])

    def test_deferred_steps_and_chats_cannot_pin_an_initial_session(self):
        self.left["task"]["sessionUpdated"] = self.reviewed
        for change in (
            {"startAt": int(time.time()) + 60},
            {"afterPlan": self.first["id"]},
            {"waitForIdle": True},
        ):
            result = self.phone.post("/api/plan-holds", json={**self.left, **change})
            self.assertEqual(result.status_code, 422)
        self.right["task"]["sessionUpdated"] = self.reviewed
        self.assertEqual(self.control.post("/api/plan-holds", json=self.right).status_code, 422)

    def test_scheduled_two_node_release_survives_restart_and_phone_disconnect(self):
        self.assertTrue(self.phone.get("/api/status").json()["planScheduling"])
        self.assertTrue(self.control.get("/api/status").json()["planScheduling"])
        self.order("cancel")
        start = int(time.time()) + 3600
        self.prepare_plan(start)
        self.register()
        self.assertGreater(self.worker.next[self.first["id"]] - time.monotonic(), 20)
        worker = create_app(self.mac, self.origin).state.plan_worker
        with patch("device.plans.time.time", return_value=start - 1):
            self.step(worker, self.remote)
            self.assertEqual(self.chats, [])
            self.assertIsNone(worker.job(self.local, self.first["id"], 1))
            self.assertLessEqual(worker.next[self.first["id"]] - time.monotonic(), 3)
        with patch("device.plans.time.time", return_value=start):
            self.step(self.remote, worker)
            self.assertEqual(self.chats, [])
            self.assertEqual(worker.job(self.local, self.first["id"], 1)["state"], "completed")
            self.step(worker, self.remote, self.remote)
            self.assertEqual(self.chats, ["sample task 1"])
            self.assertEqual(self.control.get(self.path).json()["phase"], "completed")

    def test_busy_session_restarts_and_then_runs_once_without_phone(self):
        self.assertTrue(self.phone.get("/api/status").json()["planTriggers"])
        self.worker.engine.catalog.active.add(self.ref)
        session = self.phone.get("/api/sessions").json()["sessions"][0]
        self.assertTrue(session["canWaitForIdle"])
        self.assertFalse(session["resumable"])
        self.assertEqual(self.phone.post("/api/plan-holds", json=self.left).status_code, 409)
        self.order("cancel")
        self.prepare_plan(wait=True)
        self.register()
        worker = create_app(self.mac, self.origin).state.plan_worker
        worker.engine.catalog.active.add(self.ref)
        self.step(worker, self.remote)
        status = self.control.get(self.path).json()["steps"][0]
        self.assertTrue(status["waitingForIdle"])
        self.assertTrue(status["waitForIdle"])
        self.assertIsNone(worker.job(self.local, self.first["id"], 1))
        self.order("pause")
        worker.engine.catalog.active.clear()
        self.step(worker, self.remote)
        self.assertIsNone(worker.job(self.local, self.first["id"], 1))
        self.order("resume")
        self.step(worker, worker, self.remote, self.remote, worker)
        self.assertEqual(self.chats, ["sample task 1"])
        self.assertEqual(self.control.get(self.path).json()["phase"], "completed")
        self.assertEqual(len(self.phone.get("/api/tasks").json()), 1)

    def test_replacing_the_session_does_not_redirect_the_waiting_job(self):
        self.order("cancel")
        self.prepare_plan(wait=True)
        self.worker.engine.catalog.active.add(self.ref)
        self.register()
        project = self.origin.projects["QA"]
        path = project / "thread.jsonl"
        path.write_text(path.read_text().replace("test-omp", "different-omp"))
        os.utime(path, (time.time() - 90,) * 2)
        worker = create_app(self.mac, self.origin).state.plan_worker
        self.step(worker, self.remote)
        status = self.control.get(self.path).json()
        self.assertEqual(status["steps"][0]["issue"], "session_changed")
        self.assertTrue(status["steps"][1]["blocked"])
        self.assertEqual(self.phone.get("/api/tasks").json(), [])
        self.assertEqual(self.chats, [])

    def test_busy_wait_never_survives_revocation(self):
        self.order("cancel")
        self.prepare_plan(wait=True)
        self.worker.engine.catalog.active.add(self.ref)
        self.register()
        self.assertTrue(self.node.state.store.revoke(self.local))
        self.worker.engine.catalog.active.clear()
        self.step(self.worker, self.remote)
        status = self.control.get(self.path).json()
        self.assertEqual(status["steps"][0]["issue"], "not_granted")
        self.assertTrue(status["steps"][1]["blocked"])
        self.assertIsNone(self.worker.job(self.local, self.first["id"], 1))
        self.assertEqual(self.chats, [])

    def test_follow_up_crosses_tls_and_duplicate_release_cannot_repeat_work(self):
        self.register()
        child, tokens = graph([pairing(self.origin, self.local)], [[]])
        child["afterPlan"] = self.plan["id"]
        step = child["steps"][0]
        step.update(tool="OMP", project="QA", lane=lane(self.ref, step["id"]), waitForIdle=True)
        response = self.control.post("/api/plans", json=child).raise_for_status().json()
        assignment = hold(child, 0, self.peer.marker, tokens[0], response["expires"])
        assignment.update(afterPlan=self.plan["id"], waitForIdle=True)
        assignment["task"].update(intent="auto", ref=self.ref, project="QA", prompt="follow up")
        for _ in range(2):
            self.assertEqual(self.phone.post("/api/plan-holds", json=assignment).status_code, 200)
        path = "/api/plans/" + child["id"]
        self.control.post(path + "/control", json={"operation": "start"}).raise_for_status()
        worker = create_app(self.mac, self.origin).state.plan_worker
        self.step(worker, worker)
        child_status = self.control.get(path).json()
        self.assertEqual(child_status["phase"], "linking")
        self.assertFalse(child_status["previousCompleted"])
        self.assertIsNone(worker.job(self.local, step["id"], 1))
        self.step(self.remote, self.remote)
        self.assertEqual(self.control.get(self.path).json()["phase"], "completed")
        self.step(worker, worker, worker)
        self.assertEqual(self.control.get(path).json()["phase"], "completed")
        self.assertEqual(worker.job(self.local, step["id"], 1)["state"], "completed")
        self.assertEqual(len(self.phone.get("/api/tasks").json()), 2)
        self.assertEqual(self.chats, ["sample task 1"])

    def test_two_node_restart_delivery_and_completion(self):
        self.assertEqual(self.phone.get("/api/status").json()["planTargets"], [self.peer.marker])
        self.assertTrue(self.control.get("/api/status").json()["planHost"])
        self.register()
        self.step(self.remote)
        self.assertFalse(self.chats)
        self.step(self.worker)
        # Simulate a restart between finishing the command and reporting its state.
        worker = create_app(self.mac, self.origin).state.plan_worker
        self.step(worker, self.remote, self.remote)
        self.assertEqual(self.chats, ["sample task 1"])
        data = self.control.get(self.path)
        self.assertNotIn("private coding task", data.text)
        self.assertNotIn(self.ref, data.text)
        self.assertNotIn("host result", data.text)
        self.assertEqual(data.json()["phase"], "completed")
        self.assertEqual(data.json()["steps"][0]["job"], self.first["id"])
        (job,) = self.phone.get("/api/tasks").json()
        self.assertEqual(job["state"], "completed")
        self.assertEqual(job["result"], "result")
        self.assertEqual(job["output"], "ready")
        for node in (self.worker, self.remote):
            with node.db() as db:
                self.assertEqual(db.execute("SELECT COUNT(*) FROM reserved_jobs").fetchone()[0], 0)

    def test_cache_trust_cannot_activate_and_reservations_cannot_be_stolen(self):
        self.worker.trusted.remove(self.host.id)
        self.node.state.forwarding.peers.trust(self.peer)
        self.assertEqual(self.phone.get("/api/status").json()["planTargets"], [])
        self.assertEqual(self.phone.post("/api/plan-holds", json=self.left).status_code, 403)
        self.worker.trusted.trust(self.peer)
        self.assertEqual(
            self.phone.post("/api/plan-holds", json={**self.left, "tool": "Codex CLI"}).status_code, 409
        )
        self.register()
        for attempt in range(1, 4):
            body = {
                **self.left["task"],
                "id": job_id(self.first["id"], attempt),
                "prompt": "another task",
            }
            self.assertEqual(self.phone.post("/api/tasks", json=body).status_code, 409)
        self.order("cancel")
        self.step(self.worker, self.remote)
        self.assertEqual(self.phone.get("/api/tasks").json(), [])
        self.assertEqual(self.chats, [])
        self.assertTrue(all(s["job"] is None for s in self.control.get(self.path).json()["steps"]))

    def test_failed_step_requires_approval_on_retry_and_cancel_reaches_executor(self):
        self.left["task"]["prompt"] = "fail"
        self.register()
        self.step(self.worker, self.worker, self.remote)
        self.assertEqual(self.control.get(self.path).json()["phase"], "attention")
        self.assertFalse(self.chats)
        retried = self.order("retry", step=self.first["id"], attempt=1)
        self.assertIsNone(retried["steps"][0]["job"])
        self.step(self.worker, self.worker)
        retry = self.control.get(self.path).json()["steps"][0]
        self.assertEqual(retry["state"], "waiting")
        self.assertEqual(retry["job"], job_id(self.first["id"], 2))
        record = "/api/tasks/" + retry["job"]
        self.assertEqual(self.phone.get(record).json()["mode"], "assisted")
        self.assertEqual(self.order("cancel")["phase"], "cancelling")
        self.step(self.worker, self.worker, self.remote)
        self.assertEqual(self.control.get(self.path).json()["phase"], "cancelled")
        self.assertEqual(self.phone.get(record).json()["state"], "cancelled")
        self.assertFalse(self.chats)

    def queued_after_approval(self):
        self.left["task"]["mode"] = "assisted"
        self.register()
        self.step(self.worker, self.worker)
        key = self.first["id"]
        self.assertEqual(self.worker.job(self.local, key, 1)["state"], "waiting")
        with patch.object(self.worker.engine, "schedule"):
            result = self.phone.post(f"/api/tasks/{key}/approve", json={})
            self.assertEqual(result.status_code, 200)
            self.assertEqual(result.json()["state"], "queued")
        return key

    def test_cancel_on_board_prevents_queued_work_before_next_heartbeat(self):
        key = self.queued_after_approval()
        self.assertEqual(self.order("cancel")["phase"], "cancelling")
        worker = create_app(self.mac, self.origin).state.plan_worker
        with patch("device.execution.resume") as execute:
            asyncio.run(worker.engine.run(self.local, key))
            execute.assert_not_called()
        self.assertEqual(worker.job(self.local, key, 1)["state"], "cancelled")
        self.step(worker, self.remote)
        self.assertEqual(self.control.get(self.path).json()["phase"], "cancelled")
        self.assertEqual(self.chats, [])

    def test_queued_plan_waits_for_board_and_recovers_once_without_phone(self):
        key = self.queued_after_approval()
        with patch("device.plan_worker.remote_pulse", side_effect=OSError):
            asyncio.run(self.worker.engine.run(self.local, key))
            self.assertEqual(self.worker.job(self.local, key, 1)["state"], "queued")
            self.step(self.worker, self.remote)
            self.assertFalse(self.chats)
        self.step(self.worker, self.worker, self.remote, self.remote)
        self.assertEqual(self.control.get(self.path).json()["phase"], "completed")
        self.assertEqual(self.chats, ["sample task 1"])
        self.assertEqual(len(self.phone.get("/api/tasks").json()), 1)
        with self.worker.db() as db:
            runs = db.execute("SELECT count(*) FROM events WHERE item=? AND kind='running'", (key,))
            self.assertEqual(runs.fetchone()[0], 1)

    def test_queued_plan_requires_matching_receipt_and_current_trust(self):
        key = self.queued_after_approval()
        report = self.worker.report

        async def stale(*args):
            decision = await report(*args)
            return decision.model_copy(update={"attempt": decision.attempt + 1})

        async def untrusted(*args):
            decision = await report(*args)
            self.worker.trusted.remove(self.host.id)
            return decision

        with patch("device.execution.resume") as execute:
            with patch.object(self.worker, "report", stale):
                asyncio.run(self.worker.engine.run(self.local, key))
                self.assertEqual(self.worker.job(self.local, key, 1)["state"], "queued")
            with patch.object(self.worker, "report", untrusted):
                asyncio.run(self.worker.engine.run(self.local, key))
                self.assertEqual(self.worker.job(self.local, key, 1)["error"], "not_granted")
            execute.assert_not_called()

    def test_trust_withdrawal_or_expiry_prevents_a_delayed_execution(self):
        self.left["task"]["mode"] = "assisted"
        self.register()
        self.step(self.worker)
        engine = self.worker.engine
        job = engine.jobs.get(self.local, self.first["id"])
        self.assertEqual(job["state"], "waiting")
        self.assertTrue(self.worker.assignment_allowed(job))
        with patch("device.plan_worker.time.time", return_value=self.expiry + 1):
            self.assertFalse(self.worker.assignment_allowed(job))
        self.worker.trusted.remove(self.host.id)
        self.assertFalse(self.worker.assignment_allowed(job))
        engine.jobs.move(self.local, job["id"], ("waiting",), "queued")
        asyncio.run(engine.run(self.local, job["id"]))
        self.assertEqual(engine.jobs.get(self.local, job["id"])["error"], "not_granted")
        self.step(self.worker)
        self.assertFalse(self.chats)

    def test_mismatched_secret_never_crosses_the_start_barrier(self):
        self.left["token"] = "a" * 64
        self.register_unlinked()
        self.assertEqual(self.order("start")["phase"], "linking")
        self.step(self.worker, self.remote)
        self.assertEqual(self.phone.get("/api/tasks").json(), [])
        self.assertFalse(self.chats)
        self.assertIsNone(self.control.get(self.path).json()["steps"][0]["seen"])

    def register_unlinked(self):
        self.assertEqual(self.phone.post("/api/plan-holds", json=self.left).status_code, 200)
        self.assertEqual(self.control.post("/api/plan-holds", json=self.right).status_code, 200)
        self.step(self.remote, self.worker)
