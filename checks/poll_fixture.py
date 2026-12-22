"""Two disposable review nodes. One stalls while the other needs foreground heartbeats."""

import argparse
import asyncio
import json
import os
import time
from itertools import pairwise
from pathlib import Path
from tempfile import TemporaryDirectory

import uvicorn

from device.api import create_app
from device.config import Settings, ensure_private
from device.identity import Store
from device.reviews import Prompt


def fixture(root, label, port, invites):
    home = root / label
    settings = Settings(
        role="primary" if label == "Slow" else "secondary",
        name=f"Poll {label} QA",
        port=port,
        projects={"Workspace": home / "Workspace"},
        directory=home / "deliveries",
    )
    settings.initialize(home)
    settings.projects["Workspace"].mkdir(mode=0o700)
    invite = Store(home).invite(settings, ["review"])
    with (invites / f"WorkspacePoll{label}.json").open("x") as file:
        json.dump(invite, file)
    return service(home, settings)


def service(home, settings):
    app = create_app(home, settings)
    server = uvicorn.Server(
        uvicorn.Config(
            app,
            host="127.0.0.1",
            port=settings.port,
            proxy_headers=False,
            access_log=False,
            ssl_keyfile=str(home / "identity.key"),
            ssl_certfile=str(home / "identity.pem"),
            log_level="warning",
        )
    )
    return app, server


async def ask(node, title, *, return_to_desktop=False):
    queue = node.state.reviews
    owner = node.state.store.clients()[0]["id"]
    queue.route(owner, "Workspace")
    while not queue.present(owner):
        await asyncio.sleep(0.1)
    prompt = Prompt(kind="permission", title=title, detail="Simulated only")
    result = await queue.ask(
        owner, "Workspace", "Codex CLI", prompt, online=True, timeout=45
    )
    if return_to_desktop:
        assert result is None, (
            "Expected return to desktop after losing foreground presence"
        )
    else:
        assert result is not None and result.action == "deny", "Expected rejection"


def states(node):
    with node.state.reviews.db() as db:
        return [
            row[0] for row in db.execute("SELECT state FROM reviews ORDER BY created")
        ]


async def lifecycle(slow, fast):
    await ask(slow, "切到后台后交回电脑", return_to_desktop=True)
    assert states(slow) == ["cancelled"]
    print("Foreground-only request returned to desktop", flush=True)
    first = slow.state.store.clients()
    other = fast.state.store.clients()
    async with asyncio.timeout(45):
        await ask(slow, "解除模拟配对时关闭请求")
        assert (
            first
            and not slow.state.store.clients()
            and states(slow) == ["cancelled", "cancelled"]
        )
        await ask(fast, "保留的副设备")
        assert other == fast.state.store.clients() and states(fast) == ["received"]
        print(
            "Resumed, removed primary and processed the retained pairing only",
            flush=True,
        )


async def restart_or_remove(root, invites, remove):
    slow, a = fixture(root, "Slow", 17477, invites)
    fast, b = fixture(root, "Fast", 17478, invites)
    servers = [a, b]
    tasks = [asyncio.create_task(s.serve()) for s in servers]

    try:
        async with asyncio.timeout(180):
            while not (a.started and b.started):
                await asyncio.sleep(0.1)
            print("Loopback pairings ready", flush=True)
            while not fast.state.store.clients():
                await asyncio.sleep(0.1)
            if remove:
                await lifecycle(slow, fast)
                return
            original = slow.state.store.clients()
            assert len(original) == 1
            a.should_exit = True
            await tasks[0]
            print("Primary service offline", flush=True)
            await ask(fast, "副设备可以继续工作")
            assert states(fast) == ["received"]
        async with asyncio.timeout(25):
            home = root / "Slow"
            resumed, c = service(home, Settings.load(home))
            servers.append(c)
            tasks.append(asyncio.create_task(c.serve()))
            print("Restarted original service", flush=True)
            await ask(resumed, "主设备重新上线")
            assert states(resumed) == ["received"]
            assert original == resumed.state.store.clients()
            print("Both decisions received, original pairing retained", flush=True)
    finally:
        for server in servers:
            server.should_exit = True
        await asyncio.gather(*tasks)


