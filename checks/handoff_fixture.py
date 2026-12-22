"""Two OMP sessions in the same project. No real agents or user data."""

import argparse
import asyncio
import json
import os
import time
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from fastapi.responses import JSONResponse

from checks.poll_fixture import service
from device.config import Settings, ensure_private
from device.identity import Store
from device.sessions import scan


def transcript(folder, project, name, text, stamp, busy=False):
    rows = [
        {"type": "session", "id": name, "cwd": str(project)},
        {
            "type": "message",
            "message": {
                "role": "assistant",
                "stopReason": "stop",
                "content": [
                    {"type": "thinking", "thinking": "excluded"},
                    {"type": "text", "text": text},
                ],
            },
        },
    ]
    if busy:
        rows.append(
            {"type": "message", "message": {"role": "user", "content": "excluded"}}
        )
    target = folder / f"{name}.jsonl"
    target.write_text("".join(json.dumps(row) + "\n" for row in rows))
    os.utime(target, (stamp, stamp))


async def exercise(root, invites, readonly, change):
    project, sessions, home = root / "project", root / "sessions", root / "node"
    project.mkdir()
    sessions.mkdir()
    now = int(time.time())
    transcript(sessions, project, "older", "Only original reply", now - 180)
    transcript(sessions, project, "newer", "Different reply", now - 60, busy=True)
    settings = Settings(
        role="primary",
        name="Studio QA",
        port=17483,
        projects={"Demo": project},
        directory=home / "deliveries",
        resume=True,
    )
    settings.initialize(home)
    grants = ["sessions", "replies"] + ([] if readonly else ["resume"])
    with (invites / "WorkspaceHandoff.json").open("x") as file:
        json.dump(Store(home).invite(settings, grants), file)

    with (
        patch("device.catalog.roots", return_value={"OMP": sessions}),
        patch("device.sessions.agent_command", return_value="never-execute"),
        patch("device.tasks.Engine.schedule", side_effect=AssertionError) as scheduled,
    ):
        app, server = service(home, settings)
        newer, older = scan(settings).values()
        assert newer.state == "busy" and older.state == "idle"
        assert older.identifier == "older"
        finished = asyncio.Event()
        reads, submissions, unexpected, previews = [], [], [], []
        revision = now - (120 if change else 180)

        @app.middleware("http")
        async def inspect(request, call_next):
            path = request.url.path
            if path == "/api/sessions" and request.query_params.get("fresh") == "true":
                previews.append(len(reads))
            if request.method == "GET" and path.endswith("/replies"):
                if path != f"/api/sessions/{older.ref}/replies":
                    unexpected.append("wrong session")
                    return JSONResponse({"detail": "unexpected_session"}, 403)
                if not reads:
                    reads.append(503)
                    return JSONResponse({"detail": "unavailable"}, 503)
                result = await call_next(request)
                reads.append(result.status_code)
                if change and len(reads) == 2:
                    transcript(sessions, project, "older", "Updated reply", revision)
                if readonly and len(reads) >= 3:
                    finished.set()
                return result
            if request.method == "GET" or path == "/api/pair":
                return await call_next(request)
            if not readonly and request.method == "POST":
                if path == "/api/tasks" and not submissions:
                    body = await request.json()
                    if (
                        len(reads) >= 3
                        and body.get("mode") == "assisted"
                        and body.get("project") == "Demo"
                        and body.get("ref") == older.ref
                        and body.get("prompt") == "Only my draft"
                        and body.get("sessionUpdated") == revision
                    ):
                        result = await call_next(request)
                        submissions.append(result.status_code)
                        return result
                if path.startswith("/api/tasks/") and path.endswith("/decline"):
                    result = await call_next(request)
                    if result.status_code == 200:
                        finished.set()
                    return result
            unexpected.append("unexpected action")
            return JSONResponse({"detail": "unexpected_action"}, 403)

        task = asyncio.create_task(server.serve())
        try:
            async with asyncio.timeout(180):
                while not server.started:
                    await asyncio.sleep(0.1)
                print("Loopback pairings ready", flush=True)
                await finished.wait()
                await asyncio.sleep(2)
                assert not unexpected, unexpected
                assert reads[:3] == [503, 200, 200], reads
                assert previews == (
                    [] if readonly else [2, 3, 4] if change else [2, 3]
                ), previews
                assert submissions == ([] if readonly else [200]), submissions
                with app.state.engine.jobs.db() as db:
                    states = [row[0] for row in db.execute("SELECT state FROM jobs")]
                assert states == ([] if readonly else ["cancelled"]), states
                scheduled.assert_not_called()
                print("Reads", reads, "submissions", submissions, "no executions")
        finally:
            server.should_exit = True
            await task


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--invites", required=True, type=Path)
    variants = parser.add_mutually_exclusive_group()
    variants.add_argument("--readonly", action="store_true")
    variants.add_argument("--change", action="store_true")
    options = parser.parse_args()
    os.umask(0o077)
    ensure_private(options.invites)
    with TemporaryDirectory() as directory:
        asyncio.run(
            exercise(
                Path(directory).resolve(),
                options.invites,
                options.readonly,
                options.change,
            )
        )
