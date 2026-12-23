"""Run two isolated, paired Workspace API trials. No server or real pairing."""
import argparse
import json
import os
import sys
import tempfile
import time
import uuid
from contextlib import ExitStack
from itertools import product
from pathlib import Path
from unittest.mock import patch

from fastapi.testclient import TestClient

from device.api import create_app
from device.config import Settings
from device.reviews import Prompt, Question
from .observer import Event, Shadow, frozen_policy


def require(condition, label):
    if not condition:
        raise RuntimeError(label)


def until(read, accept, label):
    end = time.monotonic() + 12
    while time.monotonic() < end:
        value = read()
        if accept(value):
            return value
        time.sleep(0.025)
    raise TimeoutError(label)


def trial(observer=None):
    """The test client decides every reply from this script, never policy output."""
    with ExitStack() as stack:
        root = Path(stack.enter_context(tempfile.TemporaryDirectory())).resolve()
        project, source = root / "project", root / "omp"
        project.mkdir()
        source.mkdir()
        report = project / "draft.md"
        transcript = source / "fixture.jsonl"
        transcript.write_text("\n".join(map(json.dumps, [
            dict(type="session", id="lab", cwd=str(project)),
            dict(type="message", message=dict(role="assistant", stopReason="stop")),
        ])) + "\n")
        os.utime(transcript, (time.time() - 120,) * 2)
        settings = Settings(directory=root / "files", projects={"docs": project},
                            gateway=root / "stub.json", resume=True)
        calls = {"chat": 0, "resume": 0, "writes": 0}
        replies, trace, state_paths = [], [], []

        async def chat(*args, **kwargs):
            calls["chat"] += 1
            return "Local fixture", 1

        async def resume(session, prompt, *, ask, **kwargs):
            calls["resume"] += 1
            if calls["resume"] == 1:
                style = await ask(Prompt(kind="question", title="Report format", questions=[
                    Question(id="style", text="Which format?", allowText=True)
                ]))
                require(style.action == "answer" and style.answers == {"style": ["Markdown"]}, "answer")
                insert = await ask(Prompt(kind="permission", title="Create draft", detail="Test file"))
                if insert.action == "allow":
                    with report.open("x") as output:
                        output.write("Version 1\n")
                    calls["writes"] += 1
                replace = await ask(Prompt(kind="permission", title="Replace draft", detail="Test file"))
                if replace.action == "allow":
                    report.write_text("Version 2\n")
                    calls["writes"] += 1
            return "Local fixture", None

        # Only the model/tool boundaries and the inventory of available sessions are fixtures.
        stack.enter_context(patch("device.catalog.roots", return_value={"OMP": source}))
        stack.enter_context(patch("device.sessions.shutil.which", return_value=sys.executable))
        stack.enter_context(patch("device.execution.chat", new=chat))
        stack.enter_context(patch("device.execution.resume", new=resume))
        app = create_app(root, settings)
        client = stack.enter_context(TestClient(app))
        store = app.state.store

        def enroll(grants):
            invitation = store.invite(settings, grants)
            return "Bearer " + store.enroll(invitation["code"], "fixture")["token"]

        def emit(event):
            if observer is not None:
                observer.observe(event)  # no decision, no store reference, no callback

        def get(path):
            return client.get(path).raise_for_status().json()

        def payload(action, mode):
            return dict(id=str(uuid.uuid4()), thread=str(uuid.uuid4()), mode=mode,
                        intent="chat" if action == "chat" else "auto",
                        prompt="fixture" if action == "chat" else "继续 OMP",
                        automatic=[action] if mode == "custom" else [])

        client.headers["Authorization"] = enroll(["sessions"])
        denied = client.post("/api/tasks", json=payload("chat", "autonomous"))
        require(denied.status_code == 403 and denied.json()["detail"] == "not_granted", "missing grant")
        require(get("/api/events") == [], "denied request")
        emit(Event(denied.json()["detail"], "chat", "autonomous"))
        trace.append("not_granted")
        client.headers["Authorization"] = enroll(["chat", "resume", "sessions"])

        def review(job, decision):
            items = until(lambda: get("/api/reviews"), lambda rows: any(
                r["state"] == "pending" for r in rows), "pending review")
            item, = [r for r in items if r["state"] == "pending"]
            kind = item["kind"]
            require(item["job"] == job["id"], "bound job")
            require(kind == ("question" if decision == "answer" else "permission"), "review type")
            emit(Event(kind, job["action"], job["mode"]))
            trace.append(kind)
            body = dict(action=decision, answers={"style": ["Markdown"]} if decision == "answer" else {})
            url = "/api/reviews/" + item["id"] + "/reply"
            sent = client.post(url, json=body).raise_for_status().json()
            duplicate = client.post(url, json=body).status_code
            require(sent["state"] == "sent" and duplicate == 409, "duplicate reply")
            received = until(lambda: get("/api/reviews?history=true&identifier=" + item["id"]),
                             lambda rows: len(rows) == 1 and rows[0]["state"] == "received", "receipt")
            require(received[0]["decision"] == decision, "decision mismatch")
            replies.append(dict(kind=kind, decision=decision, receipt="received", duplicate=duplicate))

        sequence = product((0.25, 0.45, 0.55, 0.75), ("autonomous", "custom"), ("chat", "resume"))
        cursor = 0
        for risk, mode, action in sequence:
            body = payload(action, mode)
            job = client.post("/api/tasks", json=body).raise_for_status().json()
            require(job["action"] == action and job["mode"] == mode, "planner")
            if action == "resume" and not replies:
                for decision in ("answer", "allow", "deny"):
                    review(job, decision)
            result = until(lambda: get("/api/tasks/" + job["id"]),
                           lambda row: row["state"] in {"failed", "completed"}, "completion")
            require(result["state"] == "completed", "job failed")
            # Submitting the same idempotency key must not trigger another execution or event.
            replay = client.post("/api/tasks", json=body).raise_for_status().json()
            require(replay["state"] == "completed" and replay["id"] == job["id"], "task replay")
            batch = get(f"/api/events?after={cursor}")
            kinds = [r["kind"] for r in batch]
            require(kinds == ["queued", "running", "completed"] and
                    all(r["item"] == job["id"] for r in batch), "unexpected lifecycle")
            cursor = batch[-1]["seq"]
            state_paths.append(kinds)
            # The job's own result, not a decision to execute the job, is being scored.
            emit(Event(batch[-1]["kind"], result["action"], result["mode"],
                       risk=risk, custom_auto=result["action"] in body["automatic"]))
            trace.append(batch[-1]["kind"])
        require(get("/api/events?after=" + str(cursor)) == [], "extra event")
        require(calls == {"chat": 8, "resume": 8, "writes": 1}, "unexpected execution count")
        require(report.read_text() == "Version 1\n" and not get("/api/reviews"), "wrong final state")
        return dict(calls=calls, grant_status=denied.status_code, reviews=replies, draft="v1",
                    lifecycles=state_paths, trace=trace)


