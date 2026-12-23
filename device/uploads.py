"""Client-scoped upload fragments and no-replace publication on the same volume."""

import contextlib
import hashlib
import os
import shutil
import stat
import time
from contextlib import contextmanager

from fastapi import APIRouter, Body, Depends, HTTPException, Query, Request
from pydantic import BaseModel, ConfigDict, Field, field_validator

from . import windows_files
from .access import requires
from .deliveries import filename, fingerprint, root_fd

router = APIRouter()
MAX_FILE = 1024**3
MAX_PART = 256 * 1024
MAX_PENDING = 2 * MAX_FILE
RESERVE = 128 * 1024**2
TTL = 24 * 3600
LIMIT = 8


class Offer(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    name: str = Field(min_length=1, max_length=240)
    size: int = Field(ge=0, le=MAX_FILE)
    sha256: str = Field(pattern="^[a-f0-9]{64}$")

    @field_validator("name")
    @classmethod
    def safe_name(cls, name):
        if not filename(name):
            raise ValueError("invalid_filename")
        return name


def writer(client=Depends(requires("upload"))):
    if "files" not in client["grants"]:
        raise HTTPException(403, "permission_denied")
    return client["id"]


@contextmanager
def part(directory, identifier, create=False):
    if os.name == "nt":
        with windows_files.open_file(
            directory, "." + identifier + ".part", partial=True, create=create
        ) as opened:
            yield opened
        return
    flags = os.O_RDWR | os.O_NOFOLLOW | os.O_NONBLOCK
    if create:
        flags |= os.O_CREAT
    fd = os.open("." + identifier + ".part", flags, 0o600, dir_fd=directory)
    try:
        info = os.fstat(fd)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_nlink != 1
            or info.st_uid != os.geteuid()
            or info.st_mode & 0o077
        ):
            raise HTTPException(409, "unsafe_partial_file")
        with os.fdopen(fd, "r+b", closefd=False) as stream:
            yield stream, info
    finally:
        os.close(fd)


