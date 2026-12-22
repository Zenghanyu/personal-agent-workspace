"""A revocable, single-writer stream to one of this client's private tmux or ConPTY sessions."""

import asyncio
import codecs
import contextlib
import errno
import json
import os
import re
import secrets
import signal
import sys
import time
from pathlib import Path

from fastapi import (
    APIRouter,
    Depends,
    HTTPException,
    Query,
    Request,
    Response,
    WebSocket,
    WebSocketDisconnect,
)
from pydantic import BaseModel, ConfigDict, Field, ValidationError

from .access import capabilities, requires
from .config import current_project
from .identity import digest
from .windows_terminal import Consoles

router = APIRouter()
access = requires("terminal")


class Size(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    cols: int = Field(ge=10, le=500)
    rows: int = Field(ge=3, le=200)


class Create(Size):
    title: str = Field(min_length=1, max_length=64)
    project: str | None = Field(None, max_length=255)


def environment():
    # Never propagate service secrets, credential helpers or a parent tmux socket.
    keys = ("HOME", "USER", "LOGNAME", "SHELL", "PATH", "LANG", "LC_CTYPE", "TMPDIR", "XDG_RUNTIME_DIR")
    env = {k: os.environ[k] for k in keys if k in os.environ}
    env.update(TERM="xterm-256color", COLORTERM="truecolor", LANG=env.get("LANG") or "en_US.UTF-8")
    return env


class Terminals:
    def __init__(self, store, settings):
        self.store = store
        self.settings = settings
        self.writers = set()
        self.lock = asyncio.Lock()
        self.windows = Consoles() if sys.platform == "win32" else None
        with self.store.db() as db:
            db.execute("""CREATE TABLE IF NOT EXISTS terminals(
                owner TEXT NOT NULL, id TEXT PRIMARY KEY, title TEXT NOT NULL,
                project TEXT, created REAL NOT NULL
            )""")

    def options(self, owner):
        return ["-L", "paw-" + digest(f"{self.settings.id}:{owner}")[:16], "-f", os.devnull, "-u"]

    async def tmux(self, owner, *args, optional=False):
        proc = await asyncio.create_subprocess_exec(
            "tmux",
            *self.options(owner),
            *args,
            stdin=asyncio.subprocess.DEVNULL,
            stdout=asyncio.subprocess.PIPE,
            stderr=asyncio.subprocess.DEVNULL,
            env=environment(),
        )
        try:
            output, _ = await asyncio.wait_for(proc.communicate(), 5)
        except TimeoutError:
            proc.kill()
            await proc.wait()
            raise HTTPException(503, "terminal_timeout") from None
        if proc.returncode and not optional:
            raise HTTPException(409, "terminal_unavailable")
        return output.decode(errors="replace")

    def owned(self, owner, identifier=None):
        with self.store.db() as db:
            return [
                dict(r)
                for r in db.execute(
                    """SELECT id,title,project,created FROM terminals
                   WHERE owner=? AND (? IS NULL OR id=?) ORDER BY created DESC""",
                    (owner, identifier, identifier),
                )
            ]

    def get(self, owner, identifier):
        rows = self.owned(owner, identifier)
        if not rows or not re.fullmatch("p[0-9a-f]{32}", identifier):
            raise HTTPException(404, "terminal_missing")
        return rows[0]

    async def list(self, owner):
        rows = self.owned(owner)
        if not rows:
            return []
        if self.windows is not None:
            names = self.windows.live()
        else:
            names = (
                await self.tmux(owner, "list-sessions", "-F", "#{session_name}", optional=True)
            ).splitlines()
        return [dict(row, alive=row["id"] in names, attached=row["id"] in self.writers) for row in rows]

    async def start(self, owner, identifier, cwd, body):
        if self.windows is not None:
            await self.windows.start(identifier, cwd, body.cols, body.rows)
        else:
            await self.tmux(
                owner,
                "new-session",
                "-d",
                "-s",
                identifier,
                "-c",
                str(cwd),
                "-x",
                str(body.cols),
                "-y",
                str(body.rows),
                ";",
                "set-option",
                "-s",
                "set-clipboard",
                "off",
            )

    async def stop(self, owner, identifier):
        if self.windows is not None:
            await self.windows.close(identifier)
        else:
            await self.tmux(owner, "kill-session", "-t", "=" + identifier, optional=True)

    async def shutdown(self):
        if self.windows is not None:
            await self.windows.shutdown()

    async def history(self, owner, identifier):
        self.get(owner, identifier)
        if self.windows is not None:
            try:
                return self.windows.get(identifier).log.text
            except OSError:
                raise HTTPException(409, "terminal_unavailable") from None
        text = await self.tmux(
            owner, "capture-pane", "-p", "-J", "-S", "-500", "-t", "=" + identifier + ":"
        )
        return text[-262144:]

    async def create(self, owner, body):
        cwd = self.store.home / "shell"
        if body.project:
            cwd = self.settings.projects.get(body.project)
            if not current_project(cwd):
                raise HTTPException(403, "project_not_granted")
        else:
            cwd.mkdir(exist_ok=True, mode=0o700)
        async with self.lock:
            if len(self.owned(owner)) >= 12:
                raise HTTPException(409, "terminal_limit")
            identifier = "p" + secrets.token_hex(16)
            await self.start(owner, identifier, cwd, body)
            try:
                with self.store.db() as db:
                    db.execute(
                        "INSERT INTO terminals VALUES(?,?,?,?,?)",
                        (owner, identifier, body.title, body.project, time.time()),
                    )
            except BaseException:
                await self.stop(owner, identifier)
                raise
        return dict(self.get(owner, identifier), alive=True, attached=False)

    async def remove(self, owner, identifier):
        self.get(owner, identifier)
        await self.stop(owner, identifier)
        with self.store.db() as db:
            db.execute("DELETE FROM terminals WHERE id=? AND owner=?", (identifier, owner))

    async def revoke(self, owner):
        async with self.lock:
            for row in self.owned(owner):
                await self.remove(owner, row["id"])

    async def watch_revocations(self):
        # A local CLI can remove terminal access even while the phone is offline.
        while True:
            with self.store.db() as db:
                owners = db.execute("""
                    SELECT DISTINCT t.owner, c.grants, c.revoked FROM terminals t
                    LEFT JOIN clients c ON c.id=t.owner
                """).fetchall()
            for row in owners:
                if row["revoked"] is not None or "terminal" not in json.loads(row["grants"] or "[]"):
                    with contextlib.suppress(OSError, HTTPException):
                        await self.revoke(row["owner"])
            await asyncio.sleep(2)


class Attachment:
    """Only the attach client exits when the phone disconnects. tmux keeps the shell."""

    def __init__(self, manager, identifier, owner):
        self.owner = owner
        self.manager = manager
        self.identifier = identifier
        self.master = None
        self.proc = None

    @contextlib.asynccontextmanager
    async def open(self, cols, rows):
        import pty
        import termios

        master, slave = pty.openpty()
        self.master = master
        try:
            os.set_blocking(master, False)
            termios.tcsetwinsize(slave, (rows, cols))
            self.proc = await asyncio.create_subprocess_exec(
                sys.executable,
                str(Path(__file__).with_name("pty_attach.py")),
                *self.manager.options(self.owner),
                "attach-session",
                "-t",
                "=" + self.identifier,
                stdin=slave,
                stdout=slave,
                stderr=slave,
                start_new_session=True,
                env=environment(),
            )
        except BaseException:
            os.close(master)
            raise
        finally:
            os.close(slave)
        try:
            yield self
        finally:
            os.close(master)
            if self.proc.returncode is None:
                with contextlib.suppress(ProcessLookupError):
                    self.proc.terminate()
            try:
                await asyncio.wait_for(self.proc.wait(), timeout=2)
            except TimeoutError:
                self.proc.kill()
                await self.proc.wait()

    async def ready(self, read):
        loop = asyncio.get_running_loop()
        future = loop.create_future()

        def notify():
            if not future.done():
                future.set_result(None)

        (loop.add_reader if read else loop.add_writer)(self.master, notify)
        try:
            await future
        finally:
            (loop.remove_reader if read else loop.remove_writer)(self.master)

    async def output(self, socket, valid):
        while True:
            try:
                data = os.read(self.master, 32768)
            except BlockingIOError:
                await self.ready(True)
                continue
            except OSError as exc:
                if exc.errno == errno.EIO:
                    return
                raise
            if not data or not valid():
                return
            await socket.send_bytes(data)

    async def input(self, socket, valid):
        import termios

        while True:
            message = await socket.receive()
            if message["type"] == "websocket.disconnect":
                return
            if not valid():
                return
            if message.get("text") is not None:
                size = Size.model_validate_json(message["text"])
                termios.tcsetwinsize(self.master, (size.rows, size.cols))
                if sys.platform == "darwin" and self.proc.returncode is None:
                    self.proc.send_signal(signal.SIGWINCH)
            else:
                data = memoryview(message["bytes"])
                while data:
                    try:
                        data = data[os.write(self.master, data) :]
                    except BlockingIOError:
                        await self.ready(False)

    async def run(self, socket, valid):
        async def authorize():
            while valid():
                await asyncio.sleep(1)

        tasks = [
            asyncio.create_task(coro)
            for coro in (self.input(socket, valid), self.output(socket, valid), authorize())
        ]
        try:
            done, _ = await asyncio.wait(tasks, return_when=asyncio.FIRST_COMPLETED)
            for task in done:
                task.result()
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)


