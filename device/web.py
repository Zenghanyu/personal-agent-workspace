"""A read-only view of specific HTTP apps on this node. Never a general URL fetcher."""

import asyncio
import hashlib
import os
import re
import socket
from dataclasses import dataclass
from pathlib import Path
from urllib.parse import unquote, urlsplit

import httpx
import psutil
from fastapi import APIRouter, Depends, HTTPException, Query, Request, Response

from .access import requires

router = APIRouter()
MAX_BYTES = 4 * 1024 * 1024
FORMATS = {
    "text/html",
    "text/plain",
    "text/css",
    "text/javascript",
    "application/javascript",
    "application/json",
    "application/manifest+json",
    "image/png",
    "image/jpeg",
    "image/avif",
    "image/webp",
    "image/gif",
    "image/svg+xml",
    "image/x-icon",
    "image/vnd.microsoft.icon",
    "font/woff",
    "font/woff2",
    "font/ttf",
    "font/otf",
    "application/wasm",
}
WEB_COMMANDS = {
    "vite",
    "vite.js",
    "next",
    "next-server",
    "nuxt",
    "nuxt.mjs",
    "uvicorn",
    "flask",
    "rails",
    "puma",
    "http.server",
    "http-server",
    "webpack-dev-server",
    "gunicorn",
    "streamlit",
    "astro",
    "astro.js",
    "react-scripts",
    "parcel",
    "hugo",
    "gatsby",
    "ng",
    "svelte-kit",
}


@dataclass(frozen=True)
class App:
    name: str
    port: int
    project: str | None
    pid: int | None = None
    started: float | None = None

    @property
    def identifier(self):
        return hashlib.sha256(
            repr((self.name, self.port, self.project, self.pid, self.started)).encode()
        ).hexdigest()[:32]

    def public(self):
        return dict(
            id=self.identifier,
            name=self.name,
            port=self.port,
            project=self.project,
            discovered=self.pid is not None,
        )


def framework(proc):
    words = proc.cmdline()[:8]
    for word in words:
        key = Path(word).name.lower().removesuffix(".exe")
        if key in WEB_COMMANDS:
            return key
    if "runserver" in words and any(Path(s).name == "manage.py" for s in words):
        return "Django"
    return None


def listeners(settings, proc):
    if proc.pid == os.getpid():
        return
    if hasattr(os, "getuid") and proc.uids().effective != os.getuid():
        return
    if os.name == "nt" and proc.username() != psutil.Process().username():
        return
    name = framework(proc)
    if not name:
        return
    cwd = Path(proc.cwd()).resolve(strict=True)
    projects = [
        (len(folder.parts), key)
        for key, folder in settings.projects.items()
        if key in settings.web_projects
        and folder.is_dir()
        and not folder.is_symlink()
        and cwd.is_relative_to(folder.resolve(strict=True))
    ]
    if not projects:
        return
    project = max(projects)[1]
    for sock in proc.net_connections(kind="tcp4"):
        if sock.status != psutil.CONN_LISTEN or sock.type != socket.SOCK_STREAM:
            continue
        host, port = sock.laddr
        if host not in ("127.0.0.1", "0.0.0.0") or port in (settings.port, 18789) or port < 1024:
            continue
        yield App(name, port, project, proc.pid, proc.create_time())


def apps(settings, proc=None):
    items = {}
    for name, origin in settings.previews.items():
        port = urlsplit(origin).port
        items[port] = App(name, port, name if name in settings.projects else None)
    if settings.web_projects:
        for process in [proc] if proc else psutil.process_iter():
            try:
                for entry in listeners(settings, process):
                    items.setdefault(entry.port, entry)
            except (OSError, RuntimeError, psutil.Error, ValueError, NotImplementedError):
                continue
            if len(items) >= 80:
                break
    return {item.identifier: item for item in items.values()}


