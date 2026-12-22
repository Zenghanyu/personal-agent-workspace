"""Exercise both kinds of lost HTTP acknowledgment with a disposable simulator only."""

import argparse
import asyncio
import os
import time
from collections import Counter
from pathlib import Path

import uvicorn
from fastapi.responses import JSONResponse

from device.api import create_app
from device.bark import provider_file
from device.config import Settings
from device.identity import Store
from device.reviews import Prompt


async def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, required=True)
    home = parser.parse_args().home.resolve(strict=True)
    os.umask(0o077)
    settings = Settings.load(home)
    clients = Store(home).clients()
    if not (
        settings.name == "Workspace Alert QA"
        and settings.address == "127.0.0.1"
        and not settings.via_host
        and not provider_file(home).exists()
        and settings.projects == {"Workspace": home / "Workspace"}
        and not any(
            (
                settings.gateway,
                settings.push,
                settings.resume,
                settings.terminal,
                settings.capture,
            )
        )
        and len(clients) == 1
        and clients[0]["grants"] == ["review"]
    ):
        parser.error("Requires a dedicated loopback notification simulator pairing")
    owner = clients[0]["id"]
    app = create_app(home, settings)
    queue = app.state.reviews
    if app.state.push.bark.secret:
        parser.error("Disable all external notification delivery on the test node")
    queue.unroute(owner, "Workspace")
    queue.route(owner, "Workspace")
    posts = Counter()
    block_reads = Counter()
    sent = {}
    first_read = asyncio.Event()
    read_retried = asyncio.Event()

    @app.middleware("http")
    async def lose_reply(request, call_next):
        path = request.url.path
        if path == "/api/reviews" and request.method == "GET":
            key = request.query_params.get("identifier")
            if key == question and not posts:
                if not first_read.is_set():
                    first_read.set()
                    # Delay only this request's first lookup. The general inbox still works.
                    await asyncio.wait_for(read_retried.wait(), timeout=18)
                else:
                    read_retried.set()
                    print("Read restarted before any submission", flush=True)
            if block_reads[key] > 0:
                block_reads[key] -= 1
                return JSONResponse({}, status_code=503)
        if (
            request.method == "POST"
            and path.startswith("/api/reviews/")
            and path.endswith("/reply")
        ):
            key = path.split("/")[-2]
            posts[key] += 1
            if key == question and posts[key] == 1:
                # This write never reached the node. A fresh tap is required.
                block_reads[key] = 2
                print("Dropped the first answer before saving", flush=True)
                return JSONResponse({}, status_code=503)
            result = await call_next(request)
            if result.status_code == 200:
                sent[key] = time.monotonic()
                block_reads[key] = 1
                print("Saved a decision and dropped the receipt", flush=True)
                return JSONResponse({}, status_code=503)
            return result
        return await call_next(request)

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
    question = queue.create(
        owner,
        "Workspace",
        "Claude Code",
        Prompt(
            kind="question",
            title="核对回答送达",
            questions=[{"id": "format", "text": "合成格式", "allowText": True}],
        ),
        timeout=120,
    )
    service = asyncio.create_task(server.serve())

    async def take_once(key):
        async with asyncio.timeout(90):
            while key not in sent:
                assert queue.poll(key) is None
                await asyncio.sleep(0.15)
            # Leave time for the phone to observe 'sent' without letting the 12-second lease lapse.
            await asyncio.sleep(6)
            decision = queue.poll(key)
            assert queue.poll(key).action == "deny"
            return decision

    try:
        answer = await take_once(question)
        assert read_retried.is_set()
        assert answer.action == "answer" and answer.answers == {"format": ["Swift"]}
        assert posts == {question: 2}
        print("One explicit retry, one answer collected", flush=True)
        permission = queue.create(
            owner,
            "Workspace",
            "Codex CLI",
            Prompt(kind="permission", title="核对批准送达", detail="Simulated only"),
            timeout=100,
        )
        assert (await take_once(permission)).action == "allow"
        await asyncio.sleep(17)
        assert posts == {question: 2, permission: 1}
        assert not any(block_reads.values())
        with queue.db() as db:
            rows = db.execute(
                "SELECT state,payload,reply FROM reviews WHERE id IN (?,?)",
                (question, permission),
            ).fetchall()
            assert [tuple(row) for row in rows] == [("received", None, None)] * 2
        print(
            "One approval collected, no automatic resubmission, both records redacted",
            flush=True,
        )
    finally:
        queue.unroute(owner, "Workspace")
        server.should_exit = True
        await service


if __name__ == "__main__":
    asyncio.run(main())
