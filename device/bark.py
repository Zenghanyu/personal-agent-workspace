"""Opt-in Bark notification transport. Only the device holder can activate a pairing."""

import asyncio
import hashlib
import json
import os
import secrets
import stat
import time
from pathlib import Path
from typing import Literal
from uuid import UUID

import httpx
from cryptography.fernet import Fernet, InvalidToken
from fastapi import APIRouter, Depends, HTTPException, Request, Response
from pydantic import BaseModel, ConfigDict, Field, field_validator

from .access import authenticated, capabilities

router = APIRouter(prefix="/api/notifications/bark")
MEMBER = Depends(authenticated)
DESTINATION = "https://api.day.app/push"
GRANTS = {"review", "chat", "resume"}
LIFETIME = 30 * 86400
CODE_TTL = 300


def provider_file(home: Path):
    return home / "bark.key"


def configure(home, enabled):
    path = provider_file(home)
    if enabled:
        if not path.exists():
            fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, "wb") as output:
                output.write(Fernet.generate_key())
        return load_secret(home)
    path.unlink(missing_ok=True)
    return None


def load_secret(home):
    path = provider_file(home)
    if not path.exists():
        return None
    info = path.lstat()
    if not stat.S_ISREG(info.st_mode) or info.st_size != 44:
        raise ValueError("invalid_bark_key")
    if os.name == "posix" and (info.st_mode & 0o077 or info.st_uid != os.getuid()):
        raise ValueError("insecure_bark_key")
    return Fernet(path.read_bytes())


