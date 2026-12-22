"""Short-lived, pairing-private copies. A deposit ticket can only fill one reserved slot."""

import asyncio
import hashlib
import json
import os
import re
import secrets
import sqlite3
import stat
import threading
import time
from contextlib import contextmanager
from typing import Literal

from fastapi import APIRouter, Body, Depends, HTTPException, Query, Request, Response
from pydantic import Field, field_validator

from .access import requires
from .deliveries import Deliveries, Delivery, fingerprint, root_fd
from .uploads import MAX_FILE, MAX_PART, RESERVE, Offer, writer

router = APIRouter(prefix="/api/cache")
HEX = "^[a-f0-9]{64}$"
NODE = "^[a-f0-9]{8}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{4}-[a-f0-9]{12}$"
RESERVATION = 3600
LIMIT = 4 * MAX_FILE
FOLDER = ".paw-cache"


class Reservation(Offer):
    source: str = Field(pattern=NODE)
    original: str = Field(pattern=HEX)
    days: Literal[1, 7]

    @field_validator("days", mode="before")
    @classmethod
    def integer_days(cls, value):
        if type(value) is not int:
            raise ValueError("invalid_retention")
        return value


def deposit_key(request: Request):
    header = request.headers.get("authorization", "")
    if not re.fullmatch("Deposit [a-f0-9]{64}", header):
        raise HTTPException(401, "ticket_required")
    return hashlib.sha256(header[8:].encode()).hexdigest()


def writable(settings, grants):
    return (
        os.name == "posix"
        and settings.role in ("host", "secondary")
        and {"files", "upload"}.issubset(grants)
    )


