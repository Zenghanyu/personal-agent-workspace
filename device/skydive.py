"""Short, attended Mac text sessions. This API has no agent or unattended scheduling entry point."""

import asyncio
import contextlib
import hashlib
import json
import os
import sqlite3
import stat
import time
from pathlib import Path
from typing import Literal

from fastapi import (
    APIRouter,
    Depends,
    HTTPException,
    Request,
    WebSocket,
    WebSocketDisconnect,
)
from pydantic import (
    BaseModel,
    ConfigDict,
    Field,
    StrictBool,
    StrictInt,
    ValidationError,
    field_validator,
)

from .access import capabilities, requires
from .config import DesktopHelper
from .plans import ID
from .reviews import PRIVATE

router = APIRouter()
GRANTS = {"screen", "skydive"}
PREFLIGHT = {
    "ready",
    "unsupported",
    "missing",
    "accessibility",
    "desktopLocked",
    "alreadyOpen",
    "hostClosed",
    "unavailable",
}
ISSUES = (PREFLIGHT - {"ready"}) | {
    "launcherMissing",
    "launchUncertain",
    "inputUnavailable",
    "sendUnavailable",
    "listening",
    "unconfirmed",
    "connectionLost",
    "exitUnconfirmed",
    "invalidRequest",
    "cancelled",
    "takeover",
    "timeout",
    "not_granted",
    "helperChanged",
    "screenRequired",
    "alreadyUsed",
    "busy",
}


class Order(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    id: ID
    prompt: str = Field(min_length=1, max_length=2000, repr=False)
    seconds: StrictInt = Field(ge=15, le=90)
    reason: Literal["visualCheck", "windowOnly", "canvas"]
    confirmed: StrictBool

    @field_validator("confirmed")
    @classmethod
    def accepted(cls, value):
        if not value:
            raise ValueError("Explicit user action required")
        return value

    @field_validator("prompt")
    @classmethod
    def text(cls, value):
        if not value.strip() or PRIVATE.search(value):
            raise ValueError("Supply plain text without secrets")
        return value.strip()


class Event(BaseModel):
    model_config = ConfigDict(strict=True, extra="forbid")
    phase: Literal["opening", "sent", "working", "closing", "ended"]
    issue: str | None = None
    closed: StrictBool | None = None
    sent: StrictBool | None = None
    forced: StrictBool | None = None

    @field_validator("issue")
    @classmethod
    def restrict(cls, text):
        if text is not None and text not in ISSUES:
            raise ValueError("Unsupported status")
        return text


def identify(path: Path):
    if path.is_symlink() or not path.is_absolute() or not os.access(path, os.X_OK):
        raise ValueError("Choose the installed helper")
    with path.open("rb") as file:
        info = os.fstat(file.fileno())
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_size > 32 * 1024**2
            or info.st_mode & 0o022
            or info.st_uid not in (0, os.geteuid())
        ):
            raise ValueError("Expected a locally controlled executable")
        key = hashlib.file_digest(file, "sha256").hexdigest()
    return DesktopHelper(path=path, sha256=key)


def disable(store):
    """Re-enabling a helper later must not revive a stale desktop grant."""
    with store.db() as db:
        db.execute("BEGIN IMMEDIATE")
        rows = db.execute("SELECT id,grants FROM clients WHERE revoked IS NULL").fetchall()
        removed = 0
        for row in rows:
            grants = set(json.loads(row["grants"]))
            if "skydive" in grants:
                db.execute(
                    "UPDATE clients SET grants=? WHERE id=?",
                    (json.dumps(sorted(grants - {"skydive"})), row["id"]),
                )
                removed += 1
        for row in db.execute("SELECT hash,grants FROM invites").fetchall():
            if "skydive" in json.loads(row["grants"]):
                db.execute("DELETE FROM invites WHERE hash=?", (row["hash"],))
        return removed


def verified(helper):
    try:
        return helper and identify(helper.path) == helper
    except (OSError, ValueError):
        return False


async def spawn(helper, operation):
    if operation not in {"probe", "run"} or not await asyncio.to_thread(verified, helper):
        raise ValueError("helperChanged")
    env = {k: os.environ[k] for k in ("HOME", "LANG", "USER", "LOGNAME", "TMPDIR") if k in os.environ}
    env["PATH"] = "/usr/bin:/bin"
    return await asyncio.create_subprocess_exec(
        str(helper.path),
        operation,
        stdin=asyncio.subprocess.PIPE,
        stdout=asyncio.subprocess.PIPE,
        stderr=asyncio.subprocess.DEVNULL,
        env=env,
        limit=4096,
        start_new_session=True,
    )


