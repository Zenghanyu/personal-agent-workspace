"""Only a local window may open an inbox, approve a peer, or remove trust."""

import json
import math
import secrets
import threading
import time
from dataclasses import dataclass, field
from typing import Annotated, Literal

from fastapi import Depends, HTTPException
from pydantic import BaseModel, ConfigDict, Field

from desktop.recovery import SetupError
from device.access import authenticated, capabilities
from device.cache_peers import CachePeer

SCOPES = {"cache": {"files"}, "coordinator": {"sessions", "resume"}}
Pairing = Annotated[dict, Depends(authenticated)]


class Proposal(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    nonce: str = Field(pattern="^[a-f0-9]{32}$", repr=False)
    purpose: Literal["cache", "coordinator"]
    peer: CachePeer


@dataclass(frozen=True)
class Review:
    owner: str
    purpose: str
    nonce: str = field(repr=False)
    deadline: float
    until: float
    profile: str | None = field(default=None, repr=False)

    @property
    def seconds(self):
        return max(0, math.ceil(min(self.deadline - time.monotonic(), self.until - time.time())))


@dataclass(frozen=True)
class Entry:
    purpose: str
    identifier: str
    profile: str = field(repr=False)

    @property
    def peer(self):
        try:
            peer = CachePeer.model_validate_json(self.profile)
            if peer.id == self.identifier:
                return peer
        except ValueError:
            pass
        return None  # Keep expired identities removable without trusting their contents.


class PeerSetup:
    def __init__(self, app):
        state = app.state
        self.settings = state.settings
        self.db = state.store.db
        self.destinations = state.forwarding.peers
        self.coordinators = state.plan_worker.trusted
        self.review = None
        self.lock = threading.RLock()
        # A change followed by a re-grant must still invalidate the open window.
        # Only a local generation marker goes to disk, never an unapproved peer.
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS peer_setup_window(owner TEXT PRIMARY KEY, generation TEXT);
                DELETE FROM peer_setup_window;
                CREATE TRIGGER IF NOT EXISTS peer_setup_changed
                AFTER UPDATE OF hash,grants,revoked ON clients
                WHEN OLD.hash IS NOT NEW.hash OR OLD.grants IS NOT NEW.grants OR OLD.revoked IS NOT NEW.revoked
                BEGIN DELETE FROM peer_setup_window WHERE owner=OLD.id; END;
                CREATE TRIGGER IF NOT EXISTS peer_setup_removed AFTER DELETE ON clients
                BEGIN DELETE FROM peer_setup_window WHERE owner=OLD.id; END;
            """)
        state.peer_setup = self

        @app.get("/api/peer-setup")
        def inspect(client: Pairing):
            with self.lock:
                item = self.current()
                if not item or item.owner != client["id"]:
                    raise HTTPException(404, "setup_closed")
                selected = {}
                if item.profile:
                    try:
                        peer = CachePeer.model_validate_json(item.profile)
                    except ValueError as exc:
                        self.review = None
                        raise HTTPException(404, "setup_closed") from exc
                    selected = {"marker": peer.marker, "endpoint": f"https://{peer.address}:{peer.port}"}
                return {
                    "purpose": item.purpose, "nonce": item.nonce, "seconds": item.seconds,
                    "submitted": item.profile is not None, **selected,
                }

        @app.post("/api/peer-setup", status_code=202)
        def propose(body: Proposal, client: Pairing):
            with self.lock:
                item = self.current()
                if (
                    not item or item.owner != client["id"] or item.purpose != body.purpose
                    or item.nonce != body.nonce
                ):
                    raise HTTPException(404, "setup_closed")
                if item.profile is not None:
                    raise HTTPException(409, "proposal_pending")
                if not self.valid(item.purpose, body.peer):
                    raise HTTPException(422, "invalid_peer")
                self.review = Review(
                    item.owner, item.purpose, item.nonce, item.deadline, item.until, body.peer.model_dump_json()
                )
                return {"pending": True}

    def valid(self, purpose, peer):
        if peer.address == self.settings.address and (
            peer.address != "127.0.0.1" or peer.port == self.settings.port
        ):
            return False
        if purpose == "cache":
            return self.destinations.suitable(peer)
        return purpose == "coordinator" and self.coordinators.allowed(peer)

    def permitted(self, db, owner, purpose):
        row = db.execute(
            "SELECT grants FROM clients WHERE id=? AND revoked IS NULL AND hash IS NOT NULL", (owner,)
        ).fetchone()
        return (
            row and purpose in SCOPES
            and SCOPES[purpose].issubset(json.loads(row["grants"]))
            and SCOPES[purpose].issubset(capabilities(self.settings))
        )

    def begin(self, owner, purpose):
        with self.lock, self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            if not self.permitted(db, owner, purpose):
                raise SetupError("所选手机没有此用途所需的权限。请先核对配对。")
            self.generation = secrets.token_hex(16)
            db.execute("DELETE FROM peer_setup_window")
            db.execute("INSERT INTO peer_setup_window VALUES(?,?)", (owner, self.generation))
            self.review = Review(owner, purpose, secrets.token_hex(16), time.monotonic() + 120, time.time() + 120)
            return self.review

    def active(self, db, item):
        return (
            item is not None and self.review is item and item.seconds
            and db.execute(
                "SELECT 1 FROM peer_setup_window WHERE owner=? AND generation=?",
                (item.owner, self.generation),
            ).fetchone()
            and self.permitted(db, item.owner, item.purpose)
        )

    def current(self):
        with self.lock, self.db() as db:
            if not self.active(db, self.review):
                self.review = None
            return self.review

    def cancel(self):
        with self.lock:
            self.review = None
            with self.db() as db:
                db.execute("DELETE FROM peer_setup_window")

    def approve(self, item):
        with self.lock, self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            if not self.active(db, item) or not item.profile:
                raise SetupError("接收已结束或配对已变化。请重新发起。")
            self.review = None
            try:
                peer = CachePeer.model_validate_json(item.profile)
                if not self.valid(item.purpose, peer):
                    raise ValueError("invalid peer")
                registry = self.destinations if item.purpose == "cache" else self.coordinators
                registry.trust_in(db, peer)
            except ValueError as exc:
                raise SetupError("无法添加。请核对证书、旧关联及设备数量限制。") from exc
            db.execute("DELETE FROM peer_setup_window")

    def entries(self, purpose):
        with self.db() as db:
            query = {
                "cache": "SELECT id,profile FROM cache_peers ORDER BY id",
                "coordinator": "SELECT id,profile FROM coordinators ORDER BY id",
            }[purpose]
            return [Entry(purpose, *row) for row in db.execute(query)]

    def remove(self, entry):
        with self.db() as db:
            query = {
                "cache": "DELETE FROM cache_peers WHERE id=? AND profile=?",
                "coordinator": "DELETE FROM coordinators WHERE id=? AND profile=?",
            }[entry.purpose]
            if not db.execute(query, (entry.identifier, entry.profile)).rowcount:
                raise SetupError("该关联已变化，请重新核对。")
