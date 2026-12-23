"""Loopback-only upload recovery and stale-delete exercise for Workspace Upload QA."""

import argparse
import asyncio
import os
import tempfile
from pathlib import Path
from unittest.mock import patch

from fastapi import HTTPException

from checks.cache_fixture import Node, caches, invite
from device.uploads import MAX_PART, Offer

LABEL = "Workspace Upload QA"
INVITATION = "WorkspacePending.json"


async def exercise(root, folder):
    node = Node(root, "secondary", LABEL)
    sample = b"A" * (MAX_PART + 17)
    pieces = []
    discarded = []
    read_back = asyncio.Event()

    def observe(app):
        @app.middleware("http")
        async def observe_download(request, call_next):
            response = await call_next(request)
            if (
                request.url.path.startswith("/api/files/")
                and request.query_params.get("length") == "5"
                and response.status_code == 200
                and (node.config.directory / "publish.txt").exists()
            ):
                read_back.set()
            return response

    async with node.running(observe) as state:
        uploads = state.uploads
        cancel = uploads.cancel
        append = uploads.append

        def record(owner, identifier, offset, data, revision=None):
            assert revision
            result = append(owner, identifier, offset, data, revision)
            pieces.append((offset, len(data)))
            return result

        def replace_once(owner, identifier, revision=None):
            assert revision
            row = next(item for item in uploads.pending(owner) if item["id"] == identifier)
            assert row["name"] == "discard.txt" and row["revision"] == revision
            if not discarded:
                cancel(owner, identifier, revision)
                offer = Offer(**{key: row[key] for key in ("name", "size", "sha256")})
                new = uploads.begin(owner, offer)
                append(owner, identifier, 0, sample[:1024], new["revision"])
                try:
                    cancel(owner, identifier, revision)
                except HTTPException as exc:
                    assert exc.status_code == 409 and exc.detail == "upload_changed"
                    discarded.append("stale")
                    print("Rejected old confirmation", flush=True)
                    raise
                raise AssertionError("A stale action discarded a replacement")
            assert row["offset"] == 1024
            cancel(owner, identifier, revision)
            discarded.append("current")

        invite(folder, INVITATION, node.config, state, ["files", "upload"])
        try:
            with patch.object(uploads, "cancel", replace_once), patch.object(uploads, "append", record):
                print("Ready for testPreparePendingUploads and testPendingUploads", flush=True)
                await read_back.wait()
                assert pieces == [(0, MAX_PART), (MAX_PART, 17), (0, 5), (0, MAX_PART)]
                assert discarded == ["stale", "current"]
                assert {p.name: p.read_bytes() for p in node.config.directory.iterdir()} == {
                    "resumed.txt": sample,
                    "publish.txt": b"ready",
                }
                with state.store.db() as db:
                    for table in ("uploads", "upload_revisions"):
                        assert not db.execute(f"SELECT 1 FROM {table}").fetchone()
                print("Exact offsets, 17-byte resume, two files and no fragments verified", flush=True)
                await asyncio.sleep(3)
        finally:
            for client in state.store.clients():
                state.store.revoke(client["id"])
            (folder / INVITATION).unlink(missing_ok=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--sim", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    with tempfile.TemporaryDirectory() as scratch:
        asyncio.run(asyncio.wait_for(exercise(Path(scratch).resolve(), caches(args.sim, LABEL)), timeout=240))