async def probe(helper):
    try:
        proc = await spawn(helper, "probe")
    except ValueError:
        return "helperChanged"
    except OSError:
        return "unavailable"
    try:
        async with asyncio.timeout(6):
            proc.stdin.close()
            line = await proc.stdout.readline()
            if await proc.wait() != 0:
                return "unavailable"
            status = json.loads(line)["status"]
            return status if status in PREFLIGHT else "unavailable"
    except (ValueError, TypeError, KeyError, OSError, TimeoutError):
        return "unavailable"
    finally:
        if proc.returncode is None:
            with contextlib.suppress(ProcessLookupError):
                proc.kill()
            await proc.wait()


class Desktop:
    def __init__(self, store, settings):
        self.store = store
        self.settings = settings
        self.busy = False
        if settings.skydive:
            with store.db() as db:
                db.execute("""CREATE TABLE IF NOT EXISTS desktop_runs(
                  id TEXT PRIMARY KEY,owner TEXT NOT NULL,reason TEXT NOT NULL,created REAL NOT NULL,
                  seconds INTEGER NOT NULL,elapsed REAL,issue TEXT,sent INTEGER,closed INTEGER,forced INTEGER
                )""")
                db.execute("""UPDATE desktop_runs SET issue='exitUnconfirmed',elapsed=0
                           WHERE elapsed IS NULL""")

    def allowed(self, auth):
        client = self.store.authenticate(auth)
        if not client or not GRANTS <= (set(client["grants"]) & capabilities(self.settings)):
            return None
        return client["id"]

    def start(self, owner, order):
        now = time.time()
        with self.store.db() as db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("DELETE FROM desktop_runs WHERE created<?", (now - 86400 * 30,))
            db.execute(
                """INSERT INTO desktop_runs(id,owner,reason,created,seconds)
                       VALUES(?,?,?,?,?)""",
                (order.id, owner, order.reason, now, order.seconds),
            )

    def finish(self, owner, order, event, elapsed):
        with self.store.db() as db:
            db.execute(
                """UPDATE desktop_runs SET elapsed=?,issue=?,sent=?,closed=?,forced=?
                       WHERE owner=? AND id=? AND elapsed IS NULL""",
                (max(0, elapsed), event.issue, event.sent, event.closed, event.forced, owner, order.id),
            )

    def history(self, owner, run_id=None):
        with self.store.db() as db:
            rows = db.execute(
                """SELECT id,reason,created,seconds,elapsed,issue,sent,closed,forced
                  FROM desktop_runs WHERE owner=? AND created>? AND (? IS NULL OR id=?)
                  ORDER BY created DESC LIMIT 24""",
                (owner, time.time() - 86400 * 30, run_id, run_id),
            ).fetchall()
        return [
            {
                key: bool(value) if key in {"sent", "closed", "forced"} and value is not None else value
                for key, value in dict(row).items()
            }
            for row in rows
        ]

    async def run(self, socket, owner, lease, order, authorized):
        self.start(owner, order)
        started = time.monotonic()
        final = Event(phase="ended", issue="unavailable", sent=False)
        proc = None
        try:
            proc = await spawn(self.settings.skydive, "run")
            if not authorized():
                final = Event(phase="ended", issue="not_granted", sent=False)
            elif socket.app.state.view_lease is not lease:
                final = Event(phase="ended", issue="screenRequired", sent=False)
            else:
                final = Event(phase="ended", issue="exitUnconfirmed")

                def interrupted():
                    if not authorized():
                        return "not_granted"
                    if socket.app.state.view_lease is not lease:
                        return "connectionLost"
                    return None

                final = await watch(socket, proc, order, interrupted)
        except ValueError:
            if proc is None:
                final = Event(phase="ended", issue="helperChanged", sent=False)
        except (OSError, RuntimeError, TimeoutError):
            pass
        finally:
            if proc is not None:
                proc.stdin.close()
                try:
                    await asyncio.wait_for(proc.wait(), 12)
                except TimeoutError:
                    # EOF and the independent watchdog have already requested cleanup. Do not
                    # kill the GUI app or an unrelated process by name if exit is uncertain.
                    final = Event(phase="ended", issue="exitUnconfirmed")
                    with contextlib.suppress(ProcessLookupError):
                        proc.terminate()
            self.finish(owner, order, final, time.monotonic() - started)
        return final


async def transmit(socket, event):
    try:
        await asyncio.wait_for(socket.send_json(event.model_dump(exclude_none=True)), 2)
        return True
    except (OSError, WebSocketDisconnect, RuntimeError, TimeoutError):
        return False


