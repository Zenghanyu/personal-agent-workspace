"""Local-only dual-host fixture. Simulate one old plan link, without a push service."""

import argparse
import asyncio
import json
import os
import subprocess
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from checks.poll_fixture import service
from device.bark import url_for
from device.config import Settings, ensure_private
from device.identity import Store
from device.plans import Plan, pairing
from device.push import Alert
from device.test_plans import graph


def check_simulator(simulator):
    result = subprocess.check_output(["xcrun", "simctl", "list", "devices", "-j"])
    if not any(
        d["name"] == "Workspace Host Choice QA" and d["udid"] == simulator and d["state"] == "Booted"
        for group in json.loads(result)["devices"].values() for d in group
    ):
        raise ValueError("Use a booted Workspace Host Choice QA simulator")


async def exercise(root, invites, simulator):
    check_simulator(simulator)
    seen, reads = [], []
    sent = asyncio.Event()
    finished = asyncio.Event()

    def node(name, port):
        home = root / name
        cfg = Settings(role="host", name=name, port=port, directory=home / "deliveries",
                       gateway=home / "no-gateway")
        cfg.initialize(home)
        invitation = Store(home).invite(cfg, ["chat"])
        with (invites / f"WorkspaceHost{name}.json").open("x") as out:
            json.dump(invitation, out)
        app, server = service(home, cfg)

        @app.middleware("http")
        async def observe(request, call_next):
            if request.method == "GET" and request.url.path.startswith("/api/plans/"):
                reads.append(name)
            return await call_next(request)

        return cfg, app, server

    async def answer(settings, owner, thread, prompt, progress, activity, context):
        name = settings.name
        seen.append((name, thread, prompt))
        print("Synthetic message", len(seen), "on", name, flush=True)
        if len(seen) == 3:
            sent.set()
        if len(seen) >= 4:
            finished.set()
        return f"{name} {prompt}", 4

    cfg, alpha, a = node("Alpha", 17481)
    _, beta, b = node("Beta", 17482)
    with patch("device.execution.chat", answer):
        servers = [asyncio.create_task(server.serve()) for server in (a, b)]
        try:
            async with asyncio.timeout(180):
                while not (a.started and b.started):
                    await asyncio.sleep(0.1)
                print("Loopback pairings ready", flush=True)
                await sent.wait()
                owner = alpha.state.store.clients()[0]["id"]
                draft, _ = graph([pairing(cfg, owner)] * 2, [[], [0]])
                draft["title"] = "Alpha plan"
                alpha.state.board.create(owner, Plan.model_validate(draft))
                alert = Alert(owner, "plan", draft["id"], False, 0, "", 0, plan=draft["id"])
                await asyncio.sleep(4)
                check_simulator(simulator)
                await asyncio.to_thread(
                    subprocess.run, ["xcrun", "simctl", "openurl", simulator, url_for(alert)],
                    timeout=10, check=True, capture_output=True,
                )
                print("Opened simulated old plan alert", flush=True)
                await finished.wait()
                await asyncio.sleep(4)
                assert [(n, p) for n, _, p in seen] == [
                    ("Alpha", "First"), ("Alpha", "Second"), ("Beta", "Third"), ("Beta", "Fourth")
                ]
                assert seen[0][1] == seen[1][1] and len({t for _, t, _ in seen}) == 3
                assert reads and set(reads) == {"Alpha"}
                for app in (alpha, beta):
                    with app.state.engine.jobs.db() as db:
                        assert [row[0] for row in db.execute("SELECT state FROM jobs")] == ["completed"] * 2
                print("Old thread stayed on Alpha, new chats on Beta, only Alpha read the old plan")
        finally:
            a.should_exit = b.should_exit = True
            await asyncio.gather(*servers)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--invites", required=True, type=Path)
    parser.add_argument("--simulator", required=True)
    os.umask(0o077)
    options = parser.parse_args()
    ensure_private(options.invites)
    with TemporaryDirectory() as directory:
        asyncio.run(exercise(Path(directory), options.invites, options.simulator))
