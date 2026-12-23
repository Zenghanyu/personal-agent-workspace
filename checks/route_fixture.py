"""Two loopback nodes with the same project and a session that changes mid-send."""

import argparse
import asyncio
import json
import os
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from fastapi.responses import JSONResponse

from checks.poll_fixture import service
from device.config import Settings, ensure_private
from device.identity import Store
from device.sessions import Session


async def exercise(root, invites, *, quoted=False):
    project = "Cloud Codex CLI" if quoted else "shared"
    revisions = {"Studio": 1797970200.1234567, "Cloud": 1797970500.25}
    # References belong to the pairing. Imported histories can have identical IDs.
    refs = {"Studio": "a" * 32, "Cloud": "a" * 32}
    previews, writes, results, rejected = [], [], [], asyncio.Event()

    def scan(settings):
        folder = settings.projects[project]
        ref = refs[settings.name]
        return {
            ref: Session(
                ref,
                "OMP",
                project,
                revisions[settings.name],
                "idle",
                "synthetic",
                folder,
                folder / "session.jsonl",
                "never-execute",
            )
        }

    def node(label, port):
        home = root / label
        primary = label == "Studio"
        settings = Settings(
            role="primary" if primary else "host",
            name=label,
            port=port,
            projects={project: home / "shared"},
            directory=home / "deliveries",
            resume=True,
            gateway=None if primary else home / "stub.json",
        )
        settings.initialize(home)
        settings.projects[project].mkdir(mode=0o700)
        grants = ["sessions", "resume"] + ([] if primary else ["chat"])
        invite = Store(home).invite(settings, grants)
        with (invites / f"WorkspaceRoute{label}.json").open("x") as file:
            json.dump(invite, file)
        app, server = service(home, settings)

        @app.middleware("http")
        async def record(request, call_next):
            path = request.url.path
            if request.method != "POST" or path == "/api/pair":
                return await call_next(request)
            if path == "/api/route":
                body = await request.json()
                previews.append((label, [s["ref"] for s in body["sessions"]]))
                if quoted and (
                    body["prompt"] not in ("继续", "Continue")
                    or [s["project"] for s in body["sessions"]] != [project]
                    or [s["tool"] for s in body["sessions"]] != ["OMP"]
                ):
                    return JSONResponse({"detail": "unexpected_preview"}, 403)
                return await call_next(request)
            if path == "/api/tasks":
                task = await request.json()
                writes.append(label)
                if (
                    not primary
                    or task.get("mode") != "assisted"
                    or task.get("ref") != refs[label]
                    or task.get("project") != project
                    or quoted and task.get("prompt") != 'Continue Studio OMP project "Cloud Codex CLI"'
                    or task.get("sessionUpdated") != revisions[label]
                ):
                    return JSONResponse({"detail": "unexpected_submission"}, 403)
                if len(writes) == 1:
                    revisions[label] += 30
                response = await call_next(request)
                results.append(response.status_code)
                print(label, "submission", response.status_code, flush=True)
                return response
            if primary and path.startswith("/api/tasks/") and path.endswith("/decline"):
                response = await call_next(request)
                if response.status_code == 200:
                    rejected.set()
                return response
            return JSONResponse({"detail": "not_granted"}, 403)

        return app, server

    studio, a = node("Studio", 17481)
    cloud, b = node("Cloud", 17482)
    with (
        patch("device.sessions.scan", side_effect=scan),
        patch(
            "device.tasks.Engine.schedule",
            side_effect=AssertionError("No execution allowed"),
        ) as scheduled,
    ):
        servers = [asyncio.create_task(server.serve()) for server in (a, b)]
        try:
            async with asyncio.timeout(180):
                while not (a.started and b.started):
                    await asyncio.sleep(0.1)
                print("Loopback pairings ready", flush=True)
                await rejected.wait()
                await asyncio.sleep(1)
                assert previews and all(
                    v == ("Studio", [refs["Studio"]]) for v in previews
                ), previews
                assert writes == ["Studio", "Studio"] and results == [409, 200], results
                for app, states in ((studio, ["cancelled"]), (cloud, [])):
                    with app.state.engine.jobs.db() as db:
                        assert [
                            row[0] for row in db.execute("SELECT state FROM jobs")
                        ] == states
                scheduled.assert_not_called()
                print(
                    "Only Studio previewed, stale request refused, one task declined, no executions"
                )
        finally:
            a.should_exit = b.should_exit = True
            await asyncio.gather(*servers)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--invites", required=True, type=Path)
    parser.add_argument("--quoted", action="store_true", help="Use a project named after a device and a different tool")
    os.umask(0o077)
    options = parser.parse_args()
    ensure_private(options.invites)
    with TemporaryDirectory() as directory:
        asyncio.run(exercise(Path(directory), options.invites, quoted=options.quoted))