class Uploads:
    def __init__(self, store, files):
        self.db = store.db
        self.files = files
        with self.db() as db:
            # Keep the original six-column table writable by older nodes on rollback.
            # The deterministic id is shared by every retry, even after a deletion.
            db.executescript("""
                BEGIN IMMEDIATE;
                CREATE TABLE IF NOT EXISTS uploads (
                    id TEXT PRIMARY KEY, owner TEXT NOT NULL, touched REAL NOT NULL,
                    name TEXT NOT NULL, size INTEGER NOT NULL, sha256 TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS upload_revisions (
                    id TEXT PRIMARY KEY, revision TEXT NOT NULL
                );
                INSERT OR IGNORE INTO upload_revisions SELECT id, lower(hex(randomblob(16))) FROM uploads;
                CREATE TRIGGER IF NOT EXISTS upload_created AFTER INSERT ON uploads BEGIN
                    INSERT INTO upload_revisions VALUES (NEW.id, lower(hex(randomblob(16))));
                END;
                CREATE TRIGGER IF NOT EXISTS upload_progress AFTER UPDATE OF touched ON uploads BEGIN
                    UPDATE upload_revisions SET revision=lower(hex(randomblob(16))) WHERE id=NEW.id;
                END;
                CREATE TRIGGER IF NOT EXISTS upload_removed AFTER DELETE ON uploads BEGIN
                    DELETE FROM upload_revisions WHERE id=OLD.id;
                END;
                CREATE TRIGGER IF NOT EXISTS upload_invalidated AFTER UPDATE OF grants, revoked ON clients
                WHEN NEW.revoked IS NOT NULL OR instr(NEW.grants, '"files"')=0 OR instr(NEW.grants, '"upload"')=0
                BEGIN
                    UPDATE uploads SET touched=0 WHERE owner=NEW.id;
                END;
                COMMIT;
            """)

    @contextmanager
    def access(self):
        try:
            with self.files.lock, root_fd(self.files.root) as directory:
                yield directory
        except (OSError, ValueError) as exc:
            raise HTTPException(503, "upload_directory_unavailable") from exc

    def remove(self, directory, identifier):
        with contextlib.suppress(FileNotFoundError):
            if os.name == "nt":
                with part(directory, identifier) as (stream, _):
                    windows_files.discard(stream)
            else:
                os.unlink("." + identifier + ".part", dir_fd=directory)
        self.forget(identifier)

    def forget(self, identifier):
        with self.db() as db:
            db.execute("DELETE FROM uploads WHERE id=?", (identifier,))

    def prune(self, directory):
        with self.db() as db:
            stale = db.execute(
                """
                SELECT id FROM uploads WHERE touched < ?
                OR NOT EXISTS (SELECT 1 FROM clients c WHERE c.id=uploads.owner AND c.revoked IS NULL
                                AND instr(c.grants, '"upload"')>0 AND instr(c.grants, '"files"')>0)
            """,
                (time.time() - TTL,),
            ).fetchall()
        for row in stale:
            self.remove(directory, row["id"])

    def revoked(self):
        with self.access() as directory:
            self.prune(directory)

    @staticmethod
    def find(db, owner, identifier, revision=None):
        row = db.execute(
            """SELECT u.*, r.revision FROM uploads u JOIN upload_revisions r USING(id)
            WHERE id=? AND owner=? AND touched>=?""",
            (identifier, owner, time.time() - TTL),
        ).fetchone()
        if not row:
            raise HTTPException(404, "upload_missing")
        if revision is not None and revision != row["revision"]:
            raise HTTPException(409, "upload_changed")
        return row

    @staticmethod
    def require_access(db, owner):
        if not db.execute(
            """SELECT 1 FROM clients WHERE id=? AND revoked IS NULL
            AND instr(grants, '"upload"')>0 AND instr(grants, '"files"')>0""",
            (owner,),
        ).fetchone():
            raise HTTPException(401, "pairing_required")

    def pending(self, owner):
        with self.access() as directory, self.db() as db:
            rows = db.execute(
                """SELECT u.id, r.revision, name, size, sha256, touched + ? AS expires
                FROM uploads u JOIN upload_revisions r USING(id)
                WHERE owner=? AND touched>=? ORDER BY touched DESC, u.id LIMIT ?""",
                (TTL, owner, time.time() - TTL, LIMIT),
            ).fetchall()
            items = []
            for row in rows:
                offset = None
                # One missing or unsafe fragment must not hide the rest of the queue.
                with contextlib.suppress(OSError, ValueError, HTTPException):
                    with part(directory, row["id"]) as (_, info):
                        if info.st_size <= row["size"]:
                            offset = info.st_size
                items.append(dict(row, offset=offset))
            self.require_access(db, owner)
            return items

    def recover_link(self, directory, identifier, offer):
        # POSIX publication can leave both names if interrupted after link().
        if os.name == "posix":
            pending = "." + identifier + ".part"
            with contextlib.suppress(FileNotFoundError):
                before = os.stat(pending, dir_fd=directory, follow_symlinks=False)
                after = os.stat(offer.name, dir_fd=directory, follow_symlinks=False)
                if (
                    stat.S_ISREG(before.st_mode)
                    and before.st_nlink == 2
                    and before.st_uid == os.geteuid()
                    and os.path.samestat(before, after)
                ):
                    self.remove(directory, identifier)

    def begin(self, owner, offer):
        identifier = hashlib.sha256((owner + "\0" + offer.model_dump_json()).encode()).hexdigest()
        with self.access() as directory:
            self.prune(directory)
            self.recover_link(directory, identifier, offer)
            try:
                exists = self.files.inspect(directory, offer.name, None)
            except FileNotFoundError:
                pass
            except (OSError, ValueError) as exc:
                raise HTTPException(409, "name_taken") from exc
            else:
                if exists and exists.size == offer.size and exists.sha256 == offer.sha256:
                    self.remove(directory, identifier)
                    return dict(id=identifier, offset=offer.size, complete=True)
                raise HTTPException(409, "name_taken")
            with self.db() as db:
                db.execute("BEGIN IMMEDIATE")
                self.require_access(db, owner)
                count, total = db.execute(
                    "SELECT count(*),coalesce(sum(size),0) FROM uploads WHERE id<>?",
                    (identifier,),
                ).fetchone()
                if count >= LIMIT or total + offer.size > MAX_PENDING:
                    raise HTTPException(429, "pending_limit")
                # A grant may have been withdrawn and restored since prune().
                if db.execute(
                    "SELECT 1 FROM uploads WHERE id=? AND touched=0", (identifier,)
                ).fetchone():
                    raise HTTPException(404, "upload_missing")
                db.execute(
                    """
                    INSERT INTO uploads VALUES (?,?,?,?,?,?)
                    ON CONFLICT(id) DO UPDATE SET touched=excluded.touched
                """,
                    (
                        identifier,
                        owner,
                        time.time(),
                        offer.name,
                        offer.size,
                        offer.sha256,
                    ),
                )
                revision = self.find(db, owner, identifier)["revision"]
            with part(directory, identifier, create=True) as (_, info):
                offset = info.st_size
            if offset > offer.size:
                self.remove(directory, identifier)
                raise HTTPException(409, "upload_corrupt")
            return dict(id=identifier, revision=revision, offset=offset, complete=False)

    def append(self, owner, identifier, offset, data, revision=None):
        with self.access() as directory:
            with self.db() as db:
                row = self.find(db, owner, identifier, revision)
            if not data or len(data) > MAX_PART or offset + len(data) > row["size"]:
                raise HTTPException(413, "invalid_chunk")
            if os.name == "nt":
                free = shutil.disk_usage(str(directory)).free
            else:
                available = os.fstatvfs(directory)
                free = available.f_bavail * available.f_frsize
            if free < len(data) + RESERVE:
                raise HTTPException(507, "storage_full")
            with part(directory, identifier) as (stream, info):
                if offset != info.st_size:
                    raise HTTPException(409, "offset_mismatch")
                stream.seek(offset)
                stream.write(data)
                stream.flush()
                os.fsync(stream.fileno())
            with self.db() as db:
                db.execute("BEGIN IMMEDIATE")
                self.find(db, owner, identifier, row["revision"])
                db.execute("UPDATE uploads SET touched=? WHERE id=?", (time.time(), identifier))
                revision = self.find(db, owner, identifier)["revision"]
            return dict(
                id=identifier,
                revision=revision,
                offset=offset + len(data),
                complete=False,
            )

    def finish(self, owner, identifier, revision=None):
        with self.access() as directory:
            with self.db() as db:
                row = self.find(db, owner, identifier, revision)
            with part(directory, identifier) as (stream, info):
                if info.st_size != row["size"]:
                    raise HTTPException(409, "upload_incomplete")
                checksum = hashlib.file_digest(stream, "sha256").hexdigest()
                if checksum != row["sha256"] or fingerprint(
                    os.fstat(stream.fileno())
                ) != fingerprint(info):
                    if os.name == "nt":
                        windows_files.discard(stream)
                        self.forget(identifier)
                    else:
                        self.remove(directory, identifier)
                    raise HTTPException(422, "upload_corrupt")
                # Serialize just publication with local revoke / grant edits. The
                # potentially long checksum above must never block revocation.
                with self.db() as db:
                    db.execute("BEGIN IMMEDIATE")
                    self.require_access(db, owner)
                    self.find(db, owner, identifier, row["revision"])
                    try:
                        if os.name == "nt":
                            windows_files.publish(stream, directory, row["name"])
                        else:
                            part_name = "." + identifier + ".part"
                            current = os.stat(part_name, dir_fd=directory, follow_symlinks=False)
                            if fingerprint(current) != fingerprint(info):
                                raise HTTPException(409, "upload_corrupt")
                            os.link(
                                part_name,
                                row["name"],
                                src_dir_fd=directory,
                                dst_dir_fd=directory,
                                follow_symlinks=False,
                            )
                            os.unlink(part_name, dir_fd=directory)
                    except FileExistsError as exc:
                        raise HTTPException(409, "name_taken") from exc
                    db.execute(
                        "DELETE FROM uploads WHERE id=? AND owner=?",
                        (identifier, owner),
                    )
            return dict(id=identifier, offset=row["size"], complete=True)

    def cancel(self, owner, identifier, revision=None):
        with self.access() as directory:
            with self.db() as db:
                self.find(db, owner, identifier, revision)
            self.remove(directory, identifier)