def destination(app, resource):
    if (
        not resource.startswith("/")
        or resource.startswith("//")
        or "#" in resource
        or re.search(r"[\x00-\x20\x7f\\]|%(?![0-9a-fA-F]{2})", resource)
    ):
        raise HTTPException(400, "invalid_resource")
    raw = resource.partition("?")[0]
    try:
        decoded = unquote(raw, errors="strict")
    except ValueError as exc:
        raise HTTPException(400, "invalid_resource") from exc
    segments = decoded.split("/")
    if (
        re.search(r"[\x00-\x1f\x7f%\\?#]", decoded)
        or decoded.startswith("//")
        or any(
            (segment.startswith(".") and segment != ".vite")
            or segment.lower() in ("@fs", "__open-in-editor", "__open_in_editor")
            or segment.lower().endswith((".key", ".pem", ".p12", ".sqlite", ".env", ".mobileprovision"))
            for segment in segments
        )
    ):
        raise HTTPException(400, "invalid_resource")
    address = httpx.URL(f"http://127.0.0.1:{app.port}" + resource)
    if address.host != "127.0.0.1" or address.port != app.port or address.scheme != "http":
        raise HTTPException(400, "invalid_resource")
    return address


class Preview:
    def __init__(self, settings):
        self.settings = settings
        self.listed = {}
        self.slots = asyncio.Semaphore(8)

    async def list(self):
        self.listed = await asyncio.to_thread(apps, self.settings)
        return [item.public() for item in self.listed.values()]

    def lookup(self, identifier):
        item = self.listed.get(identifier)
        if item and item.pid:
            try:
                proc = psutil.Process(item.pid)
                if item not in listeners(self.settings, proc):
                    return None
            except (OSError, RuntimeError, psutil.Error, ValueError, NotImplementedError):
                return None
        return item

    async def load(self, identifier, resource):
        async with self.slots:
            item = await asyncio.to_thread(self.lookup, identifier)
            if not item:
                raise HTTPException(404, "web_unavailable")
            url = destination(item, resource)
            try:
                async with (
                    asyncio.timeout(12),
                    httpx.AsyncClient(
                        trust_env=False,
                        follow_redirects=False,
                        timeout=8,
                        headers={"Accept-Encoding": "identity", "User-Agent": "WorkspacePreview/1"},
                    ) as client,
                ):
                    async with client.stream("GET", url) as reply:
                        if not 200 <= reply.status_code < 300:
                            raise HTTPException(404 if reply.status_code == 404 else 502, "web_response")
                        mime = reply.headers.get("content-type", "").split(";", 1)[0].lower().strip()
                        if (
                            mime not in FORMATS
                            or reply.headers.get("content-encoding", "identity").lower() != "identity"
                        ):
                            raise HTTPException(415, "web_type")
                        if "attachment" in reply.headers.get("content-disposition", "").lower():
                            raise HTTPException(415, "web_type")
                        data = bytearray()
                        async for chunk in reply.aiter_raw(65536):
                            if len(data) + len(chunk) > MAX_BYTES:
                                raise HTTPException(413, "web_size")
                            data.extend(chunk)
                        return bytes(data), mime
            except (httpx.HTTPError, TimeoutError, OSError) as exc:
                raise HTTPException(502, "web_unavailable") from exc


@router.get("/api/previews")
async def previews(request: Request, client=Depends(requires("preview"))):
    return await request.app.state.preview.list()


@router.get("/api/previews/{identifier}/resource")
async def resource(
    request: Request,
    identifier: str,
    path: str = Query("/", max_length=4096),
    client=Depends(requires("preview")),
):
    data, mime = await request.app.state.preview.load(identifier, path)
    current = request.app.state.store.authenticate(request.headers.get("authorization"))
    if not current or "preview" not in current["grants"]:
        raise HTTPException(403, "permission_denied")
    return Response(
        data,
        media_type=mime,
        headers={
            "Content-Security-Policy": "default-src 'none'; frame-ancestors 'none'; sandbox",
            "Referrer-Policy": "no-referrer",
        },
    )