class WindowsAttachment(Attachment):
    @contextlib.asynccontextmanager
    async def open(self, cols, rows):
        self.console = self.manager.windows.get(self.identifier)
        self.queue = self.console.attach()
        try:
            await self.console.resize(self.queue, cols, rows)
            yield self
        finally:
            self.console.detach(self.queue)

    async def output(self, socket, valid):
        while (data := await self.queue.get()) is not None:
            if not valid():
                return
            await asyncio.wait_for(socket.send_bytes(data), 5)

    async def input(self, socket, valid):
        decoder = codecs.getincrementaldecoder("utf-8")("strict")
        while True:
            message = await socket.receive()
            if message["type"] == "websocket.disconnect" or not valid():
                return
            if message.get("text") is not None:
                size = Size.model_validate_json(message["text"])
                await self.console.resize(self.queue, size.cols, size.rows)
            elif text := decoder.decode(message["bytes"]):
                await self.console.input(self.queue, text)


@router.get("/api/terminals")
async def terminals(request: Request, client=Depends(access)):
    return await request.app.state.terminals.list(client["id"])


@router.post("/api/terminals")
async def create(request: Request, body: Create, client=Depends(access)):
    return await request.app.state.terminals.create(client["id"], body)


@router.delete("/api/terminals/{identifier}", status_code=204)
async def close(request: Request, identifier: str, client=Depends(access)):
    await request.app.state.terminals.remove(client["id"], identifier)
    return Response(status_code=204)


