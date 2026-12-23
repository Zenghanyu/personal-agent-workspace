"""Private API for paired iOS clients."""

import asyncio
import contextlib
import platform
import time
from contextlib import asynccontextmanager
from pathlib import Path

import psutil
from fastapi import Depends, FastAPI, HTTPException, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from .access import authenticated
from .assistant import router as assistant_router
from .bark import router as bark_router
from .cache import Copies, writable
from .cache import router as cache_router
from .config import Settings
from .deliveries import Deliveries
from .deliveries import router as delivery_router
from .forwarding import Forwarding
from .forwarding import router as forwarding_router
from .identity import Store
from .monitor import Monitor
from .monitor import router as monitor_router
from .plan_worker import PlanWorker
from .plan_worker import router as hold_router
from .plans import Board
from .plans import router as plan_router
from .push import PushRelay
from .push import router as push_router
from .reviews import router as review_router
from .screen import router as screen_router
from .session_replies import router as replies_router
from .sessions import Catalog
from .sessions import router as sessions_router
from .skydive import Desktop
from .skydive import router as desktop_router
from .tasks import Engine
from .tasks import router as task_router
from .terminal import Terminals
from .terminal import router as terminal_router
from .uploads import Uploads
from .uploads import router as upload_router
from .web import Preview
from .web import router as web_router


class PairRequest(BaseModel):
    code: str = Field(min_length=40, max_length=64)
    name: str = Field(min_length=1, max_length=64)


def create_app(home: Path, settings: Settings):
    @asynccontextmanager
    async def lifespan(app):
        await app.state.engine.start()
        app.state.forwarding.closed.clear()
        app.state.forwarding.wake = asyncio.Event()
        recovery = asyncio.create_task(app.state.forwarding.recover())
        cleanup = asyncio.create_task(app.state.terminals.watch_revocations())
        delivery = asyncio.create_task(app.state.push.run())
        expiry = asyncio.create_task(app.state.copies.run())
        coordination = asyncio.create_task(app.state.plan_worker.run())
        try:
            yield
        finally:
            recovery.cancel()
            cleanup.cancel()
            delivery.cancel()
            expiry.cancel()
            coordination.cancel()
            await asyncio.gather(cleanup, delivery, expiry, coordination, recovery, return_exceptions=True)
            await app.state.terminals.shutdown()
            await app.state.forwarding.close()
            await app.state.engine.stop()

    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None, lifespan=lifespan)
    store = Store(home)
    app.state.store = store
    app.state.settings = settings
    app.state.catalog = Catalog(settings)
    app.state.engine = Engine(store, settings, app.state.catalog)
    app.state.board = Board(store, settings)
    app.state.plan_worker = PlanWorker(store, settings, app.state.engine, app.state.board)
    app.state.reviews = app.state.engine.reviews
    app.state.push = PushRelay(store, settings, app.state.reviews)
    app.state.terminals = Terminals(store, settings)
    app.state.deliveries = Deliveries(settings.directory)
    app.state.copies = Copies(store, settings)
    app.state.forwarding = Forwarding(store, settings, app.state.deliveries, app.state.engine.outputs)
    app.state.uploads = Uploads(store, app.state.deliveries)
    app.state.viewing = asyncio.Lock()
    app.state.view_lease = None
    app.state.desktop = Desktop(store, settings)
    app.include_router(desktop_router)
    app.state.preview = Preview(settings)
    app.state.monitor = Monitor(home, settings.monitor)
    app.include_router(monitor_router)
    app.include_router(assistant_router)
    app.include_router(plan_router)
    app.include_router(hold_router)
    app.include_router(web_router)
    app.include_router(screen_router)
    app.include_router(review_router)
    app.include_router(push_router)
    app.include_router(bark_router)
    app.include_router(cache_router)
    app.include_router(forwarding_router)
    app.include_router(upload_router)
    app.include_router(delivery_router)
    app.include_router(terminal_router)
    app.include_router(sessions_router)
    app.include_router(replies_router)
    app.include_router(task_router)

    @app.middleware("http")
    async def protect(request: Request, call_next):
        if request.headers.get("origin"):
            return JSONResponse({"detail": "native_access_only"}, 403)
        if request.method in {"POST", "PATCH"}:
            length = request.headers.get("content-length", "")
            if not length.isdecimal() or len(length) > 8 or int(length) > 256 * 1024:
                return JSONResponse({"detail": "invalid_body_length"}, 413)
        response = await call_next(request)
        response.headers["Cache-Control"] = "no-store"
        response.headers["X-Content-Type-Options"] = "nosniff"
        return response

    @app.exception_handler(RequestValidationError)
    async def invalid_request(request, exc):
        # Pydantic's default response echoes values, including pairing codes.
        return JSONResponse({"detail": "invalid_request"}, 422)

    @app.post("/api/pair")
    def pair(body: PairRequest):
        registration = store.enroll(body.code, body.name)
        if not registration:
            raise HTTPException(401, "invite_invalid")
        return dict(device=settings.id, **registration)

    @app.delete("/api/pair", status_code=204)
    async def forget(client=Depends(authenticated)):
        store.revoke(client["id"])
        await app.state.engine.revoke(client["id"])
        await app.state.terminals.revoke(client["id"])
        if "upload" in client["grants"]:
            with contextlib.suppress(HTTPException):
                await asyncio.to_thread(app.state.uploads.revoked)
        with contextlib.suppress(HTTPException):
            await asyncio.to_thread(app.state.copies.prune)
        return Response(status_code=204)

    @app.get("/api/status")
    def status(client=Depends(authenticated)):
        # The Windows implementation passes this directly to the native string API.
        disk = psutil.disk_usage(str(home))
        grants = set(client["grants"])
        projects = set()
        if grants.intersection({"sessions", "terminal", "review"}):
            projects.update(settings.projects)
        elif "preview" in grants:
            projects.update(settings.web_projects)
            projects.update(settings.projects.keys() & settings.previews.keys())
        return dict(
            id=settings.id,
            name=settings.name,
            role=settings.role,
            platform=platform.system(),
            version=1,
            grants=client["grants"],
            timestamp=time.time(),
            cpu=psutil.cpu_percent(),
            memory=psutil.virtual_memory().percent,
            disk=disk.percent,
            freeBytes=disk.free,
            uptime=time.time() - psutil.boot_time(),
            projects=sorted(projects),
            assistantSettings="chat" in client["grants"],
            planHost=app.state.board.enabled and "chat" in client["grants"],
            planScheduling=True,
            planTriggers=True,
            planSessionVersionCheck={"sessions", "resume"}.issubset(grants),
            planTargets=app.state.plan_worker.hosts(client),
            sessionVersionCheck={"sessions", "resume"}.issubset(grants),
            taskFiles={"files", "sessions", "resume"}.issubset(client["grants"]),
            cacheReceiver=writable(settings, client["grants"]),
            transferRecovery="files" in client["grants"],
            pendingUploads={"upload", "files"}.issubset(grants),
            peerSetup=getattr(app.state, "peer_setup", None) is not None and (
                "files" in grants or {"sessions", "resume"}.issubset(grants)
            ),
            cacheTargets=sorted(app.state.forwarding.peers.all()) if "files" in client["grants"] else [],
            **app.state.push.status(client),
        )

    return app