@router.get("/api/uploads")
def pending(request: Request, owner=Depends(writer)):
    return request.app.state.uploads.pending(owner)


@router.post("/api/uploads")
def begin(request: Request, offer: Offer, owner=Depends(writer)):
    return request.app.state.uploads.begin(owner, offer)


@router.post("/api/uploads/{identifier}/parts")
@router.post("/api/uploads/{identifier}/{revision}/parts")
def append(
    request: Request,
    identifier: str,
    offset: int = Query(ge=0, le=MAX_FILE),
    data: bytes = Body(media_type="application/octet-stream", min_length=1, max_length=MAX_PART),
    owner=Depends(writer),
    revision: str | None = None,
):
    return request.app.state.uploads.append(owner, identifier, offset, data, revision)


@router.post("/api/uploads/{identifier}/finish")
@router.post("/api/uploads/{identifier}/{revision}/finish")
def finish(
    request: Request,
    identifier: str,
    owner=Depends(writer),
    revision: str | None = None,
):
    return request.app.state.uploads.finish(owner, identifier, revision)


@router.delete("/api/uploads/{identifier}", status_code=204)
@router.delete("/api/uploads/{identifier}/{revision}", status_code=204)
def cancel(
    request: Request,
    identifier: str,
    owner=Depends(writer),
    revision: str | None = None,
):
    request.app.state.uploads.cancel(owner, identifier, revision)