class Copies:
    def __init__(self, store, settings):
        self.db = store.db
        self.settings = settings
        self.root = settings.directory
        self.lock = threading.RLock()
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS cached_copies(
                    id TEXT PRIMARY KEY, owner TEXT NOT NULL, source TEXT NOT NULL, original TEXT NOT NULL,
                    name TEXT NOT NULL, size INTEGER NOT NULL, sha256 TEXT NOT NULL, days INTEGER NOT NULL,
                    proof TEXT, version TEXT NOT NULL, updated REAL NOT NULL, expires REAL NOT NULL, ready REAL,
                    UNIQUE(owner,source,original)
                );
                CREATE INDEX IF NOT EXISTS cached_expiry ON cached_copies(expires);
                CREATE TRIGGER IF NOT EXISTS cached_revoke AFTER UPDATE OF revoked ON clients
                WHEN NEW.revoked IS NOT NULL BEGIN
                    UPDATE cached_copies SET expires=0,proof=NULL WHERE owner=NEW.id;
                END;
                CREATE TRIGGER IF NOT EXISTS cached_changed AFTER UPDATE OF grants ON clients
                WHEN OLD.grants!=NEW.grants BEGIN
                    UPDATE cached_copies SET proof=NULL WHERE owner=NEW.id AND ready IS NULL;
                END;
            """)

    @contextmanager
    def directory(self, *, create=False):
        try:
            with root_fd(self.root) as parent:
                if create:
                    try:
                        os.mkdir(FOLDER, 0o700, dir_fd=parent)
                    except FileExistsError:
                        pass
                with root_fd(FOLDER, parent=parent) as fd:
                    yield fd
        except (OSError, ValueError) as exc:
            raise HTTPException(409, "cache_unavailable") from exc

    @staticmethod
    def checked(row, info):
        stamp = tuple(json.loads(row["version"]))
        current = fingerprint(info)
        return (
            stat.S_ISREG(info.st_mode)
            and info.st_uid == os.geteuid()
            and info.st_nlink == 1
            and not info.st_mode & 0o077
            and info.st_size <= row["size"]
            and (stamp == current if row["ready"] else stamp[:2] == current[:2])
        )

    @staticmethod
    def status(row, offset):
        return dict(
            id=row["id"],
            source=row["source"],
            original=row["original"],
            name=row["name"],
            size=row["size"],
            sha256=row["sha256"],
            days=row["days"],
            expires=row["expires"],
            complete=row["ready"] is not None,
            offset=offset,
        )

    @staticmethod
    def info(directory, row):
        if not re.fullmatch(HEX, row["id"]):
            raise HTTPException(409, "copy_changed")
        info = os.stat(row["id"], dir_fd=directory, follow_symlinks=False)
        if not Copies.checked(row, info):
            raise HTTPException(409, "copy_changed")
        return info

    def prune(self):
        with self.lock, self.db() as db:
            rows = db.execute("SELECT * FROM cached_copies WHERE expires<=?", (time.time(),)).fetchall()
            if not rows:
                return
            with self.directory(create=True) as directory:
                for row in rows:
                    try:
                        self.info(directory, row)
                        os.unlink(row["id"], dir_fd=directory)
                    except FileNotFoundError:
                        pass
                    except (HTTPException, OSError):
                        # Leave replacements alone. The expired row cannot authorize access.
                        continue
                    db.execute("DELETE FROM cached_copies WHERE id=?", (row["id"],))

    async def run(self):
        if os.name != "posix":
            return
        while True:
            try:
                await asyncio.to_thread(self.prune)
            except (HTTPException, OSError, sqlite3.Error):
                pass
            await asyncio.sleep(60)

    def reserve(self, owner, offer):
        if (
            os.name != "posix"
            or self.settings.role not in ("host", "secondary")
            or offer.source == self.settings.id
        ):
            raise HTTPException(403, "invalid_cache_target")
        with self.lock:
            self.prune()
            with self.directory(create=True) as directory, self.db() as db:
                db.execute("BEGIN IMMEDIATE")
                client = db.execute(
                    "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (owner,)
                ).fetchone()
                if not client or not writable(self.settings, json.loads(client["grants"])):
                    raise HTTPException(403, "permission_denied")
                now = time.time()
                row = db.execute(
                    "SELECT * FROM cached_copies WHERE owner=? AND source=? AND original=?",
                    (owner, offer.source, offer.original),
                ).fetchone()
                ticket = secrets.token_hex(32)
                proof = hashlib.sha256(ticket.encode()).hexdigest()
                if row:
                    if row["expires"] <= now or any(
                        row[k] != getattr(offer, k) for k in ("sha256", "name", "size")
                    ):
                        raise HTTPException(409, "copy_changed")
                    offset = self.info(directory, row).st_size
                    if row["ready"]:
                        return self.status(row, offset)
                    if row["proof"] and now - row["updated"] < 12:
                        raise HTTPException(409, "copy_busy")
                    key = row["id"]
                    db.execute(
                        "UPDATE cached_copies SET days=?,proof=?,updated=?,expires=? WHERE id=?",
                        (offer.days, proof, now, now + RESERVATION, key),
                    )
                else:
                    total, count, pending = db.execute(
                        "SELECT coalesce(sum(size),0),count(*),coalesce(sum(ready IS NULL),0) FROM cached_copies"
                    ).fetchone()
                    if total + offer.size > LIMIT or count >= 128 or pending >= 8:
                        raise HTTPException(429, "cache_limit")
                    available = os.fstatvfs(directory)
                    if available.f_bavail * available.f_frsize < RESERVE + offer.size:
                        raise HTTPException(507, "storage_full")
                    key = secrets.token_hex(32)
                    handle = os.open(
                        key,
                        os.O_CREAT | os.O_EXCL | os.O_WRONLY | os.O_NOFOLLOW,
                        0o600,
                        dir_fd=directory,
                    )
                    try:
                        version = json.dumps(fingerprint(os.fstat(handle)))
                        db.execute(
                            "INSERT INTO cached_copies VALUES(?,?,?,?,?,?,?,?,?,?,?,?,NULL)",
                            (
                                key,
                                owner,
                                offer.source,
                                offer.original,
                                offer.name,
                                offer.size,
                                offer.sha256,
                                offer.days,
                                proof,
                                version,
                                now,
                                now + RESERVATION,
                            ),
                        )
                    except Exception:
                        os.unlink(key, dir_fd=directory)
                        raise
                    finally:
                        os.close(handle)
                    offset = 0
                row = db.execute("SELECT * FROM cached_copies WHERE id=?", (key,)).fetchone()
                return {**self.status(row, offset), "ticket": ticket}

    def pending(self, db, key, proof):
        row = db.execute(
            """SELECT f.*,c.grants FROM cached_copies f JOIN clients c ON f.owner=c.id
               WHERE f.id=? AND f.proof=? AND f.ready IS NULL AND f.expires>? AND c.revoked IS NULL""",
            (key, proof, time.time()),
        ).fetchone()
        if not row or not writable(self.settings, json.loads(row["grants"])):
            raise HTTPException(404, "deposit_missing")
        return row

    def transfer(self, key, proof, *, data=None, offset=0, finish=False):
        with self.lock, self.db() as db:
            row = self.pending(db, key, proof)
            with self.directory() as directory:
                info = self.info(directory, row)
                if data is not None:
                    if offset != info.st_size:
                        raise HTTPException(409, "offset_mismatch")
                    if not data or len(data) > MAX_PART or offset + len(data) > row["size"]:
                        raise HTTPException(413, "invalid_chunk")
                    available = os.fstatvfs(directory)
                    if available.f_bavail * available.f_frsize < RESERVE + len(data):
                        raise HTTPException(507, "storage_full")
                    handle = os.open(key, os.O_WRONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=directory)
                    try:
                        if fingerprint(info) != fingerprint(os.fstat(handle)):
                            raise HTTPException(409, "copy_changed")
                        os.lseek(handle, offset, os.SEEK_SET)
                        view = memoryview(data)
                        while view:
                            written = os.write(handle, view)
                            if written <= 0:
                                raise HTTPException(507, "storage_full")
                            view = view[written:]
                        os.fsync(handle)
                    finally:
                        os.close(handle)
                    db.execute("UPDATE cached_copies SET updated=? WHERE id=?", (time.time(), key))
                    return dict(offset=offset + len(data))
                if not finish:
                    return {**self.status(row, info.st_size), "target": self.settings.id}
                if info.st_size != row["size"]:
                    raise HTTPException(409, "upload_incomplete")
                file = Deliveries.inspect(directory, key, None, max_bytes=row["size"])
                if not file or file.sha256 != row["sha256"] or file.version != fingerprint(info):
                    raise HTTPException(422, "upload_corrupt")
                db.execute("BEGIN IMMEDIATE")
                self.pending(db, key, proof)
                now = time.time()
                db.execute(
                    "UPDATE cached_copies SET updated=?,ready=?,expires=?,version=?,proof=NULL WHERE id=?",
                    (now, now, now + row["days"] * 86400, json.dumps(file.version), key),
                )
                return dict(complete=True, offset=file.size)

    def listing(self, owner, *, complete=False):
        with self.lock, self.db() as db:
            rows = db.execute(
                "SELECT * FROM cached_copies WHERE owner=? AND expires>? ORDER BY updated DESC",
                (owner, time.time()),
            ).fetchall()
            if not rows:
                return []
            result = []
            with self.directory() as directory:
                for row in rows:
                    if complete and row["ready"] is None:
                        continue
                    try:
                        info = self.info(directory, row)
                    except (OSError, HTTPException):
                        continue
                    if complete:
                        result.append(
                            dict(
                                id=row["id"],
                                name=row["name"],
                                size=row["size"],
                                sha256=row["sha256"],
                                modified=row["ready"],
                                cache=dict(
                                    source=row["source"],
                                    original=row["original"],
                                    expires=row["expires"],
                                ),
                            )
                        )
                    else:
                        result.append(self.status(row, info.st_size))
            return result

    def download(self, owner, key, offset, length):
        with self.lock, self.db() as db:
            row = db.execute(
                "SELECT * FROM cached_copies WHERE id=? AND owner=? AND ready IS NOT NULL AND expires>?",
                (key, owner, time.time()),
            ).fetchone()
            if not row:
                raise HTTPException(404, "file_missing")
            with self.directory() as directory:
                self.info(directory, row)
                file = Delivery(
                    key, row["sha256"], row["ready"], row["size"], tuple(json.loads(row["version"]))
                )
                return Deliveries.read_chunk(directory, file, offset, length)

    def delete(self, owner, key):
        with self.lock, self.db() as db:
            row = db.execute(
                "SELECT * FROM cached_copies WHERE owner=? AND id=?", (owner, key)
            ).fetchone()
            if not row:
                raise HTTPException(404, "copy_missing")
            with self.directory() as directory:
                try:
                    self.info(directory, row)
                    os.unlink(key, dir_fd=directory)
                except FileNotFoundError:
                    pass
            db.execute("DELETE FROM cached_copies WHERE owner=? AND id=?", (owner, key))


@router.post("")
def reserve(request: Request, offer: Reservation, owner=Depends(writer)):
    return request.app.state.copies.reserve(owner, offer)


@router.get("")
def listing(request: Request, client=Depends(requires("files"))):
    return request.app.state.copies.listing(client["id"])


@router.delete("/{key}", status_code=204)
def delete(request: Request, key: str, owner=Depends(writer)):
    request.app.state.copies.delete(owner, key)
    return Response(status_code=204)


@router.get("/deposit/{key}")
def inspect(request: Request, key: str, proof=Depends(deposit_key)):
    return request.app.state.copies.transfer(key, proof)


@router.patch("/deposit/{key}")
def append(
    request: Request,
    key: str,
    offset: int = Query(ge=0),
    data: bytes = Body(media_type="application/octet-stream", max_length=MAX_PART),
    proof=Depends(deposit_key),
):
    return request.app.state.copies.transfer(key, proof, data=data, offset=offset)


@router.post("/deposit/{key}")
def commit(request: Request, key: str, proof=Depends(deposit_key)):
    return request.app.state.copies.transfer(key, proof, finish=True)
