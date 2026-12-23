"""Test a foreground network change with two disposable loopback HTTPS nodes."""

import argparse
import asyncio
import os
import tempfile
import time
from collections import Counter
from pathlib import Path
from unittest.mock import patch

from fastapi import Response

from checks.cache_fixture import Node, caches, invite


async def exercise(root, folder):
    slow = Node(root, "primary", "Route Slow")
    fast = Node(root, "secondary", "Route Fast")
    requests = []
    held, recovered, done = asyncio.Event(), asyncio.Event(), asyncio.Event()
    counts = Counter()
    moments = {}

    def tracking(label):
        def prepare(app):
            @app.middleware("http")
            async def record(request, call_next):
                path = request.url.path
                requests.append((label, request.method, path))
                if request.method != "GET" and path != "/api/pair":
                    return Response(status_code=403)
                if path == "/api/status":
                    counts[label] += 1
                    attempt = counts[label]
                    moments[label, attempt] = time.monotonic()
                    # First two reads are enrollment and initial refresh.
                    if label == "slow" and attempt == 3:
                        held.set()
                        await asyncio.wait_for(recovered.wait(), 10)
                        await asyncio.sleep(0.4)
                        moments["released"] = time.monotonic()
                    if label == "fast" and attempt == 3:
                        await asyncio.wait_for(held.wait(), 5)
                        return Response(status_code=503)
                result = await call_next(request)
                if label == "fast" and path == "/api/sessions" and counts[label] == 4 and result.status_code == 200:
                    moments["sessions"] = time.monotonic()
                    recovered.set()
                if len([r for r in requests if r[1] == "DELETE"]) == 2:
                    done.set()
                return result

        return prepare

    with patch("device.catalog.roots", return_value={}):
        async with slow.running(tracking("slow")) as a, fast.running(tracking("fast")) as b:
            for label, node, state in [("Slow", slow, a), ("Fast", fast, b)]:
                invite(folder, f"Route{label}.json", node.config, state, ["sessions"])
            print("Ready for simulated route change", flush=True)
            await asyncio.wait_for(done.wait(), 150)
            assert not a.store.clients() and not b.store.clients()
            assert counts == {"fast": 4, "slow": 4}, counts
            assert moments["sessions"] < moments["released"] < moments["slow", 4]
            elapsed = moments["sessions"] - moments["fast", 3]
            assert 0 < elapsed < 6, elapsed
            for role in ("slow", "fast"):
                writes = [(method, path) for label, method, path in requests if label == role and method != "GET"]
                assert writes == [("POST", "/api/pair"), ("DELETE", "/api/pair")], writes
            print(f"Session catalog recovered in {elapsed:.2f}s before slow node returned. "
                  "One refresh per device. No work submissions. Temporary pairings removed.", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--sim", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    directory = caches(args.sim, "Workspace Reconnect QA")
    with tempfile.TemporaryDirectory() as scratch:
        asyncio.run(exercise(Path(scratch).resolve(), directory))
