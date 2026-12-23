"""Disposable loopback-only tmux node for the Workspace Terminal QA simulator."""

import argparse
import asyncio
import os
import tempfile
from pathlib import Path
from unittest.mock import patch

from checks.cache_fixture import Node, caches, invite

NAME = "Workspace Terminal QA"
INVITES = (
    "WorkspaceMacPTY.json",
    "WorkspaceRenderPTY.json",
    "WorkspaceTerminalUI.json",
)


class LineProbe:
    """Count only the expected synthetic input frames for the UI terminal."""

    def __init__(self, app, probe):
        self.app = app
        self.probe = probe

    async def __call__(self, scope, receive, send):
        if scope["type"] != "websocket":
            return await self.app(scope, receive, send)
        identifier = scope["path"].split("/")[-2]
        frames = self.probe.setdefault(identifier, [])

        async def observe():
            message = await receive()
            data = message.get("bytes")
            if data:
                if data == b"printf 'UI_%s\\n'":
                    frames.append("insert")
                elif data == b" OK\r":
                    frames.append("enter")
                elif not data.startswith(b"\x1b"):
                    frames.append("other")
            return message

        await self.app(scope, observe, send)


async def exercise(root, folder):
    node = Node(root, "primary", NAME)
    node.config = node.config.replace(node.home, terminal=True)
    probe = {}
    created = []
    with (
        patch.dict(os.environ, {"HOME": str(root), "SHELL": "/bin/sh"}),
        patch("device.catalog.roots", return_value={}),
    ):
        async with node.running(
            lambda app: app.add_middleware(LineProbe, probe=probe)
        ) as state:
            try:
                for name in INVITES:
                    invite(folder, name, node.config, state, ["terminal"])
                    created.append(folder / name)
                print(
                    "Ready for TerminalTests and DesktopUITests/testTerminalLineDraft",
                    flush=True,
                )
                while True:
                    await asyncio.sleep(0.2)
                    for client in state.store.clients():
                        owner = client["id"]
                        for shell in state.terminals.owned(owner):
                            if shell["title"] != "Line QA":
                                continue
                            identifier = shell["id"]
                            if "enter" not in probe.get(identifier, []):
                                continue
                            await asyncio.sleep(2)
                            history = await state.terminals.history(owner, identifier)
                            assert history.count("UI_OK") == 1
                            assert probe[identifier] == ["insert", "enter"], probe[
                                identifier
                            ]
                            print(
                                "Exactly two input frames, one command result",
                                flush=True,
                            )
                            revoked = state.store.set_grants(
                                owner, [], expected=["terminal"]
                            )
                            assert revoked
                            while (
                                state.terminals.owned(owner)
                                or identifier in state.terminals.writers
                            ):
                                await asyncio.sleep(0.1)
                            # Keep serving until the phone has checked access after the disconnect.
                            await asyncio.sleep(10)
                            return
            finally:
                for path in created:
                    path.unlink(missing_ok=True)
                for client in state.store.clients():
                    state.store.revoke(client["id"])
                    await state.terminals.revoke(client["id"])
                with state.store.db() as db:
                    assert not db.execute("SELECT 1 FROM terminals").fetchone()
                print("Temporary pairings and terminals removed", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--sim", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as scratch:
        asyncio.run(
            asyncio.wait_for(
                exercise(Path(scratch).resolve(), caches(args.sim, NAME)), 300
            )
        )
