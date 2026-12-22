"""Read-only, content-checked transfers from the operator's private delivery directory."""

import hashlib
import os
import stat
import threading
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path

from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response

from . import windows_files
from .access import requires

router = APIRouter()
read = requires("files")
CHUNK = 1024 * 1024


def filename(name: str) -> bool:
    # Portable basenames. Hidden names and internal transfer fragments are never listed.
    if os.name == "nt":
        return windows_files.safe_component(name)
    return (
        bool(name.strip())
        and not name.startswith(".")
        and len(os.fsencode(name)) <= 240
        and not any(c in "/\\:" or not c.isprintable() for c in name)
    )


def fingerprint(info):
    return (info.st_dev, info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)


@contextmanager
def root_fd(root: Path, *, parent=None):
    if os.name == "nt":
        with windows_files.directory(root, parent) as folder:
            yield folder
        return
    fd = os.open(root, os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW, dir_fd=parent)
    try:
        info = os.fstat(fd)
        if info.st_mode & 0o077 or info.st_uid != os.geteuid():
            raise PermissionError("Expected a private delivery folder")
        yield fd
    finally:
        os.close(fd)


@contextmanager
def entry(fd, name):
    if not filename(name):
        raise ValueError("invalid_filename")
    if os.name == "nt":
        with windows_files.open_file(fd, name) as opened:
            yield opened
        return
    handle = os.open(name, os.O_RDONLY | os.O_NONBLOCK | os.O_NOFOLLOW, dir_fd=fd)
    try:
        info = os.fstat(handle)
        if not stat.S_ISREG(info.st_mode) or info.st_nlink != 1 or info.st_uid != os.geteuid():
            raise ValueError("not_regular")
        with os.fdopen(handle, "rb", closefd=False) as stream:
            yield stream, info
    finally:
        os.close(handle)


@dataclass(frozen=True)
class Delivery:
    name: str
    sha256: str
    modified: float
    size: int
    version: tuple

    @property
    def id(self):
        return hashlib.sha256(self.name.encode() + b"\0" + self.sha256.encode()).hexdigest()

    def public(self):
        return dict(
            id=self.id, name=self.name, sha256=self.sha256, size=self.size, modified=self.modified
        )


class Deliveries:
    def __init__(self, root):
        self.root = root
        self.lock = threading.Lock()
        self.items = {}

    @staticmethod
    def inspect(fd, name, cached, *, max_bytes=None):
        with entry(fd, name) as (stream, info):
            if max_bytes is not None and info.st_size > max_bytes:
                raise ValueError("size_limit")
            key = fingerprint(info)
            if cached and cached.version == key:
                return cached
            checksum = hashlib.file_digest(stream, "sha256").hexdigest()
            if key != fingerprint(os.fstat(stream.fileno())):
                return None
            return Delivery(name, checksum, info.st_mtime, info.st_size, key)

    def refresh(self):
        with self.lock, root_fd(self.root) as directory:
            previous = {item.name: item for item in self.items.values()}
            fresh = {}
            for name in os.listdir(directory):
                if not filename(name):
                    continue
                try:
                    item = self.inspect(directory, name, previous.get(name))
                except (OSError, ValueError):
                    continue
                if item:
                    fresh[item.id] = item
            self.items = fresh
            return sorted(fresh.values(), key=lambda row: (-row.modified, row.name))

    def download(self, identifier, offset, length):
        # Only IDs in the server's own index can become openat arguments.
        item = self.items.get(identifier)
        if item is None:
            raise HTTPException(404, "file_missing")
        try:
            with root_fd(self.root) as directory:
                return self.read_chunk(directory, item, offset, length)
        except OSError as exc:
            raise HTTPException(409, "file_changed") from exc

    @staticmethod
    def read_chunk(directory, item, offset, length):
        if offset > item.size or (offset == item.size and item.size > 0):
            raise HTTPException(416, "range_invalid")
        try:
            with entry(directory, item.name) as (stream, info):
                if fingerprint(info) != item.version:
                    raise HTTPException(409, "file_changed")
                stream.seek(offset)
                data = stream.read(length)
                if fingerprint(os.fstat(stream.fileno())) != item.version:
                    raise HTTPException(409, "file_changed")
        except (OSError, ValueError) as exc:
            raise HTTPException(409, "file_changed") from exc
        if len(data) != min(length, item.size - offset):
            raise HTTPException(409, "file_changed")
        return item, data


@router.get("/api/files")
def index(request: Request, client=Depends(read)):
    try:
        state = request.app.state
        sources = [item.public() for item in state.deliveries.refresh()]
        sources.extend(state.engine.outputs.list_for(client))
        try:
            sources.extend(state.copies.listing(client["id"], complete=True))
        except HTTPException as exc:
            # A moved or unsafe cache directory must not disable ordinary deliveries.
            if exc.detail != "cache_unavailable":
                raise
        return sorted(sources, key=lambda item: (-item.get("published", item["modified"]), item["name"]))
    except OSError as exc:
        raise HTTPException(503, "delivery_directory_unavailable") from exc


@router.get("/api/files/{identifier}")
def fetch(
    request: Request,
    identifier: str,
    offset: int = Query(default=0, ge=0),
    length: int = Query(default=CHUNK, ge=1, le=CHUNK),
    client=Depends(read),
):
    state = request.app.state
    if identifier in state.deliveries.items:
        item, data = state.deliveries.download(identifier, offset, length)
    else:
        try:
            item, data = state.engine.outputs.download(client, identifier, offset, length)
        except HTTPException as exc:
            if exc.status_code != 404:
                raise
            item, data = state.copies.download(client["id"], identifier, offset, length)
    return Response(
        data,
        headers={
            "X-Content-SHA256": item.sha256,
            "X-File-Offset": str(offset),
            "X-File-Size": str(item.size),
        },
        media_type="application/octet-stream",
    )
