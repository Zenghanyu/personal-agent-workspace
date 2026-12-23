"""Pair a dedicated simulator to a disposable desktop, never a live node."""

import argparse
import asyncio
import json
import os
import subprocess
import sys
import threading
import time
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import UUID

from fastapi.responses import Response

from desktop.bundle_check import sample_session
from desktop.node import DesktopNode
from desktop.test_node import ephemeral_settings
from device import interactive
from device.api import create_app
from device.test_task_files import SCRIPT

NAME = "Workspace Access QA"
STEPS = (
    "project", "read", "preview", "add", "resume",
    "hold", "readonly", "release", "holdError", "withdraw", "releaseError", "done",
)


class DelayedPoll:
    """Keep a real pre-withdrawal status response in flight during a second check."""

    def __init__(self):
        self.arm = threading.Event()
        self.waiting = threading.Event()
        self.release = threading.Event()
        self.fail = False

    def hold(self, *, fail):
        self.waiting.clear()
        self.release.clear()
        self.fail = fail
        self.arm.set()

    def app(self, *args):
        application = create_app(*args)

        @application.middleware("http")
        async def pause(request, call_next):
            response = await call_next(request)
            if request.url.path == "/api/status" and self.arm.is_set() and response.status_code == 200:
                self.arm.clear()
                self.waiting.set()
                if not await asyncio.to_thread(self.release.wait, 20):
                    raise TimeoutError("Old poll was never released")
                if self.fail:
                    return Response(status_code=503)
            return response

        return application


def caches(simulator):
    devices = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "-j"]))
    if not any(
        item["udid"].upper() == simulator and item["name"] == NAME and item["state"] == "Booted"
        for group in devices["devices"].values()
        for item in group
    ):
        raise SystemExit(f"Requires a dedicated running {NAME} simulator")
    path = subprocess.check_output(
        ["xcrun", "simctl", "get_app_container", simulator, "app.personalagent.workspace", "data"],
        text=True,
    ).strip()
    return Path(path) / "Library/Caches"


def exercise(node, project, simulator, adapter, poll):
    # Signal files exist only inside this simulator's container. No admin HTTP API.
    cache = caches(simulator)
    signals = ["WorkspaceAccessQA-" + step for step in STEPS]
    invite = cache / "WorkspaceAccessQA.json"
    if any(os.path.lexists(cache / path) for path in [invite.name, *signals]):
        raise SystemExit("Use a clean Workspace Access QA simulator")
    node.start(name=NAME, role="primary")
    with invite.open("x", encoding="utf-8") as stream:
        json.dump(node.invite({"files"}), stream)
    print("Ready for PairTests on loopback", flush=True)
    client = None
    review = None
    try:
        deadline = time.monotonic() + 240
        while not node.store.clients():
            if time.monotonic() >= deadline:
                raise TimeoutError("pairing")
            time.sleep(0.2)
        # XCTest can relocate the app's data container while deploying the test build.
        cache = caches(simulator)
        print("Paired and located simulator cache", flush=True)
        for step, name in zip(STEPS, signals, strict=True):
            signal = cache / name
            deadline = time.monotonic() + 40
            while not signal.is_file() or signal.is_symlink():
                if time.monotonic() >= deadline:
                    raise TimeoutError(step)
                time.sleep(0.05)
            clients = node.store.clients()
            if step == "done":
                if clients:
                    raise RuntimeError("Expected the simulator to unpair")
                adapter.assert_called_once()
                (session,) = adapter.call_args.args
                if session.project != "移动端" or session.cwd != project.parent / "Mobile":
                    raise RuntimeError("Wrong project selected")
            else:
                (record,) = clients
                if client is not None and record["id"] != client:
                    raise RuntimeError("Unexpected second enrollment")
                client = record["id"]
                if step == "project":
                    node.add_project(project)
                elif step == "preview":
                    second, _ = sample_session(project.parent, "Mobile", "qa-mobile")
                    review = node.preview_project(second, "移动端")
                    if review.phones != ((client, ("replies", "sessions")),):
                        raise RuntimeError("Incorrect phone or scope")
                elif step == "add":
                    node.add_reviewed_project(review)
                elif step in ("hold", "holdError"):
                    poll.hold(fail=step == "holdError")
                elif step in ("readonly", "withdraw"):
                    if not poll.waiting.wait(10):
                        raise TimeoutError("The first status check was not captured")
                    remaining = {"files"}
                    if step == "readonly":
                        (project.parent / "Mobile").rename(project.parent / "Moved")
                        remaining.add("sessions")
                    node.change_permissions(record, node.available(record), remaining)
                elif step in ("release", "releaseError"):
                    poll.release.set()
                else:
                    grants = {
                        "read": {"files", "sessions", "replies"},
                        "resume": {"files", "sessions", "resume"},
                    }
                    node.change_permissions(record, node.available(), grants[step])
            print("Completed", step, flush=True)
            signal.unlink()
    finally:
        invite.unlink(missing_ok=True)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--simulator", required=True, type=UUID)
    args = parser.parse_args()
    os.umask(0o077)
    simulator = str(args.simulator).upper()
    with TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        project, roots = sample_session(root)
        transcript = roots["OMP"] / "sample.jsonl"
        message = dict(
            role="assistant", stopReason="stop", content=[dict(type="text", text="Fixture ready")]
        )
        with transcript.open("a", encoding="utf-8") as stream:
            stream.write(json.dumps(dict(type="message", message=message)) + "\n")
        os.utime(transcript, (time.time() - 30,) * 2)
        node = DesktopNode(root / "node")
        poll = DelayedPoll()
        with (
            patch("desktop.node.create_app", poll.app),
            patch("desktop.node.local_address", return_value="127.0.0.1"),
            patch("desktop.node.new_settings", ephemeral_settings),
            patch("device.catalog.roots", return_value=roots),
            patch.dict("device.sessions.COMMANDS", {"OMP": sys.executable}),
            patch(
                "device.interactive.adapter", return_value=(interactive.omp, ["-u", "-c", SCRIPT])
            ) as adapter,
        ):
            try:
                exercise(node, project, simulator, adapter, poll)
            finally:
                poll.release.set()
                node.close()


if __name__ == "__main__":
    main()
