"""A loopback-only coordinator and executor for the Workspace Plan QA simulator."""

import argparse
import asyncio
import json
import os
import queue
import subprocess
import sys
import threading
import time
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import uvicorn
from cryptography.fernet import Fernet
from fastapi import Response

from device import interactive
from device.api import create_app
from device.bark import provider_file
from device.cache_peers import CachePeer
from device.config import Settings, ensure_private
from device.identity import Store, certificate
from device.test_task_files import SCRIPT


def fixture(folder, kind, replies=False):
    home = folder / kind
    host = kind == "host"
    project = home / "QA"
    config = Settings(
        role="host" if host else "primary",
        name="Plan Host QA" if host else "Plan Mac QA",
        directory=home / "deliveries",
        gateway=home / "no-gateway" if host else None,
        projects={} if host else {"QA": project},
        resume=not host,
        port=17471 if host else 17472,
    )
    if not home.exists():
        config.initialize(home)
        if not host:
            project.mkdir(mode=0o700)
    else:
        saved = Settings.load(home)
        if saved.model_copy(update={"id": config.id}) != config:
            raise ValueError("Use a dedicated Plan QA directory")
        config = saved
    grants = {"chat"} if host else {"sessions", "resume", "files"}
    if replies and not host:
        grants = {"sessions", "replies"}
    if (
        home.is_symlink()
        or config.directory.is_symlink()
        or provider_file(home).exists()
        or (not host and (project.is_symlink() or any(project.iterdir())))
        or any(set(row["grants"]) != grants for row in Store(home).clients())
    ):
        raise ValueError("Unexpected QA node identity or capabilities")
    certificate(home, config)
    app = create_app(home, config)
    if any(p.address != "127.0.0.1" for p in app.state.plan_worker.trusted.all().values()):
        raise ValueError("Non-loopback peer")
    server = uvicorn.Server(
        uvicorn.Config(
            app,
            host="127.0.0.1",
            port=config.port,
            access_log=False,
            proxy_headers=False,
            log_level="warning",
            ssl_keyfile=str(home / "identity.key"),
            ssl_certfile=str(home / "identity.pem"),
        )
    )
    return server, app, config


def simulate_bark(cloud, simulator):
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "-j"]))
    if not any(
        d["udid"] == simulator and d["state"] == "Booted" and d["name"] == "Workspace Plan Alerts QA"
        for group in devices["devices"].values()
        for d in group
    ):
        raise ValueError("Use the dedicated Workspace Plan Alerts QA simulator")

    async def local_delivery(http, key, title, body, url, identifier, *, ttl):
        if key != "simulatedDeviceKey" or not 0 < ttl <= 300:
            return "rejected"
        kind = url.split("/")[2]
        if kind not in {"verify", "plan"} or not url.startswith("paw-workspace://"):
            return "rejected"
        if kind == "plan" and ("Plan Host QA" in body or "OpenClaw" in body or "QA" in title):
            return "rejected"
        result = await asyncio.to_thread(
            subprocess.run,
            ["xcrun", "simctl", "openurl", simulator, url],
            timeout=12,
            capture_output=True,
        )
        print("Simulated delivery", kind, result.returncode, flush=True)
        return "sent" if result.returncode == 0 else "rejected"

    bark = cloud.state.push.bark
    bark.post = local_delivery
    bark.secret = Fernet(Fernet.generate_key())


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, required=True)
    parser.add_argument("--replies", action="store_true")
    parser.add_argument("--alerts", metavar="SIMULATOR_UDID")
    args = parser.parse_args()
    os.umask(0o077)
    folder = args.home.resolve()
    if folder.name != "plan-qa":
        parser.error("Use a private plan-qa directory")
    ensure_private(folder)
    host, cloud, config = fixture(folder, "host")
    if args.alerts:
        simulate_bark(cloud, args.alerts)
    worker, node, local = fixture(folder, "worker", replies=args.replies)
    node.state.plan_worker.trusted.trust(CachePeer.describe(folder / "host", config))
    outages = queue.SimpleQueue()

    @cloud.middleware("http")
    async def update_reviewed_session(request, call_next):
        # Change the same idle session after the phone checks its local snapshot,
        # before it can register the first step on the loopback worker.
        if request.method == "POST" and request.url.path == "/api/plans":
            outline = await request.json()
            if outline.get("title", "").startswith("QA stale "):
                with source.open("a") as transcript:
                    transcript.write(json.dumps(rows[2]) + "\n")
                os.utime(source, (time.time() - 10,) * 2)
        return await call_next(request)

    @node.middleware("http")
    async def simulate_missed_status(request, call_next):
        # Fault injection is confined to one status read on the loopback worker.
        if request.url.path == "/api/status":
            try:
                deadline = outages.get_nowait()
            except queue.Empty:
                pass
            else:
                if time.monotonic() >= deadline:
                    return Response(status_code=503)
                outages.put(deadline)
        return await call_next(request)

    async def chat(settings, owner, thread, prompt, *args):
        assert settings.id == config.id
        # Script an external OMP turn through the synthetic chat. Only the temporary
        # transcript changes, so the worker still has to discover its real state.
        if prompt in {"Begin fixture turn", "End fixture turn"}:
            busy = prompt == "Begin fixture turn"
            with source.open("a") as transcript:
                transcript.write(json.dumps(rows[1 if busy else 2]) + "\n")
            return ("Fixture turn active" if busy else "Fixture turn ended"), 7
        await asyncio.sleep(2)
        if "fixture outage" in prompt:
            outages.put(time.monotonic() + 12)
        return "Host test complete", 7

    with TemporaryDirectory(dir=folder) as directory:
        source = Path(directory) / "sample.jsonl"
        blocks = [dict(type="thinking", thinking="excluded"), dict(type="text", text="QA answer only")]
        rows = [
            dict(type="session", id="test-omp", cwd=str(local.projects["QA"])),
            dict(type="message", message=dict(role="user", content="excluded")),
            dict(type="message", message=dict(role="assistant", stopReason="stop", content=blocks)),
        ]
        source.write_text("".join(json.dumps(row) + "\n" for row in rows))
        os.utime(source, (time.time() - 120,) * 2)
        with (
            patch("device.catalog.roots", return_value={"OMP": Path(directory)}),
            patch.dict("device.sessions.COMMANDS", {"OMP": sys.executable}),
            patch("device.interactive.adapter", return_value=(interactive.omp, ["-u", "-c", SCRIPT])),
            patch("device.execution.chat", chat),
            patch("device.bark.load_secret", return_value=None),
        ):
            thread = threading.Thread(target=worker.run, daemon=True)
            thread.start()
            try:
                host.run()
            finally:
                worker.should_exit = True
                thread.join(timeout=10)


if __name__ == "__main__":
    main()
