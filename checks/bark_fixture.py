"""Local-only Bark callback UI fixture. No account, real command or public HTTP request."""

import argparse
import asyncio
import os
import subprocess
from pathlib import Path

import uvicorn

from device.api import create_app
from device.bark import configure
from device.config import Settings
from device.identity import Store
from device.reviews import Prompt


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, required=True)
    parser.add_argument("--simulator", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    settings = Settings.load(args.home)
    store = Store(args.home)
    clients = store.clients()
    if not (
        settings.address == "127.0.0.1"
        and not settings.via_host
        and settings.name == "Workspace Alert QA"
        and list(settings.projects) == ["Workspace"]
        and len(clients) == 1
        and clients[0]["grants"] == ["review"]
    ):
        parser.error("Use the dedicated Workspace Alerts QA loopback fixture")
    owner = clients[0]["id"]
    configure(args.home, True)
    app = create_app(args.home, settings)
    queue = app.state.reviews
    bark = app.state.push.bark
    queue.unroute(owner, "Workspace")
    queue.route(owner, "Workspace")
    bark.disable(owner)
    with store.db() as db:
        db.execute("DELETE FROM bark_requests WHERE owner=?", (owner,))
    outbox = asyncio.Queue()

    async def simulated_post(http, key, title, body, url, identifier, *, ttl):
        assert key == "simulatedDeviceKey"
        assert 0 < ttl <= 300
        assert owner not in url and "Workspace Alert QA" not in body and "private" not in body
        await outbox.put(url)
        if url.startswith("paw-workspace://verify/"):
            # Tap the banner before the originating POST has finished.
            await asyncio.sleep(3)
        return "sent"

    bark.post = simulated_post
    server = uvicorn.Server(
        uvicorn.Config(
            app,
            host="127.0.0.1",
            port=settings.port,
            ssl_keyfile=str(args.home / "identity.key"),
            ssl_certfile=str(args.home / "identity.pem"),
            log_level="warning",
            access_log=False,
            proxy_headers=False,
        )
    )
    task = asyncio.create_task(server.serve())

    async def tap(url):
        result = await asyncio.to_thread(
            subprocess.run,
            ["xcrun", "simctl", "openurl", args.simulator, url],
            timeout=10,
            capture_output=True,
        )
        assert result.returncode == 0

    try:
        print("Isolated TLS service ready", flush=True)
        verification = await asyncio.wait_for(outbox.get(), timeout=130)
        assert verification.startswith("paw-workspace://verify/")
        await tap(verification)
        print("Returned via test notification", flush=True)
        async with asyncio.timeout(40):
            while not bark.status(clients[0])["bark"]["active"]:
                await asyncio.sleep(0.2)
        print("Verified ownership of selected phone", flush=True)
        await asyncio.sleep(7)
        identifier = queue.create(
            owner,
            "Workspace",
            "Claude Code",
            Prompt(
                kind="question",
                title="Bark 模拟提问",
                questions=[dict(id="q", text="private", allowText=True)],
            ),
            timeout=90,
        )
        async with asyncio.timeout(24):
            while outbox.empty():
                assert queue.poll(identifier) is None
                await asyncio.sleep(0.25)
        url = outbox.get_nowait()
        assert url.startswith("paw-workspace://review/" + identifier + "/")
        await tap(url)
        print("Opened the pending question from the Home Screen", flush=True)
        async with asyncio.timeout(50):
            while (answer := queue.poll(identifier)) is None:
                await asyncio.sleep(0.2)
        assert answer.action == "answer" and answer.answers == {"q": ["Swift"]}
        print("Exact answer returned to the original queue", flush=True)
        await asyncio.sleep(1.5)
        await tap(url)
        await asyncio.sleep(9)
        assert queue.poll(identifier).action == "deny"
        print("Replayed link did not answer twice", flush=True)
    finally:
        bark.disable(owner)
        queue.unroute(owner, "Workspace")
        server.should_exit = True
        await task


if __name__ == "__main__":
    asyncio.run(main())