async def exercise(root, invites):
    slow, a = fixture(root, "Slow", 17477, invites)
    fast, b = fixture(root, "Fast", 17478, invites)
    held = set()
    release = asyncio.Event()
    inbox = asyncio.Event()
    beats, history, posts = [], [], []

    @slow.middleware("http")
    async def stall(request, call_next):
        path = request.url.path
        # Preparation pairs Slow first. Stall only after both nodes have been paired.
        if path in {"/api/reviews", "/api/tasks"} and fast.state.store.clients():
            held.add(path)
            await release.wait()
        return await call_next(request)

    @fast.middleware("http")
    async def record(request, call_next):
        response = await call_next(request)
        path = request.url.path
        if response.status_code == 200:
            if path == "/api/reviews" and "identifier" not in request.query_params:
                beats.append(time.monotonic())
                inbox.set()
            if path == "/api/tasks":
                history.append(time.monotonic())
        if request.method == "POST" and path != "/api/pair":
            posts.append((path, response.status_code))
        return response

    servers = [asyncio.create_task(s.serve()) for s in (a, b)]
    try:
        async with asyncio.timeout(180):
            while not (a.started and b.started):
                await asyncio.sleep(0.1)
            print("Loopback pairings ready", flush=True)
            await inbox.wait()
        queue = fast.state.reviews
        owner = fast.state.store.clients()[0]["id"]
        queue.route(owner, "Workspace")
        async with asyncio.timeout(38):
            while held != {"/api/reviews", "/api/tasks"}:
                await asyncio.sleep(0.1)
            start = time.monotonic()
            await asyncio.sleep(0.5)
            for title in ("第一条模拟请求", "第二条模拟请求"):
                prompt = Prompt(kind="permission", title=title, detail="Simulated only")
                answer = await queue.ask(
                    owner, "Workspace", "Codex CLI", prompt, online=True, timeout=30
                )
                assert answer is not None, (
                    "Active phone lost the 15-second foreground lease"
                )
                assert answer.action == "deny"
                if len(posts) == 1:
                    while time.monotonic() - start < 16:
                        assert queue.present(owner), "Healthy device heartbeat expired"
                        await asyncio.sleep(0.25)
            assert len(posts) == 2 and len(set(posts)) == 2
            assert all(p.endswith("/reply") and status == 200 for p, status in posts)
            assert any(start + 10 < stamp < start + 20 for stamp in history)
            assert len(beats) >= 5 and max(v - u for u, v in pairwise(beats)) < 10
            with queue.db() as db:
                assert (
                    db.execute(
                        "SELECT count(*) FROM reviews WHERE state='received'"
                    ).fetchone()[0]
                    == 2
                )
            print(
                "Two requests received once. Healthy inbox polls:",
                len(beats),
                flush=True,
            )
    finally:
        print(
            "Slow reads held:",
            sorted(held),
            "healthy polls:",
            len(beats),
            "writes:",
            len(posts),
            flush=True,
        )
        release.set()
        a.should_exit = b.should_exit = True
        await asyncio.gather(*servers)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--invites", required=True, type=Path)
    modes = parser.add_mutually_exclusive_group()
    modes.add_argument("--reconnect", action="store_true")
    modes.add_argument("--lifecycle", action="store_true")
    os.umask(0o077)
    args = parser.parse_args()
    ensure_private(args.invites)
    with TemporaryDirectory() as folder:
        if args.reconnect or args.lifecycle:
            asyncio.run(restart_or_remove(Path(folder), args.invites, args.lifecycle))
        else:
            asyncio.run(exercise(Path(folder), args.invites))
