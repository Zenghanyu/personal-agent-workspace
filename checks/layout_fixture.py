"""Local visual tests only. No access to real agents, terminals or screen streams."""
import argparse
import asyncio
import os
import signal
import tempfile
import time
import uuid
from pathlib import Path
from unittest.mock import patch

from fastapi.responses import JSONResponse

from checks.cache_fixture import Node, caches, invite
from device.access import capabilities
from device.sessions import Session


async def verify(root, folder):
    mac = Node(root, "primary", "Studio")
    host = Node(root, "host", "Cloud")
    host.config.gateway = root / "no-gateway"
    mac.config.terminal = True
    mac.config.resume = True
    mac.config.capture = Path("mac/.build/release/WorkspaceCapture").resolve()
    activity = {}
    now = time.time()
    for i, (name, tool) in enumerate((("Workspace", "Codex CLI"), ("Portfolio", "OMP"))):
        project = root / name
        project.mkdir(mode=0o700)
        mac.config.projects[name] = project
        ref = str(i + 1) * 32
        activity[ref] = Session(ref, tool, name, now - 120 - i * 480, "idle", "test",
                                project, project / "sample", "disabled", ("tool", "result", "reply", "end"))
    for name in ("Release Notes.txt", "Summary.csv"):
        (mac.config.directory / name).write_text("Layout test only")
    assert {"terminal", "screen"} <= capabilities(mac.config)

    def restrict(app):
        @app.middleware("http")
        async def local(request, call_next):
            route = request.url.path
            if request.method == "POST" and route == "/api/pair":
                response = await call_next(request)
                if response.status_code == 200 and app.state.settings.role == "host":
                    owner = app.state.store.clients()[0]["id"]
                    jobs = app.state.engine.jobs
                    for prompt in ("整理本周的项目进度", "汇总今天的代码变更"):
                        item = dict(id=str(uuid.uuid4()), thread=str(uuid.uuid4()),
                                    prompt=prompt, mode="autonomous")
                        jobs.insert(owner, item, dict(action="chat", approval=True), None)
                        assert jobs.move(owner, item["id"], ["waiting"], "completed", result="测试摘要")
                return response
            if (request.method != "GET" or not route.startswith("/api/") or
                    any(word in route for word in ("screen", "terminal", "preview", "monitor", "stream"))):
                return JSONResponse({"detail": "fixture_read_only"}, 403)
            return await call_next(request)

    def scan(settings):
        return activity if settings.role == "primary" else {}

    with patch("device.sessions.scan", side_effect=scan):
        async with mac.running(restrict) as first, host.running(restrict) as second:
            invite(folder, "LayoutStudio.json", mac.config, first, ["files", "sessions", "resume", "screen", "terminal"])
            invite(folder, "LayoutCloud.json", host.config, second, ["chat", "files"])
            # Xcode can replace the app's data-container path between test suites.
            # Handle termination here so both servers and their grants are cleaned up.
            stopped = asyncio.Event()
            loop = asyncio.get_running_loop()
            previous = signal.signal(signal.SIGTERM, lambda *_: loop.call_soon_threadsafe(stopped.set))
            try:
                print("Layout fixture ready", flush=True)
                await asyncio.wait_for(stopped.wait(), timeout=1200)
            except asyncio.TimeoutError:
                pass
            finally:
                signal.signal(signal.SIGTERM, previous)
                for state in (first, second):
                    for row in state.store.clients():
                        state.store.revoke(row["id"])
                for name in ("LayoutStudio.json", "LayoutCloud.json"):
                    (folder / name).unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--sim", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as scratch:
        cache = caches(args.sim, "Workspace Visual QA")
        asyncio.run(verify(Path(scratch).resolve(), cache))
