"""Exercise read-only activity refresh against synthetic OMP events on loopback."""

import argparse
import asyncio
import json
import os
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

from fastapi.responses import JSONResponse

from checks.cache_fixture import Node, caches, invite

LABEL = "Workspace Activity QA"
INVITATION = "WorkspaceActivity.json"


async def exercise(root, folder):
    node = Node(root, "primary", "Studio Activity")
    project, source = root / "demo", root / "omp"
    project.mkdir()
    source.mkdir()
    node.config.projects = {"Demo": project}
    path = source / "sample.jsonl"
    path.write_text(json.dumps(dict(type="session", id="sample", cwd=str(project))) + "\n")

    def append(**message):
        with path.open("a") as target:
            target.write(json.dumps(dict(type="message", message=message)) + "\n")
        os.utime(path, (time.time() - 6,) * 2)

    def reply(text):
        append(role="assistant", stopReason="stop", content=[dict(type="text", text=text)])

    reply("Earlier answer")
    append(role="user", content="excluded private request")
    append(role="assistant", stopReason="toolUse", content=[dict(type="toolCall", name="excluded")])
    opened = asyncio.Event()
    seen = {event: asyncio.Event() for event in ("result", "end", "revoked")}
    invalid = []

    def install(app):
        @app.middleware("http")
        async def observe(request, call_next):
            route = request.url.path
            if request.method != "GET" and route != "/api/pair":
                invalid.append("write")
                return JSONResponse({"detail": "read_only"}, 403)
            response = await call_next(request)
            if response.status_code != 200:
                return response
            if route.endswith("/replies"):
                opened.set()
            if route == "/api/sessions":
                items = list(app.state.catalog.entries.values())
                if len(items) == 1 and items[0].activity:
                    step = items[0].activity[-1]
                    if step in ("result", "end"):
                        seen[step].set()
            if route == "/api/status":
                phones = app.state.store.clients()
                if len(phones) == 1 and not phones[0]["grants"]:
                    seen["revoked"].set()
            return response

    with patch("device.catalog.roots", return_value={"OMP": source}), patch(
        "device.sessions.agent_command", return_value=None
    ):
        async with node.running(install) as state:
            invite(folder, INVITATION, node.config, state, ["sessions", "replies"])
            try:
                print("Ready for testPrepareSessionActivity and testSessionActivity", flush=True)
                await opened.wait()
                (phone,) = state.store.clients()
                append(role="toolResult", content="excluded tool output")
                await seen["result"].wait()
                print("Phone fetched a tool return", flush=True)
                await asyncio.sleep(6)
                reply("Current answer")
                await seen["end"].wait()
                print("Phone fetched the end of this turn", flush=True)
                await asyncio.sleep(7)
                removed = state.store.set_grants(phone["id"], [])
                assert removed
                await seen["revoked"].wait()
                await asyncio.sleep(5)
                assert not invalid
                print("Access removed and refreshed, no task submissions", flush=True)
            finally:
                for client in state.store.clients():
                    state.store.revoke(client["id"])
                (folder / INVITATION).unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--sim", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as scratch:
        asyncio.run(asyncio.wait_for(exercise(Path(scratch).resolve(), caches(args.sim, LABEL)), timeout=185))
