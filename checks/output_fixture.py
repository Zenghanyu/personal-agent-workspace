"""Loopback-only resumed session for iOS UI checks. No real CLI or model calls."""

import argparse
import asyncio
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import uvicorn
from cryptography.fernet import Fernet
from fastapi.responses import JSONResponse

from device import interactive
from device.api import create_app
from device.bark import Verification, provider_file
from device.config import Settings
from device.identity import Store
from device.task_files import GRANTS
from device.test_task_files import SCRIPT


def interrupt_test_reads(app):
    """Lose two status reads, then two history reads after relaunch, on a dedicated test turn."""
    remaining = {}

    @app.middleware("http")
    async def interrupt(request, call_next):
        response = await call_next(request)
        if request.method != "GET" or response.status_code != 200:
            return response
        path = request.url.path
        if path.startswith("/api/tasks/") and path.count("/") == 3:
            query = "SELECT id FROM jobs WHERE id=? AND prompt=?"
            key = path.rsplit("/", 1)[1]
        elif path == "/api/tasks" and "thread" in request.query_params:
            query = "SELECT id FROM jobs WHERE thread=? AND prompt=? AND state='completed'"
            key = request.query_params["thread"]
        else:
            return response
        with app.state.store.db() as db:
            row = db.execute(query, (key, "Continue OMP QA slow interrupted report")).fetchone()
        if row and remaining.setdefault(key, 2):
            remaining[key] -= 1
            print("Simulating unavailable " + ("history" if path == "/api/tasks" else "status"), flush=True)
            return JSONResponse({"detail": "fixture_unavailable"}, status_code=503)
        return response


def interrupt_test_decisions(app):
    """Exercise actual task controls, with failures scoped to synthetic approval prompts."""
    posts = {}
    reads = {}
    cases = {
        "Continue OMP QA slow receipt approval": ("approve",),
        "Continue OMP QA receipt decline": ("decline", "decline"),
        "Continue OMP QA receipt legacy": ("decline", "cancel"),
        "Continue OMP QA receipt expired": ("approve",),
    }

    @app.middleware("http")
    async def decide(request, call_next):
        path = request.url.path
        if not path.startswith("/api/tasks/"):
            return await call_next(request)
        key, _, action = path[len("/api/tasks/") :].partition("/")
        if request.method == "GET" and not action and reads.get(key, 0) > 0:
            reads[key] -= 1
            print("Dropped receipt lookup", flush=True)
            return JSONResponse({}, status_code=503)
        if request.method != "POST" or action not in {"approve", "decline", "cancel"}:
            return await call_next(request)
        with app.state.store.db() as db:
            row = db.execute("SELECT owner,prompt FROM jobs WHERE id=?", (key,)).fetchone()
        if not row or row["prompt"] not in cases:
            return await call_next(request)
        prompt = row["prompt"]
        expected = cases[prompt]
        index = posts.get(key, 0)
        posts[key] = index + 1
        if index >= len(expected) or expected[index] != action:
            print("Unexpected control or replay", flush=True)
            return JSONResponse({}, status_code=409)
        case = prompt.split()[-1]
        print(f"Decision fixture {case} {index + 1} {action}", flush=True)
        if case == "legacy" and not index:
            return JSONResponse({"detail": "Not Found"}, status_code=404)
        if case == "decline" and not index:
            return JSONResponse({}, status_code=503)
        if case == "expired":
            app.state.engine.jobs.move(row["owner"], key, ("waiting",), "cancelled")
        response = await call_next(request)
        if case in ("approval", "decline") and response.status_code == 200:
            reads[key] = 2
            return JSONResponse({}, status_code=503)
        return response


def configure_result_test(app, client, simulator):
    """Activate only a simulated subscription and route its URL back onto this QA simulator."""
    devices = json.loads(
        subprocess.check_output(["xcrun", "simctl", "list", "devices", "booted", "-j"])
    )["devices"]
    if not any(
        item["udid"] == simulator and item["name"] == "Workspace Output QA"
        for group in devices.values()
        for item in group
    ):
        raise RuntimeError("Expected the dedicated output simulator")
    relay = app.state.push
    bark = relay.bark
    owner = client["id"]

    async def fake_post(http, key, title, body, url, identifier, *, ttl):
        assert key == "fakeDeviceForOutputTests" and url.startswith("paw-workspace://result/")
        assert 0 < ttl <= 300 and owner not in url
        assert all(value not in title + body for value in ("OMP", "QA", "项目报告", "private"))
        print("Opening the result link after the task completed in the background", flush=True)
        await asyncio.to_thread(
            subprocess.run,
            ["xcrun", "simctl", "openurl", simulator, url],
            check=True,
            capture_output=True,
            timeout=10,
        )
        return "sent"

    bark.post = fake_post
    bark.disable(owner)
    with app.state.store.db() as db:
        db.execute("DELETE FROM bark_requests WHERE owner=?", (owner,))
    ticket, code = bark.reserve(client, "fakeDeviceForOutputTests")
    relay.confirm_bark(client, Verification(ticket=ticket["ticket"], code=code))
    print("Local-only result notification test ready", flush=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, required=True)
    parser.add_argument("--result-simulator")
    args = parser.parse_args()
    home = args.home.resolve(strict=True)
    os.umask(0o077)
    settings = Settings.load(home)
    clients = Store(home).clients()
    project = home / "QA"
    if not (
        settings.name == "Workspace Output QA"
        and settings.address == "127.0.0.1"
        and not settings.via_host
        and not provider_file(home).exists()
        and settings.projects == {"QA": project}
        and settings.resume
        and not any(
            [
                settings.previews,
                settings.web_projects,
                settings.gateway,
                settings.push,
                settings.terminal,
                settings.capture,
            ]
        )
        and not project.is_symlink()
        and not any(project.iterdir())
        and settings.directory.resolve() == home / "deliveries"
        and not settings.directory.is_symlink()
        and (not clients or len(clients) == 1 and set(clients[0]["grants"]) == GRANTS)
    ):
        parser.error("Use a dedicated Workspace Output QA loopback node with an empty QA project")
    with TemporaryDirectory(dir=home) as directory:
        path = Path(directory) / "sample.jsonl"
        path.write_text(
            json.dumps(dict(type="session", id="test-omp", cwd=str(project)))
            + "\n"
            + json.dumps(dict(type="message", message=dict(role="assistant", stopReason="stop")))
            + "\n"
        )
        os.utime(path, (time.time() - 90,) * 2)
        with (
            patch("device.catalog.roots", return_value={"OMP": Path(directory)}),
            patch.dict("device.sessions.COMMANDS", {"OMP": sys.executable}),
            patch("device.interactive.adapter", return_value=(interactive.omp, ["-u", "-c", SCRIPT])),
            patch(
                "device.bark.load_secret",
                return_value=Fernet(Fernet.generate_key()) if args.result_simulator else None,
            ),
        ):
            if args.result_simulator and len(clients) != 1:
                parser.error("Pair the dedicated simulator first")
            app = create_app(home, settings)
            interrupt_test_reads(app)
            interrupt_test_decisions(app)
            try:
                if args.result_simulator:
                    configure_result_test(app, clients[0], args.result_simulator)
                uvicorn.run(
                    app,
                    host="127.0.0.1",
                    port=settings.port,
                    ssl_keyfile=str(home / "identity.key"),
                    ssl_certfile=str(home / "identity.pem"),
                    log_level="warning",
                    access_log=False,
                    proxy_headers=False,
                )
            finally:
                if args.result_simulator:
                    app.state.push.bark.disable(clients[0]["id"])


if __name__ == "__main__":
    main()