def experiment():
    control = trial()
    observer = Shadow(frozen_policy())
    shadow = trial(observer)
    require(control == shadow, "Workspace outcomes changed")
    rows = observer.rows
    require(observer.failures == 0 and [r["kind"] for r in rows] == shadow["trace"], "observation loss")
    optional = [r for r in rows if r["consulted"]]
    require(len(rows) == 20 and len(optional) == 16 and
            all(r["kind"] == "completed" for r in optional), "unexpected policy calls")
    counts = dict(observations=len(rows), policy_calls=len(optional),
                  mandatory=sum(r["gate"] == "mandatory_confirm" for r in rows),
                  denied=sum(r["gate"] == "fixed_deny" for r in rows),
                  reference_remind=sum(r["fixed"] for r in optional),
                  linucb_remind=sum(r["suggested"] for r in optional),
                  disagreements=sum(r["fixed"] != r["suggested"] for r in optional))
    return dict(schema=1, source="isolated_workspace_with_scripted_clients_and_tools",
                risk_source="test_grid", preference_labels=False, training_seed=60,
                paired_outcomes_identical=True, counts=counts, control=control, shadow=shadow, rows=rows)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--out", type=Path, required=True)
    args = parser.parse_args()
    result = experiment()
    args.out.parent.mkdir(parents=True, exist_ok=True)
    args.out.write_text(json.dumps(result, indent=2, ensure_ascii=False) + "\n")
    print("Paired trials agree.", result["counts"])
