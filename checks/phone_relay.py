"""Disposable endpoints for physical FieldTests. Use only with private pipes."""

import asyncio
import ipaddress
import json
import os
import socket
import sys
import tempfile
import time
import uuid
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import patch

import uvicorn
from fastapi.responses import JSONResponse

from device import execution
from device.api import create_app
from device.cache_peers import CachePeer
from device.config import Settings, tailnet_ip
from device.sessions import COMMANDS, Session


def address(text):
    ip = ipaddress.ip_address(text)
    if ip not in ipaddress.ip_network("100.64.0.0/10"):
        raise ValueError("Expected tailnet address")
    return str(ip)


def emit(**fields):
    print(json.dumps(fields), flush=True)


def protect(app, phone, primary, stats, *, reconnect=False, host=False):
    @app.middleware("http")
    async def private_only(request, call_next):
        path = request.url.path
        source = request.client.host if request.client else None
        if source == phone:
            stats["phone"] += 1
            if reconnect:
                if path == "/api/pair" and request.method in {"POST", "DELETE"}:
                    stats["pairing"] += 1
                elif request.method != "GET" or path not in {"/api/status", "/api/tasks", "/api/sessions"}:
                    stats["unexpected"] += 1
                    return JSONResponse({"detail": "not_granted"}, 403)
                elif path == "/api/status":
                    stats["checks"] += 1
                    if stats["checks"] == 3:
                        stats["started"] = time.monotonic()
                        if host:
                            return JSONResponse({"detail": "unavailable"}, 503)
                        await asyncio.sleep(5)
                        stats["released"] = True
                    elif stats["checks"] == 4 and not host and not stats["released"]:
                        stats["unexpected"] += 1
                elif path == "/api/sessions" and stats["checks"] == 4:
                    stats["catalogSeconds"] = round(time.monotonic() - stats["started"], 3)
            if path.startswith("/api/files/") and request.method == "GET":
                stats["downloads"] += 1
        elif (
            primary
            and source == primary
            and (
                path == "/api/plans/worker/pulse"
                or path.startswith("/api/cache/deposit/")
            )
        ):
            stats["pulses" if "pulse" in path else "deposits"] += 1
        else:
            return JSONResponse({"detail": "not_granted"}, 403)
        return await call_next(request)


