"""Pair a dedicated simulator to a disposable desktop, never a live node."""

import argparse
import json
import os
import subprocess
import sys
import time
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch
from uuid import UUID

from desktop.bundle_check import sample_session
from desktop.node import DesktopNode
from desktop.test_node import ephemeral_settings
from device import interactive
from device.test_task_files import SCRIPT

NAME = "Workspace Access QA"
STEPS = ("project", "read", "preview", "add", "resume", "withdraw", "done")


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


def exercise(node, project, simulator, adapter):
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
                else:
                    grants = {
                        "read": {"files", "sessions", "replies"},
                        "resume": {"files", "sessions", "resume"},
                        "withdraw": {"files"},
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
        with (
            patch("desktop.node.local_address", return_value="127.0.0.1"),
            patch("desktop.node.new_settings", ephemeral_settings),
            patch("device.catalog.roots", return_value=roots),
            patch.dict("device.sessions.COMMANDS", {"OMP": sys.executable}),
            patch(
                "device.interactive.adapter", return_value=(interactive.omp, ["-u", "-c", SCRIPT])
            ) as adapter,
        ):
            try:
                exercise(node, project, simulator, adapter)
            finally:
                node.close()


if __name__ == "__main__":
    main()
