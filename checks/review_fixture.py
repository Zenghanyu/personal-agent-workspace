"""Pair the optional Swift review test with three synthetic local hook events."""

import argparse
import json
import os
import subprocess
import sys
import time
import uuid
from pathlib import Path

from device.config import Settings
from device.identity import Store
from device.reviews import Reviews


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", required=True, type=Path)
    parser.add_argument("--cache", required=True, type=Path)
    args = parser.parse_args()
    os.umask(0o077)
    settings = Settings.load(args.home)
    if settings.address != "127.0.0.1" or settings.via_host or not settings.projects:
        parser.error("Use a disposable loopback node with a sample project.")
    store = Store(args.home)
    previous = {item["id"] for item in store.clients()}
    invite = store.invite(settings, ["review"])
    path = args.cache / "WorkspaceReviewTest.json"
    with path.open("x") as file:
        json.dump(invite, file)
    deadline = time.monotonic() + 180
    while time.monotonic() < deadline:
        matching = [
            row["id"]
            for row in store.clients()
            if row["name"] == "review-simulator"
            and row["grants"] == ["review"]
            and row["id"] not in previous
        ]
        if len(matching) == 1:
            break
        time.sleep(0.25)
    else:
        raise TimeoutError("Simulator did not pair")

    queue = Reviews(store, settings)
    project = next(iter(settings.projects))
    queue.route(matching[0], project)

    def hook(tool, event, action, params):
        data = dict(
            cwd=str(next(iter(settings.projects.values())).resolve()),
            session_id=str(uuid.uuid4()),
            hook_event_name=event,
            tool_name=action,
            tool_input=params,
        )
        proc = subprocess.run(
            [
                sys.executable,
                "-m",
                "device.hooks",
                "--home",
                str(args.home),
                "--client",
                matching[0],
                "--tool",
                tool,
                "--timeout",
                "25",
            ],
            check=True,
            input=json.dumps(data),
            text=True,
            capture_output=True,
            timeout=35,
        )
        return json.loads(proc.stdout)["hookSpecificOutput"]

    for action in ("allow", "deny"):
        result = hook("Codex CLI", "PermissionRequest", "Bash", {"command": "git status"})
        assert result["decision"] == {"behavior": action}
    result = hook(
        "Claude Code",
        "PreToolUse",
        "AskUserQuestion",
        dict(
            questions=[
                dict(header="平台", question="选择平台", options=[dict(label="iOS"), dict(label="Mac")])
            ]
        ),
    )
    assert result["updatedInput"]["answers"] == {"选择平台": "iOS"}
    queue.unroute(matching[0], project)
    print("Three phone decisions reached their original hooks.")


if __name__ == "__main__":
    main()
