"""Pairing-specific preferences, conversation settings and conservative usage estimates."""

import json
import os
import secrets
import stat
import time
from dataclasses import dataclass, field
from typing import Literal

from cryptography.fernet import Fernet, InvalidToken
from fastapi import APIRouter, Depends, HTTPException, Query, Request
from pydantic import BaseModel, ConfigDict, Field, StrictBool, field_validator

from .access import requires
from .execution import ExecutionError

router = APIRouter(prefix="/api/assistant")
chat = requires("chat")
DEFAULT = "default"
INITIAL = "0" * 32

# Off-peak nanodollars per token (cache hit, miss, completion). Peak is twice this rate.
# Reference: https://api-docs.deepseek.com/quick_start/pricing (2026-12-22)
PRICES = {"deepseek/deepseek-flash": (3, 150, 600), "deepseek/deepseek-v4-pro": (22, 660, 1980)}
PRICE_VERSION = "2026-12-22"


class Preferences(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    model: Literal["default", "deepseek/deepseek-flash", "deepseek/deepseek-v4-pro"] = DEFAULT
    enabled: StrictBool = False
    notes: str = Field(default="", max_length=1800, repr=False)

    @field_validator("notes")
    @classmethod
    def plain_text(cls, value):
        if any(not char.isprintable() and char not in "\n\t" for char in value):
            raise ValueError("Unsupported character")
        return value.strip()


class Update(Preferences):
    version: str = Field(pattern="^[a-f0-9]{32}$")


@dataclass
class ChatContext:
    version: str
    selected: str
    active: str
    notes: str = field(default="", repr=False)
    omit: bool = False
    usage: dict = field(default_factory=dict, repr=False)

    def receive(self, usage):
        if not isinstance(usage, dict):
            return
        inputs = usage.get("prompt_tokens")
        outputs = usage.get("completion_tokens")
        if not all(type(n) is int and 0 <= n <= 100_000_000 for n in (inputs, outputs)):
            return
        total = usage.get("total_tokens")
        if type(total) is int and inputs + outputs != total:
            return
        details = usage.get("prompt_tokens_details")
        cached = details.get("cached_tokens") if isinstance(details, dict) else None
        if type(cached) is not int or not 0 <= cached <= inputs:
            cached = None
        self.usage = dict(inputs=inputs, outputs=outputs, cached=cached)

    def cost(self):
        rates = PRICES.get(self.active)
        if not self.usage or rates is None:
            return None, None
        hit, miss, completion = rates
        n, o, c = (self.usage[k] for k in ("inputs", "outputs", "cached"))

        def estimate(cached):
            return cached * hit + (n - cached) * miss + o * completion

        return estimate(n if c is None else c), 2 * estimate(0 if c is None else c)


def configured_model(path):
    if not path:
        return "gateway"
    try:
        agents = json.loads(path.read_text())["agents"]
        model = agents["entries"]["paw"].get("model") or agents.get("defaults", {}).get("model")
        if isinstance(model, dict):
            model = model.get("primary")
        return model if isinstance(model, str) and model in PRICES else "gateway"
    except (OSError, ValueError, TypeError, KeyError, AttributeError):
        return "gateway"


class Profiles:
    def __init__(self, store, settings):
        self.db = store.db
        self.key = store.home / "assistant.key"
        self.settings = settings
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS assistant_preferences(
                    owner TEXT PRIMARY KEY, version TEXT NOT NULL, payload BLOB NOT NULL
                );
                CREATE TABLE IF NOT EXISTS chat_usage(
                    owner TEXT NOT NULL, item TEXT NOT NULL, version TEXT NOT NULL,
                    omit INTEGER NOT NULL DEFAULT 0, model TEXT, inputs INTEGER, outputs INTEGER, cached INTEGER,
                    low INTEGER, high INTEGER, prices TEXT, PRIMARY KEY(owner,item)
                );
                CREATE TRIGGER IF NOT EXISTS clear_assistant_preferences
                AFTER UPDATE OF revoked ON clients WHEN NEW.revoked IS NOT NULL
                BEGIN
                    DELETE FROM assistant_preferences WHERE owner=NEW.id;
                END;
            """)

    def cipher(self, create=False):
        if create and not self.key.exists():
            fd = os.open(self.key, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
            with os.fdopen(fd, "wb") as f:
                f.write(Fernet.generate_key())
        fd = os.open(self.key, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
        try:
            info = os.fstat(fd)
            if (
                not stat.S_ISREG(info.st_mode)
                or info.st_size != 44
                or info.st_nlink != 1
                or os.name == "posix"
                and (info.st_mode & 0o077 or info.st_uid != os.geteuid())
            ):
                raise ValueError("invalid_profile_key")
            return Fernet(os.read(fd, 44))
        finally:
            os.close(fd)

    @staticmethod
    def authorized(db, owner):
        row = db.execute(
            "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (owner,)
        ).fetchone()
        if not row or "chat" not in json.loads(row[0]):
            raise HTTPException(403, "not_granted")

    @staticmethod
    def version(db, owner):
        row = db.execute("SELECT version FROM assistant_preferences WHERE owner=?", (owner,)).fetchone()
        return row[0] if row else INITIAL

    def preferences(self, db, owner):
        row = db.execute(
            "SELECT version,payload FROM assistant_preferences WHERE owner=?", (owner,)
        ).fetchone()
        if not row:
            return INITIAL, Preferences()
        try:
            parsed = json.loads(self.cipher().decrypt(row["payload"]))
            if parsed["owner"] != owner or parsed["version"] != row["version"]:
                raise ValueError("invalid_profile")
            return row["version"], Preferences.model_validate(parsed["profile"])
        except (OSError, KeyError, TypeError, ValueError, InvalidToken):
            raise HTTPException(503, "profile_unavailable") from None

    def choices(self):
        return [DEFAULT, *sorted(set(self.settings.chat_models).intersection(PRICES))]

    def info(self, owner):
        with self.db() as db:
            self.authorized(db, owner)
            version, profile = self.preferences(db, owner)
        return dict(
            version=version,
            **profile.model_dump(),
            choices=self.choices(),
            defaultModel=configured_model(self.settings.gateway),
        )

    def save(self, owner, update):
        if update.model not in self.choices():
            raise HTTPException(403, "model_not_granted")
        if update.enabled and not update.notes:
            raise HTTPException(422, "empty_preferences")
        profile = Preferences.model_validate(update.model_dump(exclude={"version"}))
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.authorized(db, owner)
            version, previous = self.preferences(db, owner)
            if version != update.version:
                raise HTTPException(409, "preferences_changed")
            if profile != previous:
                version = secrets.token_hex(16)
                value = dict(owner=owner, version=version, profile=profile.model_dump())
                try:
                    sealed = self.cipher(create=True).encrypt(
                        json.dumps(value, ensure_ascii=False).encode()
                    )
                except (ValueError, OSError):
                    raise HTTPException(503, "profile_unavailable") from None
                db.execute(
                    "INSERT OR REPLACE INTO assistant_preferences VALUES(?,?,?)",
                    (owner, version, sealed),
                )
        return self.info(owner)

    def pin(self, db, owner, job, omit=False):
        db.execute(
            "INSERT INTO chat_usage(owner,item,version,omit) VALUES(?,?,?,?)",
            (owner, job, self.version(db, owner), int(omit)),
        )

    def context(self, owner, job):
        try:
            with self.db() as db:
                self.authorized(db, owner)
                version, profile = self.preferences(db, owner)
                row = db.execute(
                    "SELECT version,omit FROM chat_usage WHERE owner=? AND item=?", (owner, job)
                ).fetchone()
                if version != (row[0] if row else INITIAL):
                    raise ExecutionError("preferences_changed")
                if profile.model not in self.choices():
                    raise ExecutionError("model_not_granted")
                active = (
                    configured_model(self.settings.gateway)
                    if profile.model == DEFAULT
                    else profile.model
                )
                db.execute(
                    "UPDATE chat_usage SET model=? WHERE owner=? AND item=?", (active, owner, job)
                )
                omit = bool(row and row["omit"])
                return ChatContext(
                    version,
                    profile.model,
                    active,
                    profile.notes if profile.enabled and not omit else "",
                    omit,
                )
        except HTTPException as exc:
            raise ExecutionError(exc.detail) from None

    def record(self, owner, job, context):
        if not context.usage:
            return
        low, high = context.cost()
        with self.db() as db:
            db.execute(
                """UPDATE chat_usage SET inputs=?,outputs=?,cached=?,low=?,high=?,prices=?
                      WHERE owner=? AND item=? AND version=?""",
                (
                    context.usage["inputs"],
                    context.usage["outputs"],
                    context.usage["cached"],
                    low,
                    high,
                    PRICE_VERSION,
                    owner,
                    job,
                    context.version,
                ),
            )

    def usage(self, owner, days):
        with self.db() as db:
            self.authorized(db, owner)
            rows = db.execute(
                """
                SELECT coalesce(u.model,'unknown') AS model, count(*) AS completed,
                       count(j.tokens) AS reported, coalesce(sum(j.tokens),0) AS tokens,
                       coalesce(sum(u.inputs),0) AS inputs, coalesce(sum(u.outputs),0) AS outputs,
                       count(u.cached) AS cacheReports, coalesce(sum(u.cached),0) AS cached,
                       count(u.low) AS priced, coalesce(sum(u.low),0) AS low, coalesce(sum(u.high),0) AS high,
                       coalesce(sum(max(0,j.updated-j.started)),0) AS seconds
                FROM jobs j LEFT JOIN chat_usage u ON j.owner=u.owner AND j.id=u.item
                WHERE j.owner=? AND j.action='chat' AND j.state='completed' AND j.updated>=?
                GROUP BY coalesce(u.model,'unknown') ORDER BY completed DESC,model
            """,
                (owner, time.time() - days * 86400),
            ).fetchall()
        return dict(
            days=days, models=[dict(r) for r in rows], currency="USD", priceVersion=PRICE_VERSION
        )


@router.get("")
def settings(request: Request, client=Depends(chat)):
    return request.app.state.engine.profiles.info(client["id"])


@router.post("")
def change(request: Request, body: Update, client=Depends(chat)):
    return request.app.state.engine.profiles.save(client["id"], body)


@router.get("/usage")
def usage(request: Request, days: int = Query(30, ge=1, le=90), client=Depends(chat)):
    return request.app.state.engine.profiles.usage(client["id"], days)
