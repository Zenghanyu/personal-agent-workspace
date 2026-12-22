"""Drive review UI on a dedicated iOS simulator and a local review-only fixture."""

import argparse
import json
import subprocess
import time
from pathlib import Path

from device.config import Settings
from device.identity import Store
from device.reviews import Prompt, Reviews


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, required=True)
    parser.add_argument("--simulator", required=True)
    args = parser.parse_args()
    settings = Settings.load(args.home)
    store = Store(args.home)
    peers = store.clients()
    if not (
        settings.address == "127.0.0.1"
        and not settings.via_host
        and settings.name == "Workspace Alert QA"
        and list(settings.projects) == ["Workspace"]
        and len(peers) == 1
        and peers[0]["grants"] == ["review"]
    ):
        parser.error("Requires a disposable loopback node with one review-only simulator pairing")
    queue = Reviews(store, settings)
    client = peers[0]["id"]
    queue.route(client, "Workspace")

    def wait_until(test, limit):
        end = time.monotonic() + limit
        while time.monotonic() < end:
            answer = test()
            if answer:
                return answer
            time.sleep(0.25)
        raise TimeoutError("Simulator missed a fixture step")

    def send(tool, **fields):
        return queue.create(client, "Workspace", tool, Prompt(**fields), timeout=110)

    try:
        start = time.time()

        def active():
            with store.db() as db:
                return db.execute(
                    "SELECT 1 FROM review_presence WHERE owner=? AND last_poll>?", (client, start)
                ).fetchone()

        wait_until(active, 125)
        print("Simulator connected", flush=True)
        time.sleep(20)
        first = send(
            "Claude Code",
            kind="question",
            title="测试问题",
            questions=[dict(id="tool", text="开发语言？", allowText=True)],
        )
        print("Waiting for local notification tap", flush=True)
        result = wait_until(lambda: queue.poll(first), 65)
        assert result.action == "answer" and result.answers == {"tool": ["Swift"]}
        print("Answer verified", flush=True)
        time.sleep(2)
        second = send("Codex CLI", kind="permission", title="核对状态", detail="git status")
        assert wait_until(lambda: queue.poll(second), 50).action == "allow"
        print("Single approval verified", flush=True)
        time.sleep(6)
        # A different, earlier request must not be selected when the second alert is opened.
        other = send("Codex CLI", kind="permission", title="另一个请求", detail="git diff --stat")
        remote = send("Codex CLI", kind="permission", title="只读核对", detail="git log -1")
        payload = {
            "aps": {
                "alert": {"title": "Workspace 模拟远程提醒", "body": "打开助手查看并处理"},
                "sound": "default",
            },
            "workspace": f"workspace.{client}.review.{remote}",
        }
        subprocess.run(
            ["xcrun", "simctl", "push", args.simulator, "app.personalagent.workspace", "-"],
            text=True,
            input=json.dumps(payload),
            check=True,
            timeout=10,
        )

        def remote_decision():
            assert queue.poll(other) is None
            return queue.poll(remote)

        assert wait_until(remote_decision, 45).action == "deny"
        print("Correct remote denial verified. Other request untouched.", flush=True)
    finally:
        queue.unroute(client, "Workspace")


if __name__ == "__main__":
    main()
