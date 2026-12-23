"""Two identically named loopback nodes with matching task, session and project IDs."""

import argparse
import asyncio
import json
import os
import tempfile
from pathlib import Path
from unittest.mock import patch
from uuid import uuid4

from fastapi.responses import JSONResponse

from checks.cache_fixture import Node, caches, invite
from device.reviews import Prompt

NAME = "Workspace Review Task QA"
GRANTS = ["sessions", "resume"]


async def exercise(root, folder):
    job, thread, ref = str(uuid4()), str(uuid4()), uuid4().hex
    reads, replies = [], []
    changed = asyncio.Event()

    def setup(label):
        node = Node(
            root, "primary" if label == "Studio" else "secondary", "Review Compute"
        )
        directory = node.home / "project"
        directory.mkdir(mode=0o700)
        node.config = node.config.replace(
            node.home, projects={"Demo": directory}, resume=True
        )
        return node

    def observe(label):
        def prepare(app):
            @app.middleware("http")
            async def trace(request, call_next):
                path = request.url.path
                if request.method == "POST" and path != "/api/pair":
                    replies.append((label, path))
                    if not path.startswith("/api/reviews/") or not path.endswith(
                        "/reply"
                    ):
                        return JSONResponse({}, status_code=403)
                    if label == "Remote" and reads.count("Remote") < 2:
                        return JSONResponse({}, status_code=409)
                    response = await call_next(request)
                    if label == "Studio" and response.status_code == 200:
                        # Lose the HTTP response only after committing the decision.
                        return JSONResponse({}, status_code=503)
                    return response
                response = await call_next(request)
                if request.method == "GET" and path == "/api/tasks/" + job:
                    reads.append(label)
                    if (
                        label == "Remote"
                        and not changed.is_set()
                        and response.status_code == 200
                    ):
                        body = json.loads(
                            b"".join([chunk async for chunk in response.body_iterator])
                        )
                        body["ref"] = uuid4().hex
                        changed.set()
                        return JSONResponse(body)
                return response

        return prepare

    def seed(state, owner, label):
        jobs = state.engine.jobs
        text = (
            "Studio task " + ("sample " * 25) + "EXACT_END"
            if label == "Studio"
            else "Remote task"
        )
        body = {
            "id": job,
            "thread": thread,
            "prompt": text,
            "mode": "assisted",
            "project": "Demo",
        }
        jobs.insert(
            owner, body, {"action": "resume", "ref": ref, "approval": True}, None
        )
        if not jobs.move(owner, job, ("waiting",), "running"):
            raise AssertionError("Could not seed synthetic task")
        prompt = Prompt(
            kind="permission", title="模拟授权", detail="No command will be run"
        )
        if label == "Remote":
            prompt = Prompt(
                kind="question",
                title="模拟选择",
                questions=[
                    {
                        "id": "format",
                        "text": "选择文件格式",
                        "choices": [{"label": "PDF"}, {"label": "TXT"}],
                    }
                ],
            )
        return state.reviews.create(
            owner,
            "Demo",
            "OMP",
            prompt,
            job=job,
            ref=ref,
            timeout=240 if label == "Studio" else 300,
        )

    studio, remote = setup("Studio"), setup("Remote")
    paths = []
    with patch("device.catalog.roots", return_value={}):
        async with (
            studio.running(observe("Studio")) as a,
            remote.running(observe("Remote")) as b,
        ):
            try:
                for label, node, state in [
                    ("Studio", studio, a),
                    ("Remote", remote, b),
                ]:
                    name = f"WorkspaceTaskReview{label}.json"
                    invite(folder, name, node.config, state, GRANTS)
                    paths.append(folder / name)
                print("Ready for paired review tests", flush=True)
                while not (a.store.clients() and b.store.clients()):
                    await asyncio.sleep(0.1)
                first, second = a.store.clients()[0]["id"], b.store.clients()[0]["id"]
                assert first != second
                original = seed(a, first, "Studio")
                mismatch = seed(b, second, "Remote")
                print(
                    "Same job, thread, project and session on both pairings", flush=True
                )
                while True:
                    assert b.reviews.poll(mismatch) is None
                    reply = a.reviews.poll(original)
                    if reply is not None:
                        assert reply.action == "allow"
                        break
                    await asyncio.sleep(0.15)
                assert reads == ["Studio"]
                print("One approval collected after losing its receipt", flush=True)
                # Keep the original task running until the user explicitly opens the outcome.
                while len(reads) < 2:
                    assert b.reviews.poll(mismatch) is None
                    await asyncio.sleep(0.15)
                assert reads == ["Studio", "Studio"]
                if not a.engine.jobs.move(
                    first,
                    job,
                    ("running",),
                    "completed",
                    result="Studio completed once",
                ):
                    raise AssertionError("Could not finish the original task")
                while not changed.is_set():
                    assert b.reviews.poll(mismatch) is None
                    await asyncio.sleep(0.15)
                assert reads[:3] == ["Studio"] * 3 and reads[-1] == "Remote"
                assert replies == [("Studio", f"/api/reviews/{original}/reply")]
                print(
                    "Original result refreshed, no replay or decision on mismatched task",
                    flush=True,
                )
                while True:
                    answer = b.reviews.poll(mismatch)
                    if answer is not None:
                        assert answer.action == "answer" and answer.answers == {
                            "format": ["PDF"]
                        }
                        break
                    await asyncio.sleep(0.15)
                if not b.engine.jobs.move(
                    second, job, ("running",), "failed", error="timeout"
                ):
                    raise AssertionError("Could not finish the second task")
                while reads.count("Remote") < 3:
                    await asyncio.sleep(0.15)
                await asyncio.sleep(3)
                assert replies == [
                    ("Studio", f"/api/reviews/{original}/reply"),
                    ("Remote", f"/api/reviews/{mismatch}/reply"),
                ]
                for state, owner, key in [(a, first, original), (b, second, mismatch)]:
                    with state.store.db() as db:
                        row = db.execute(
                            "SELECT state,payload,reply FROM reviews WHERE owner=? AND id=?",
                            (owner, key),
                        ).fetchone()
                        assert tuple(row) == ("received", None, None)
                print(
                    "Only one answer after recheck, its task failed, both receipts redacted",
                    flush=True,
                )
            finally:
                for path in paths:
                    path.unlink(missing_ok=True)
                for state in (a, b):
                    for client in state.store.clients():
                        state.store.revoke(client["id"])
                    state.reviews.cleanup()
                print("Temporary pairings revoked", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--sim", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as tmp:
        asyncio.run(
            asyncio.wait_for(exercise(Path(tmp).resolve(), caches(args.sim, NAME)), 280)
        )