class BindRequest(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    key: str = Field(pattern="^[a-zA-Z0-9_-]{8,128}$", repr=False)

    @field_validator("key")
    @classmethod
    def reject_example(cls, value):
        if value.lower() in {"your_key", "yourkey", "your_device_key", "yourdevicekey"}:
            raise ValueError("bark_example_key")
        return value


class Verification(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    ticket: str = Field(pattern="^[a-f0-9]{24}$")
    code: str = Field(pattern="^[0-9]{6}$", repr=False)


class SeenItem(BaseModel):
    model_config = ConfigDict(extra="forbid")
    kind: Literal["review", "job", "result", "plan"]
    id: UUID


class ResultPreference(BaseModel):
    model_config = ConfigDict(extra="forbid")
    mode: Literal["off", "important", "all"]


class Seen(BaseModel):
    model_config = ConfigDict(extra="forbid")
    items: list[SeenItem] = Field(min_length=1, max_length=64)


def fingerprint(value):
    return hashlib.sha256(value.encode("ascii")).hexdigest()


def url_for(alert):
    return f"paw-workspace://{alert.kind}/{alert.destination}/{fingerprint(alert.route)}"


class Bark:
    def __init__(self, store, settings):
        self.db = store.db
        self.settings = settings
        self.secret = load_secret(store.home)
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS bark_pending(
                    owner TEXT PRIMARY KEY,ticket TEXT NOT NULL,proof TEXT NOT NULL,
                    sealed TEXT NOT NULL,expires REAL NOT NULL,attempts INTEGER NOT NULL
                );
                CREATE TABLE IF NOT EXISTS bark_requests(owner TEXT NOT NULL,sent REAL NOT NULL);
                CREATE TABLE IF NOT EXISTS bark_results(
                    owner TEXT PRIMARY KEY, mode TEXT NOT NULL, since REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS bark_plans(
                    owner TEXT PRIMARY KEY, mode TEXT NOT NULL, since REAL NOT NULL
                );
                CREATE TRIGGER IF NOT EXISTS bark_plans_cleanup AFTER DELETE ON push_targets BEGIN
                    DELETE FROM bark_plans WHERE owner=OLD.owner;
                END;
                CREATE TRIGGER IF NOT EXISTS bark_plans_permissions AFTER UPDATE OF grants ON clients
                WHEN OLD.grants!=NEW.grants BEGIN
                    DELETE FROM bark_plans WHERE owner=NEW.id;
                END;
                CREATE TRIGGER IF NOT EXISTS bark_results_cleanup AFTER DELETE ON push_targets BEGIN
                    DELETE FROM bark_results WHERE owner=OLD.owner;
                END;
                CREATE TRIGGER IF NOT EXISTS bark_results_permissions AFTER UPDATE OF grants ON clients
                WHEN OLD.grants!=NEW.grants BEGIN
                    DELETE FROM bark_results WHERE owner=NEW.id;
                END;
                CREATE TRIGGER IF NOT EXISTS bark_revoked AFTER UPDATE OF revoked ON clients
                WHEN NEW.revoked IS NOT NULL BEGIN
                    DELETE FROM bark_pending WHERE owner=NEW.id;
                    DELETE FROM bark_requests WHERE owner=NEW.id;
                END;
                CREATE TRIGGER IF NOT EXISTS bark_grants AFTER UPDATE OF grants ON clients
                WHEN OLD.grants!=NEW.grants BEGIN
                    DELETE FROM bark_pending WHERE owner=NEW.id;
                END;
            """)
            if not self.coordinates:
                db.execute("DELETE FROM bark_plans")
            if not self.secret:
                db.execute("DELETE FROM bark_pending")
                db.execute("DELETE FROM push_targets WHERE environment='bark'")
            else:
                db.execute("DELETE FROM bark_pending WHERE expires<=?", (time.time(),))

    def check(self, db, client):
        if not self.secret:
            raise HTTPException(409, "bark_unavailable")
        row = db.execute(
            "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (client["id"],)
        ).fetchone()
        if not row or not GRANTS.intersection(
            json.loads(row[0]), client["grants"], capabilities(self.settings)
        ):
            raise HTTPException(403, "not_granted")

    @property
    def coordinates(self):
        return self.settings.role == "host" and bool(self.settings.gateway)

    def status(self, client):
        if not self.secret or not GRANTS.intersection(client["grants"]):
            return {}
        now = time.time()
        with self.db() as db:
            row = db.execute(
                """SELECT expires,paused_until,COALESCE(b.mode,'off') AS mode,
                          COALESCE(p.mode,'off') AS plans FROM push_targets t
                   LEFT JOIN bark_results b ON b.owner=t.owner
                   LEFT JOIN bark_plans p ON p.owner=t.owner
                   WHERE t.owner=? AND environment='bark' AND expires>?""",
                (client["id"], now),
            ).fetchone()
            pending = db.execute(
                "SELECT ticket,expires FROM bark_pending WHERE owner=? AND expires>?",
                (client["id"], now),
            ).fetchone()
        return {
            "bark": {
                "active": bool(row),
                "expires": row["expires"] if row else None,
                "paused": bool(row and row["paused_until"] > now),
                "pending": dict(pending) if pending else None,
                "resultMode": row["mode"]
                if row and {"chat", "resume"}.intersection(client["grants"])
                else None,
                "planMode": row["plans"]
                if row and self.coordinates and "chat" in client["grants"]
                else None,
            }
        }

    def reserve(self, client, key):
        now = time.time()
        owner = client["id"]
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.check(db, client)
            db.execute("DELETE FROM bark_requests WHERE sent<?", (now - 600,))
            db.execute("DELETE FROM bark_pending WHERE expires<=?", (now,))
            count, last = db.execute(
                "SELECT count(*),MAX(sent) FROM bark_requests WHERE owner=?", (owner,)
            ).fetchone()
            if count >= 5 or (last and now - last < 30):
                raise HTTPException(429, "bark_rate_limit")
            if db.execute(
                "SELECT 1 FROM push_targets WHERE owner=? AND environment!='bark' AND expires>?",
                (owner, now),
            ).fetchone():
                raise HTTPException(409, "push_conflict")
            ticket = secrets.token_hex(12)
            code = f"{secrets.randbelow(1_000_000):06d}"
            sealed = self.secret.encrypt(key.encode("ascii")).decode("ascii")
            db.execute("INSERT INTO bark_requests VALUES(?,?)", (owner, now))
            db.execute(
                "INSERT OR REPLACE INTO bark_pending VALUES(?,?,?,?,?,0)",
                (owner, ticket, fingerprint(ticket + code), sealed, now + CODE_TTL),
            )
        return {"ticket": ticket, "expires": now + CODE_TTL}, code

    def cancel(self, owner, ticket):
        with self.db() as db:
            db.execute("DELETE FROM bark_pending WHERE owner=? AND ticket=?", (owner, ticket))

    def confirm(self, client, request):
        now = time.time()
        owner = client["id"]
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.check(db, client)
            row = db.execute(
                "SELECT * FROM bark_pending WHERE owner=? AND ticket=? AND expires>?",
                (owner, request.ticket, now),
            ).fetchone()
            if not row or row["attempts"] >= 5:
                raise HTTPException(409, "bark_challenge_expired")
            if secrets.compare_digest(row["proof"], fingerprint(request.ticket + request.code)):
                if db.execute(
                    "SELECT 1 FROM push_targets WHERE owner=? AND environment!='bark' AND expires>?",
                    (owner, now),
                ).fetchone():
                    raise HTTPException(409, "push_conflict")
                db.execute("DELETE FROM push_targets WHERE owner=?", (owner,))
                db.execute(
                    "INSERT INTO push_targets VALUES(?,?,'bark','',?,?,0)",
                    (owner, row["sealed"], now, now + LIFETIME),
                )
                db.execute("DELETE FROM bark_pending WHERE owner=?", (owner,))
                return {"registered": True, "expires": now + LIFETIME}
            if row["attempts"] == 4:
                db.execute("DELETE FROM bark_pending WHERE owner=?", (owner,))
            else:
                db.execute("UPDATE bark_pending SET attempts=attempts+1 WHERE owner=?", (owner,))
        raise HTTPException(422, "bark_incorrect_code")

    def disable(self, owner):
        with self.db() as db:
            db.execute("DELETE FROM bark_pending WHERE owner=?", (owner,))
            db.execute("DELETE FROM push_targets WHERE owner=? AND environment='bark'", (owner,))

    def results(self, client, mode, *, plans=False):
        owner = client["id"]
        table = "bark_plans" if plans else "bark_results"
        required = {"chat"} if plans else {"chat", "resume"}
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.check(db, client)
            now = time.time()
            if not db.execute(
                "SELECT 1 FROM push_targets WHERE owner=? AND environment='bark' AND expires>?",
                (owner, now),
            ).fetchone():
                raise HTTPException(409, "bark_not_bound")
            if plans and not self.coordinates:
                raise HTTPException(403, "coordinator_disabled")
            if mode == "off":
                db.execute(f"DELETE FROM {table} WHERE owner=?", (owner,))
            else:
                row = db.execute("SELECT grants FROM clients WHERE id=?", (owner,)).fetchone()
                if not required.intersection(
                    json.loads(row["grants"]), client["grants"], capabilities(self.settings)
                ):
                    raise HTTPException(403, "not_granted")
                db.execute(
                    f"""INSERT INTO {table} VALUES(?,?,?) ON CONFLICT(owner) DO UPDATE SET
                       mode=excluded.mode,since=excluded.since WHERE mode!=excluded.mode""",
                    (owner, mode, now),
                )
        return {"mode": mode}

    def seen(self, client, items):
        # Receiving an item in the foreground only suppresses its duplicate alert.
        # It never changes the item itself or the original worker's pending decision.
        now = time.time()
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.check(db, client)
            owner = client["id"]
            if not db.execute(
                "SELECT 1 FROM push_targets WHERE owner=? AND environment='bark' AND expires>?",
                (owner, now),
            ).fetchone():
                return
            for item in items:
                identifier = str(item.id)
                if item.kind == "review":
                    row = db.execute(
                        "SELECT expires,grant_name FROM reviews WHERE owner=? AND id=? AND state='pending'",
                        (owner, identifier),
                    ).fetchone()
                elif item.kind == "plan":
                    row = db.execute(
                        """SELECT e.created+300,'chat' FROM plan_notices e JOIN plans p ON p.id=e.plan
                           WHERE p.owner=? AND e.id=?""",
                        (owner, identifier),
                    ).fetchone()
                elif item.kind == "result":
                    row = db.execute(
                        """SELECT updated+300,action FROM jobs WHERE owner=? AND id=?
                           AND state IN ('completed','failed','interrupted')""",
                        (owner, identifier),
                    ).fetchone()
                else:
                    row = db.execute(
                        "SELECT created+300,action FROM jobs WHERE owner=? AND id=? AND state='waiting'",
                        (owner, identifier),
                    ).fetchone()
                if row and row[0] > now and row[1] in client["grants"]:
                    db.execute(
                        "INSERT OR REPLACE INTO push_attempts VALUES(?,?,?,4,?,?)",
                        (owner, item.kind, identifier, row[0], row[0]),
                    )

    @staticmethod
    async def post(client, key, title, body, url, identifier, *, ttl=0):
        # The key must never appear in a request URL or a log line.
        # A short-lived entry lets the user find a banner silenced by Focus.
        history = {"isArchive": "1", "ttl": str(min(ttl, CODE_TTL))} if ttl > 0 else {"isArchive": "0"}
        try:
            response = await client.post(
                DESTINATION,
                json={
                    "device_key": key,
                    "title": title,
                    "body": body,
                    "group": "Workspace",
                    "id": identifier,
                    "url": url,
                    **history,
                },
            )
            if response.status_code == 429 or response.status_code >= 500:
                return "retry"
            if response.status_code != 200:
                return "rejected"
            data = response.json()
            return "sent" if isinstance(data, dict) and data.get("code") == 200 else "rejected"
        except (httpx.HTTPError, ValueError):
            return "retry"

    async def challenge(self, client, key):
        ticket, code = await asyncio.to_thread(self.reserve, client, key)
        try:
            async with httpx.AsyncClient(trust_env=False, follow_redirects=False, timeout=6) as http:
                result = await self.post(
                    http,
                    key,
                    "Workspace 绑定验证",
                    f"验证码 {code}，5 分钟内有效。点按返回，仅绑定自己刚发起的请求。",
                    f"paw-workspace://verify/{ticket['ticket']}/{code}",
                    "workspace-" + ticket["ticket"],
                    ttl=CODE_TTL,
                )
            if result != "sent":
                raise HTTPException(502, "bark_unreachable" if result == "retry" else "bark_rejected")
            return ticket
        except (Exception, asyncio.CancelledError):
            await asyncio.to_thread(self.cancel, client["id"], ticket["ticket"])
            raise

    def current_plan(self, alert):
        if not self.coordinates:
            return False
        now = time.time()
        with self.db() as db:
            row = db.execute(
                """SELECT c.grants FROM plan_notices e JOIN plans p ON p.id=e.plan
                   JOIN bark_plans r ON r.owner=p.owner JOIN clients c ON c.id=r.owner
                   JOIN push_targets t ON t.owner=c.id JOIN push_attempts a ON a.owner=c.id
                   WHERE e.id=? AND e.plan=? AND e.kind=? AND p.owner=? AND c.revoked IS NULL
                     AND t.environment='bark' AND t.token=? AND t.expires>? AND t.paused_until<=?
                     AND a.kind='plan' AND a.item=e.id AND a.attempts=? AND a.next_try!=a.expires
                     AND e.created>=r.since AND (r.mode='all' OR e.kind!='completed')
                     AND (e.kind!='attention' OR p.expires>?)""",
                (
                    alert.item,
                    alert.plan,
                    alert.phase,
                    alert.owner,
                    alert.token,
                    now,
                    now,
                    alert.attempts,
                    now,
                ),
            ).fetchone()
        return bool(row and "chat" in json.loads(row["grants"]))

    async def send(self, http, alert):
        if alert.expires <= time.time():
            return "closed"
        if not self.secret:
            return "unregistered"
        if alert.kind == "plan" and not await asyncio.to_thread(self.current_plan, alert):
            return "closed"
        try:
            key = self.secret.decrypt(alert.token.encode()).decode("ascii")
        except (InvalidToken, UnicodeError):
            return "unregistered"
        title = "Workspace · 等你回答" if alert.question else "Workspace · 需要你授权"
        body = "点按打开助手，核对设备和项目后处理。"
        if alert.kind == "job":
            title = "Workspace · 等你确认任务"
        if alert.kind == "result":
            title = "Workspace · 任务有新结果"
            body = "点按打开助手，查看任务详情。"
        if alert.kind == "plan":
            title = {
                "attention": "Workspace · 协作需要处理",
                "expired": "Workspace · 协作已到期",
                "completed": "Workspace · 协作已完成",
            }[alert.phase]
            body = "点按查看协作进度。"
        return await self.post(
            http,
            key,
            title,
            body,
            url_for(alert),
            fingerprint(alert.route + "." + alert.item if alert.kind == "plan" else alert.route),
            ttl=max(1, min(CODE_TTL, int(alert.expires - time.time()))),
        )


@router.post("/start")
async def start(body: BindRequest, request: Request, client=MEMBER):
    return await request.app.state.push.bark.challenge(client, body.key)


@router.post("/confirm")
def confirm(body: Verification, request: Request, client=MEMBER):
    return request.app.state.push.confirm_bark(client, body)


@router.post("/seen")
def seen(body: Seen, request: Request, client=MEMBER):
    request.app.state.push.bark.seen(client, body.items)
    return {"recorded": True}


@router.post("/results")
def results(body: ResultPreference, request: Request, client=MEMBER):
    return request.app.state.push.bark.results(client, body.mode)


@router.post("/plans")
def plans(body: ResultPreference, request: Request, client=MEMBER):
    return request.app.state.push.bark.results(client, body.mode, plans=True)


@router.delete("", status_code=204)
def disable(request: Request, client=MEMBER):
    request.app.state.push.bark.disable(client["id"])
    return Response(status_code=204)
