"""Two temporary loopback TLS nodes for the dedicated Workspace Cache QA simulator."""

import argparse
import asyncio
import contextlib
import json
import os
import socket
import subprocess
import tempfile
from pathlib import Path
from unittest.mock import patch

import uvicorn

from device import forwarding
from device.api import create_app
from device.cache_peers import CachePeer
from device.config import Settings
from device.identity import certificate
from device.uploads import MAX_PART


def caches(sim, name="Workspace Cache QA"):
    inventory = json.loads(subprocess.check_output(["xcrun", "simctl", "list", "devices", "-j"]))
    if not any(
        item["udid"] == sim and item["name"] == name and item["state"] == "Booted"
        for devices in inventory["devices"].values() for item in devices
    ):
        raise ValueError(f"Boot a dedicated {name} simulator first")
    path = subprocess.check_output(
        ["xcrun", "simctl", "get_app_container", sim, "app.personalagent.workspace", "data"], text=True
    )
    return Path(path.strip()) / "Library/Caches"


class Node:
    def __init__(self, root, role, name):
        self.home = root / role
        with socket.socket() as sock:
            sock.bind(("127.0.0.1", 0))
            self.config = Settings(
                role=role, name=name, port=sock.getsockname()[1], directory=self.home / "delivery"
            )
        self.config.initialize(self.home)
        certificate(self.home, self.config)

    @contextlib.asynccontextmanager
    async def running(self, prepare=None):
        app = create_app(self.home, self.config)
        if prepare is not None:
            prepare(app)
        server = uvicorn.Server(uvicorn.Config(
            app, host="127.0.0.1", port=self.config.port,
            ssl_keyfile=str(self.home / "identity.key"), ssl_certfile=str(self.home / "identity.pem"),
            proxy_headers=False, access_log=False, log_level="error",
        ))
        task = asyncio.create_task(server.serve())
        try:
            while not server.started:
                if task.done():
                    await task
                    raise RuntimeError("Test node did not start")
                await asyncio.sleep(0.05)
            yield app.state
        finally:
            server.should_exit = True
            await task


def invite(folder, name, config, state, grants):
    with (folder / name).open("x") as out:
        json.dump(state.store.invite(config, grants, ttl=240), out)


async def exercise(root, folder):
    target = Node(root, "host", "QA VPS")
    source = Node(root, "primary", "Workspace Cache QA")
    content = b"Workspace QA transfer\n" * 120000
    (source.config.directory / "Workspace-Relay.txt").write_bytes(content)
    sent = []
    original = forwarding.exchange

    def lose_one_ack(connection, transfer, method, **kw):
        reply = original(connection, transfer, method, **kw)
        if method == "PATCH":
            sent.append(kw["offset"])
            if len(sent) == 1:
                raise ConnectionResetError("Discard first test acknowledgement")
        return reply

    with patch("device.forwarding.exchange", side_effect=lose_one_ack):
        await roundtrip(source, target, folder, sent, content)


async def roundtrip(source, target, folder, sent, content):
    async with target.running() as host:
        async with source.running() as origin:
            origin.forwarding.peers.trust(CachePeer.describe(target.home, target.config))
            invite(folder, "CacheOrigin.json", source.config, origin, ["files"])
            invite(folder, "CacheTarget.json", target.config, host, ["files", "upload"])
            print("Ready for DeviceCopyTests and DeviceCopyUITests", flush=True)
            while True:
                await asyncio.sleep(0.05)
                with origin.store.db() as db:
                    waiting = db.execute("SELECT 1 FROM pending_transfers WHERE failures=1").fetchone()
                if waiting:
                    break
        print("Source stopped after one lost acknowledgement", flush=True)
        async with source.running() as restarted:
            while True:
                await asyncio.sleep(0.1)
                with host.store.db() as db:
                    copy = db.execute("SELECT * FROM cached_copies WHERE ready IS NOT NULL").fetchone()
                if copy and not restarted.forwarding.tasks:
                    break
            assert sent == list(range(0, len(content), MAX_PART))
            assert host.copies.download(copy["owner"], copy["id"], 0, MAX_PART)[1] == content[:MAX_PART]
            with restarted.store.db() as db:
                assert not db.execute("SELECT 1 FROM pending_transfers").fetchone()
        print(f"All {len(sent)} chunks sent once, {len(content)} bytes. Source now offline.", flush=True)
        while True:
            await asyncio.sleep(0.2)
            with host.store.db() as db:
                if not db.execute("SELECT 1 FROM cached_copies").fetchone():
                    break
        print("Copy removed by phone", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--sim", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as scratch:
        asyncio.run(asyncio.wait_for(exercise(Path(scratch).resolve(), caches(args.sim)), timeout=300))
