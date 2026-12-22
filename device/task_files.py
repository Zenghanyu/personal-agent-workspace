"""Job-scoped output slots. Nothing in a model reply is interpreted as a path."""

import hashlib
import json
import os
import re
import secrets
from contextlib import contextmanager
from dataclasses import dataclass
from itertools import islice

from fastapi import HTTPException

from .deliveries import Deliveries, Delivery, entry, fingerprint, root_fd

GRANTS = frozenset({"files", "sessions", "resume"})
MAX_FILES = 32
MAX_BYTES = 1024**3
MAX_ENTRIES = 256


@dataclass(frozen=True)
class Slot:
    folder: str
    version: tuple


def identity(fd):
    info = fd.stat(follow_symlinks=False) if os.name == "nt" else os.fstat(fd)
    return info.st_dev, info.st_ino


class TaskFiles:
    def __init__(self, store, settings):
        self.db = store.db
        self.settings = settings
        self.root = settings.directory.absolute()
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS task_files (
                    owner TEXT NOT NULL, id TEXT NOT NULL, item TEXT NOT NULL,
                    folder TEXT NOT NULL, folder_version TEXT NOT NULL,
                    scope TEXT NOT NULL, tool TEXT NOT NULL,
                    name TEXT NOT NULL, sha256 TEXT NOT NULL, modified REAL NOT NULL, version TEXT NOT NULL,
                    PRIMARY KEY(owner,id), UNIQUE(owner,item,name)
                );
                CREATE INDEX IF NOT EXISTS task_files_by_job ON task_files(owner,item);
            """)

    def scope(self, project):
        source = self.settings.projects.get(project)
        if source is None:
            return None
        return hashlib.sha256(os.fsencode(source.absolute())).hexdigest()

    @staticmethod
    def allowed(db, owner):
        row = db.execute(
            "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (owner,)
        ).fetchone()
        return bool(row and GRANTS.issubset(json.loads(row["grants"])))

    def allocate(self, job):
        with self.db() as db:
            if not self.allowed(db, job["owner"]) or not self.scope(job["project"]):
                return None
        folder = ".paw-job-" + secrets.token_hex(16)
        with root_fd(self.root) as parent:
            if os.name == "nt":
                (parent / folder).mkdir(mode=0o700)
            else:
                os.mkdir(folder, mode=0o700, dir_fd=parent)
            with root_fd(folder, parent=parent) as fd:
                return Slot(folder, identity(fd))

    @contextmanager
    def directory(self, slot):
        if not re.fullmatch(r"\.paw-job-[a-f0-9]{32}", slot.folder):
            raise ValueError("invalid_slot")
        with root_fd(self.root) as parent, root_fd(slot.folder, parent=parent) as fd:
            if identity(fd) != slot.version:
                raise ValueError("changed_slot")
            yield fd

    def discard_empty(self, slot):
        if not slot:
            return
        try:
            if os.name == "nt":
                from .windows_files import discard_empty

                with root_fd(self.root) as parent:
                    discard_empty(parent, slot.folder, slot.version)
                return
            with root_fd(self.root) as parent, root_fd(slot.folder, parent=parent) as fd:
                if identity(fd) == slot.version:
                    os.rmdir(slot.folder, dir_fd=parent)
        except OSError:
            # Never delete a file, even when a task fails or the user cancels it.
            pass

    def inspect(self, slot):
        files, remaining, partial = [], MAX_BYTES, False
        with self.directory(slot) as fd, os.scandir(fd) as names:
            for i, source in enumerate(islice(names, MAX_ENTRIES + 1)):
                if len(files) >= MAX_FILES or i >= MAX_ENTRIES:
                    partial = True
                    break
                if source.name.startswith("."):
                    continue
                try:
                    item = Deliveries.inspect(fd, source.name, None, max_bytes=remaining)
                except (OSError, ValueError):
                    item = None
                if item is None:
                    partial = True
                    continue
                remaining -= item.size
                files.append(item)
        return files, partial

    def finish(self, job, tool, slot):
        owner, item = job["owner"], job["id"]
        status, files = "unavailable", []
        if slot:
            try:
                files, partial = self.inspect(slot)
                status = "partial" if partial else ("ready" if files else "empty")
            except (ValueError, OSError):
                pass
        with self.db() as db:
            # Publish metadata in one transaction. A reader also checks the completed
            # job state, even if the hashing thread ran beyond cancellation.
            db.execute("BEGIN IMMEDIATE")
            if not db.execute(
                "SELECT 1 FROM jobs WHERE owner=? AND id=? AND state='running' AND action='resume'",
                (owner, item),
            ).fetchone():
                return
            if not self.allowed(db, owner):
                status, files = "unavailable", []
            for file in files:
                db.execute(
                    """INSERT INTO task_files(owner,id,item,folder,folder_version,scope,tool,
                       name,sha256,modified,version) VALUES(?,?,?,?,?,?,?,?,?,?,?)""",
                    (
                        owner,
                        secrets.token_hex(32),
                        item,
                        slot.folder,
                        json.dumps(slot.version),
                        self.scope(job["project"]),
                        tool,
                        file.name,
                        file.sha256,
                        file.modified,
                        json.dumps(file.version),
                    ),
                )
            db.execute("UPDATE job_outputs SET state=? WHERE owner=? AND item=?", (status, owner, item))

    def rows(self, client, identifier=None):
        if not GRANTS.issubset(client["grants"]):
            return []
        query = """SELECT f.*,j.project,j.updated AS published FROM task_files f
                   JOIN jobs j ON f.owner=j.owner AND f.item=j.id
                   WHERE f.owner=? AND j.state='completed' AND j.action='resume'"""
        params = [client["id"]]
        if identifier is not None:
            query += " AND f.id=?"
            params.append(identifier)
        with self.db() as db:
            return [
                row for row in db.execute(query, params) if row["scope"] == self.scope(row["project"])
            ]

    @staticmethod
    def unpack(row):
        slot = Slot(row["folder"], tuple(json.loads(row["folder_version"])))
        version = tuple(json.loads(row["version"]))
        return slot, Delivery(row["name"], row["sha256"], row["modified"], version[2], version)

    def list_for(self, client):
        items = []
        for row in self.rows(client):
            try:
                slot, file = self.unpack(row)
                with self.directory(slot) as fd, entry(fd, file.name) as (_, info):
                    if file.version == fingerprint(info):
                        items.append(
                            {
                                **file.public(),
                                "id": row["id"],
                                "job": row["item"],
                                "project": row["project"],
                                "tool": row["tool"],
                                "published": row["published"],
                            }
                        )
            except (ValueError, OSError):
                continue
        return items

    def download(self, client, identifier, offset, length):
        rows = self.rows(client, identifier)
        if not rows:
            raise HTTPException(404, "file_missing")
        try:
            slot, file = self.unpack(rows[0])
            with self.directory(slot) as fd:
                return Deliveries.read_chunk(fd, file, offset, length)
        except (ValueError, OSError) as exc:
            raise HTTPException(409, "file_changed") from exc
