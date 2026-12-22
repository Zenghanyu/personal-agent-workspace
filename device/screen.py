"""One-way screen stream. Only the local operator can grant macOS capture consent."""

import asyncio
import contextlib
import os
import sys
from contextlib import asynccontextmanager
from typing import Literal

from fastapi import (
    APIRouter,
    Depends,
    HTTPException,
    Path,
    WebSocket,
    WebSocketDisconnect,
)
from pydantic import BaseModel, ConfigDict, Field, ValidationError
from starlette.requests import Request

from .access import capabilities, requires

router = APIRouter()
MAX_FRAME = 4 * 1024**2


class Screen(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    id: int = Field(ge=1, le=2**32 - 1)
    width: int = Field(ge=1, le=65535)
    height: int = Field(ge=1, le=65535)
    primary: bool


class Screens(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    permitted: bool
    displays: list[Screen] = Field(max_length=32)


@asynccontextmanager
async def helper(executable, *arguments):
    keys = ("HOME", "USER", "LANG", "TMPDIR", "LOGNAME")
    environment = {key: os.environ[key] for key in keys if key in os.environ}
    environment["PATH"] = "/usr/bin:/bin"
    command = [str(executable)]
    if sys.platform == "win32":
        from .windows_screen import WORKER

        if executable != WORKER:
            raise OSError("Unrecognized screen helper")
        command = [sys.executable, "-I", str(WORKER)]
        environment = {
            k: os.environ[k]
            for k in ("SYSTEMROOT", "WINDIR", "TEMP", "TMP", "USERPROFILE", "LOCALAPPDATA")
            if k in os.environ
        }
    proc = await asyncio.create_subprocess_exec(
        *command,
        *arguments,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
        env=environment,
    )
    try:
        yield proc
    finally:
        proc.stdin.close()
        if proc.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                proc.terminate()
        try:
            await asyncio.wait_for(proc.communicate(), 2)
        except TimeoutError:
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
            await proc.communicate()


async def inventory(executable):
    try:
        async with helper(executable, "list") as proc:
            async with asyncio.timeout(6):
                try:
                    await proc.stdout.readexactly(65537)
                except asyncio.IncompleteReadError as end:
                    data = end.partial
                else:
                    raise HTTPException(503, "capture_unavailable")
                await proc.wait()
    except (TimeoutError, OSError) as exc:
        raise HTTPException(503, "capture_unavailable") from exc
    try:
        if len(data) > 65536 or proc.returncode != 0:
            raise ValueError()
        return Screens.model_validate_json(data)
    except (ValidationError, ValueError) as exc:
        raise HTTPException(503, "capture_unavailable") from exc


@router.get("/api/displays")
async def displays(request: Request, client=Depends(requires("screen"))):
    return await inventory(request.app.state.settings.capture)


async def read_frames(pipe, queue):
    first = True
    while True:
        # A static screen may stay unchanged indefinitely after the first frame.
        initial_timeout = 45 if sys.platform == "win32" else 12
        async with asyncio.timeout(initial_timeout if first else None):
            length = int.from_bytes(await pipe.readexactly(4), "big")
        if not 4 <= length <= MAX_FRAME:
            raise ValueError("frame_length")
        async with asyncio.timeout(5):
            data = await pipe.readexactly(length)
        if not data.startswith(b"\xff\xd8") or not data.endswith(b"\xff\xd9"):
            raise ValueError("invalid_jpeg")
        if queue.full():
            queue.get_nowait()
        queue.put_nowait(data)
        first = False


async def broadcast(socket, pipe, valid, on_frame=None):
    latest = asyncio.Queue(maxsize=1)

    async def send():
        while True:
            data = await latest.get()
            if not valid():
                return
            await asyncio.wait_for(socket.send_bytes(data), 8)
            if on_frame is not None:
                on_frame()

    async def receive():
        # No mouse events, key presses, or input commands are accepted.
        event = await socket.receive()
        if event["type"] != "websocket.disconnect":
            await socket.close(code=1008)

    async def authorize():
        while valid():
            await asyncio.sleep(1)

    tasks = [
        asyncio.create_task(op) for op in (read_frames(pipe, latest), send(), receive(), authorize())
    ]
    try:
        done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
        for t in done:
            t.result()
    finally:
        for t in tasks:
            t.cancel()
        await asyncio.gather(*tasks, return_exceptions=True)


@router.websocket("/api/displays/{identifier}/stream")
async def view(
    socket: WebSocket,
    identifier: int = Path(ge=1, le=2**32 - 1),
    profile: Literal["economy", "balanced", "detail"] = "balanced",
):
    state = socket.app.state
    bearer = socket.headers.get("authorization")

    def valid():
        client = state.store.authenticate(bearer)
        return bool(client and "screen" in client["grants"] and "screen" in capabilities(state.settings))

    if socket.headers.get("origin") or not valid():
        await socket.close(code=1008)
        return
    if state.viewing.locked():
        await socket.close(code=1013)
        return
    async with state.viewing:
        try:
            available = await inventory(state.settings.capture)
            if (
                not available.permitted
                or not any(s.id == identifier for s in available.displays)
                or not valid()
            ):
                await socket.close(code=1008)
                return
            await socket.accept()
            client = state.store.authenticate(bearer)
            if not client:
                return
            # A fresh lease binds optional desktop assistance to this exact screen stream.
            lease = (client["id"], object())

            def watched():
                state.view_lease = lease

            async with helper(state.settings.capture, "stream", str(identifier), profile) as proc:
                await broadcast(socket, proc.stdout, valid, watched)
        except (HTTPException, WebSocketDisconnect, ValueError, EOFError, TimeoutError, OSError):
            pass
        finally:
            state.view_lease = None
            with contextlib.suppress(RuntimeError, OSError, WebSocketDisconnect):
                await socket.close()