@router.get("/api/terminals/{identifier}/history")
async def history(request: Request, identifier: str, client=Depends(access)):
    manager = request.app.state.terminals
    return dict(text=await manager.history(client["id"], identifier))


@router.websocket("/api/terminals/{identifier}/stream")
async def stream(
    socket: WebSocket,
    identifier: str,
    cols: int = Query(80, ge=10, le=500),
    rows: int = Query(24, ge=3, le=200),
):
    manager = socket.app.state.terminals
    auth = socket.headers.get("authorization")
    client = manager.store.authenticate(auth)
    if (
        socket.headers.get("origin")
        or not client
        or "terminal" not in client["grants"]
        or "terminal" not in capabilities(manager.settings)
    ):
        await socket.close(code=1008)
        return
    try:
        manager.get(client["id"], identifier)
    except HTTPException:
        await socket.close(code=1008)
        return
    if identifier in manager.writers:
        await socket.close(code=1013)
        return

    def valid():
        registration = manager.store.authenticate(auth)
        return bool(registration and "terminal" in registration["grants"])

    manager.writers.add(identifier)
    try:
        await socket.accept()
        transport = WindowsAttachment if manager.windows is not None else Attachment
        async with transport(manager, identifier, client["id"]).open(cols, rows) as attachment:
            await attachment.run(socket, valid)
    except (OSError, WebSocketDisconnect, ValidationError, UnicodeDecodeError):
        pass
    finally:
        manager.writers.discard(identifier)
        with contextlib.suppress(RuntimeError, OSError, WebSocketDisconnect):
            await socket.close()