async def exercise(options, root, tcp, stack):
    nonce = str(uuid.UUID(options["nonce"]))
    phone, ip = address(options["phone"]), address(tailnet_ip())
    host = options["role"] == "host"
    primary = address(options["primary"]) if host else ip
    port = tcp.getsockname()[1]
    if phone in (ip, primary) or (host and ip == primary):
        raise ValueError("Expected distinct devices")
    details = {
        "name": f"Exercise-{'host' if host else 'primary'}-{nonce}",
        "address": ip,
        "port": port,
        "directory": root / "files",
    }
    released = asyncio.Event()
    stats = {"phone": 0, "pulses": 0, "deposits": 0, "downloads": 0, "invocations": 0}
    reconnect = options.get("check") == "reconnect"
    if reconnect:
        # Neither node may see real transcripts, invoke a tool or submit a task.
        project = root / "shared"
        project.mkdir(mode=0o700)
        config = Settings(**details, role="host" if host else "primary", projects={"shared": project})
        grants = ["sessions"]
        stats.update(checks=0, unexpected=0, pairing=0, released=False, catalogSeconds=None)
        ref = "c" * 32  # Deliberate collision across the two independent devices.
        session = Session(ref, "OMP", "shared", time.time(), "idle", "sample", project, project / "sample", None)
        stack.enter_context(patch("device.sessions.scan", return_value={ref: session}))
        stack.enter_context(patch("device.sessions.agent_command", return_value=None))
    elif host:
        live = Settings.load(Path.home() / ".paw")
        if live.address != ip or live.role != "host" or not live.gateway:
            raise ValueError("Missing gateway")
        config = Settings(**details, role="host", gateway=live.gateway)
        grants = ["chat", "files", "upload"]
        original = execution.chat

        async def chat(settings, client, thread, prompt, *args, **kwargs):
            if stats["invocations"] or prompt != (
                "Synthetic check. Do not use tools. Reply only with IOS-OK-" + nonce[:8]
            ):
                raise execution.ExecutionError("not_granted")
            stats["invocations"] += 1
            return await original(settings, client, thread, prompt, *args, **kwargs)

        stack.enter_context(patch("device.execution.chat", chat))
    else:
        sample = Path(options["sample"]).resolve(strict=True)
        tool = sample / "omp-safe"
        if not all(
            flag in tool.read_text()
            for flag in ("--no-context-files", "--no-tools", "--no-extensions")
        ):
            raise ValueError("Use an isolated OMP session and an offline tool policy")
        stack.enter_context(
            patch("device.catalog.roots", return_value={"OMP": sample / "sessions"})
        )
        stack.enter_context(patch.dict(COMMANDS, {"OMP": str(tool)}))
        config = Settings(
            **details,
            role="primary",
            projects={"sample": sample / "workspace"},
            resume=True,
        )
        grants = ["sessions", "resume", "files"]
        original = execution.resume

        async def export(session, prompt, *, delivery, **kwargs):
            if (
                stats["invocations"]
                or session.tool != "OMP"
                or not delivery
                or delivery.parent != config.directory
                or not prompt.startswith("合成测试。")
            ):
                raise execution.ExecutionError("not_granted")
            stats["invocations"] += 1
            # The operator verifies the first iPhone process has exited before releasing this barrier.
            await asyncio.wait_for(released.wait(), 90)
            text, usage = await original(session, prompt, delivery=delivery, **kwargs)
            # OMP is tool-free. Only the fixture writes a fixed-name, multi-chunk
            # sample with the public answer as its header. Never parse a model path.
            payload = text.encode() + ("\nWorkspace · 手机端交付\n" * 48000).encode()
            with (delivery / "Workspace.txt").open("xb") as out:
                out.write(payload)
            stats["bytes"] = len(payload)
            return text, usage

        stack.enter_context(patch("device.execution.resume", export))

    config.initialize(root)
    app = create_app(root, config)
    store = app.state.store
    invite = store.invite(config, grants, ttl=180)
    if not host and not reconnect:
        peer = CachePeer.model_validate(options["peer"])
        if address(peer.address) in {phone, ip}:
            raise ValueError("Invalid host")
        app.state.plan_worker.trusted.trust(peer)
        app.state.forwarding.peers.trust(peer)
    protect(app, phone, primary if host and not reconnect else None, stats, reconnect=reconnect, host=host)
    server = uvicorn.Server(
        uvicorn.Config(
            app,
            host=ip,
            port=port,
            proxy_headers=False,
            access_log=False,
            log_level="error",
            ssl_keyfile=str(root / "identity.key"),
            ssl_certfile=str(root / "identity.pem"),
            timeout_graceful_shutdown=4,
        )
    )
    task = asyncio.create_task(server.serve(sockets=[tcp]))
    loop, commands = asyncio.get_running_loop(), asyncio.Queue()
    loop.add_reader(0, lambda: commands.put_nowait(os.read(0, 64)))
    try:
        async with asyncio.timeout(360):
            while not server.started:
                if task.done():
                    raise RuntimeError("start failed")
                await asyncio.sleep(0.05)
            emit(
                invite=invite,
                peer=CachePeer.describe(root, config).model_dump() if host else None,
            )
            while True:
                data = (await commands.get()).strip()
                if not data or data == b"close":
                    break
                if data == b"release" and not host:
                    released.set()
                elif data != b"status":
                    raise ValueError("Unknown fixture command")
                with store.db() as db:
                    jobs = [row[0] for row in db.execute("SELECT state FROM jobs")]
                    phases = [row[0] for row in db.execute("SELECT phase FROM plans")]
                    outputs = db.execute("SELECT count(*) FROM task_files").fetchone()[
                        0
                    ]
                emit(
                    **stats,
                    clients=len(store.clients()),
                    jobs=jobs,
                    plans=phases,
                    outputs=outputs,
                )
    finally:
        loop.remove_reader(0)
        for client in store.clients():
            store.revoke(client["id"])
        server.should_exit = True
        await task
    emit(retired=not store.clients())


def main():
    if sys.stdin.isatty() or sys.stdout.isatty():
        raise RuntimeError("Pairing data requires private pipes")
    os.umask(0o077)
    with (
        tempfile.TemporaryDirectory() as tmp,
        socket.socket() as tcp,
        ExitStack() as stack,
    ):
        tcp.bind((address(tailnet_ip()), 0))
        asyncio.run(
            exercise(json.loads(sys.stdin.readline()), Path(tmp).resolve(), tcp, stack)
        )


if __name__ == "__main__":
    main()
