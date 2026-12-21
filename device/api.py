"""Private API for paired iOS clients."""

import platform
import time
from pathlib import Path

import psutil
from fastapi import Depends, FastAPI, HTTPException, Request, Response
from fastapi.exceptions import RequestValidationError
from fastapi.responses import JSONResponse
from pydantic import BaseModel, Field

from .config import Settings
from .identity import Store


class PairRequest(BaseModel):
    code: str = Field(min_length=40, max_length=64)
    name: str = Field(min_length=1, max_length=64)


def authenticated(request: Request):
    client = request.app.state.store.authenticate(request.headers.get("authorization"))
    if not client:
        raise HTTPException(401, "pairing_required")
    return client


def requires(grant):
    def check(client=Depends(authenticated)):
        if grant not in client["grants"]:
            raise HTTPException(403, "permission_denied")
        return client

    return check


def create_app(home: Path, settings: Settings):
    app = FastAPI(docs_url=None, redoc_url=None, openapi_url=None)
    store = Store(home)
    app.state.store = store
    app.state.settings = settings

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
    def forget(client=Depends(authenticated)):
        store.revoke(client["id"])
        return Response(status_code=204)

    @app.get("/api/status")
    def status(client=Depends(authenticated)):
        disk = psutil.disk_usage(home)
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
            projects=sorted(settings.projects),
        )

    return app