async def watch(socket, proc, order, interrupted):
    loop = asyncio.get_running_loop()
    last = loop.time()
    end = last + order.seconds
    reason = None
    seen = set()

    async def supervise():
        nonlocal last, reason
        try:
            while True:
                if problem := interrupted():
                    reason = problem
                    break
                now = loop.time()
                if now >= end:
                    reason = "timeout"
                    break
                if now - last >= 5:
                    reason = "connectionLost"
                    break
                try:
                    message = await asyncio.wait_for(socket.receive(), 0.5)
                except TimeoutError:
                    continue
                if message["type"] == "websocket.disconnect":
                    reason = "connectionLost"
                    break
                action = message.get("text")
                if action != "watch":
                    reason = {"takeover": "takeover", "cancel": "cancelled"}.get(
                        action, "connectionLost"
                    )
                    break
                problem = interrupted()
                if loop.time() - last >= 5 or problem:
                    reason = problem or "connectionLost"
                    break
                if loop.time() - last >= 0.25:
                    proc.stdin.write(b"watch\n")
                    await asyncio.wait_for(proc.stdin.drain(), 1)
                    last = loop.time()
        except (OSError, WebSocketDisconnect, RuntimeError, TimeoutError):
            reason = "connectionLost"
        finally:
            if reason:
                with contextlib.suppress(OSError, RuntimeError):
                    if reason in {"takeover", "cancelled"}:
                        proc.stdin.write(b"takeover\n" if reason == "takeover" else b"cancel\n")
                    proc.stdin.close()

    if problem := interrupted():
        return Event(phase="ended", issue=problem, sent=False)
    request = dict(nonce=order.id, prompt=order.prompt, seconds=order.seconds)
    proc.stdin.write(json.dumps(request, ensure_ascii=False).encode() + b"\n")
    await asyncio.wait_for(proc.stdin.drain(), 2)
    monitor = asyncio.create_task(supervise())
    try:
        async with asyncio.timeout(order.seconds + 20):
            while True:
                line = await proc.stdout.readline()
                if not line or len(line) > 1024:
                    raise ValueError("Missing helper result")
                event = Event.model_validate_json(line)
                if event.phase == "ended":
                    if event.closed is False or ("opening" in seen and event.closed is not True):
                        event.issue = "exitUnconfirmed"
                    elif reason:
                        event.issue = reason
                    elif event.issue is None and (
                        event.sent is not True
                        or event.closed is not True
                        or not {"opening", "sent", "working", "closing"} <= seen
                    ):
                        event.issue = "unconfirmed"
                    return event
                if event.phase in seen:
                    raise ValueError("Duplicate helper event")
                seen.add(event.phase)
                if (not reason or event.phase == "closing") and not await transmit(socket, event):
                    reason = "connectionLost"
                    proc.stdin.close()
    finally:
        monitor.cancel()
        await asyncio.gather(monitor, return_exceptions=True)
        proc.stdin.close()


@router.get("/api/skydive")
async def info(request: Request, client=Depends(requires("skydive"))):
    desktop = request.app.state.desktop
    if not GRANTS <= set(client["grants"]):
        raise HTTPException(403, "not_granted")
    status = "busy" if desktop.busy else await probe(desktop.settings.skydive)
    if desktop.allowed(request.headers.get("authorization")) != client["id"]:
        raise HTTPException(403, "not_granted")
    return dict(status=status, history=desktop.history(client["id"]))


@router.get("/api/skydive/runs/{run_id}")
async def receipt(run_id: ID, request: Request, client=Depends(requires("skydive"))):
    """Reconcile a disconnected viewer without starting or probing any desktop process."""
    desktop = request.app.state.desktop
    if not GRANTS <= set(client["grants"]):
        raise HTTPException(403, "not_granted")
    rows = desktop.history(client["id"], run_id)
    if not rows:
        raise HTTPException(404, "unknown_run")
    return rows[0]


@router.websocket("/api/skydive/run")
async def run(socket: WebSocket):
    state = socket.app.state
    desktop = state.desktop
    auth = socket.headers.get("authorization")
    owner = desktop.allowed(auth)
    if socket.headers.get("origin") or not owner:
        await socket.close(code=1008)
        return
    await socket.accept()
    try:
        raw = await asyncio.wait_for(socket.receive(), 8)
        if raw["type"] == "websocket.disconnect":
            return
        text = raw.get("text")
        if not text or len(text.encode()) > 16384:
            raise ValueError("Invalid order")
        order = Order.model_validate_json(text)
        lease = state.view_lease
        if lease is None or lease[0] != owner:
            result = Event(phase="ended", issue="screenRequired", sent=False)
        elif desktop.busy:
            result = Event(phase="ended", issue="busy", sent=False)
        elif desktop.allowed(auth) != owner:
            result = Event(phase="ended", issue="not_granted", sent=False)
        else:
            desktop.busy = True
            try:
                result = await desktop.run(
                    socket, owner, lease, order, lambda: desktop.allowed(auth) == owner
                )
            except sqlite3.IntegrityError:
                result = Event(phase="ended", issue="alreadyUsed", sent=False)
            finally:
                desktop.busy = False
        await transmit(socket, result)
    except (ValidationError, ValueError, TimeoutError):
        await transmit(socket, Event(phase="ended", issue="invalidRequest", sent=False))
    except (OSError, RuntimeError, WebSocketDisconnect, sqlite3.Error):
        await transmit(socket, Event(phase="ended", issue="exitUnconfirmed"))
    finally:
        with contextlib.suppress(RuntimeError, OSError, WebSocketDisconnect):
            await socket.close()
