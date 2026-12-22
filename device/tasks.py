"""Client-owned task queue and event timeline. One worker process per node."""

import asyncio
import logging
import sqlite3
from typing import Annotated, Literal
from uuid import UUID

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from pydantic import BaseModel, ConfigDict, Field, StrictBool, field_validator

from . import execution
from .access import authenticated, capabilities
from .assistant import Profiles
from .jobs import ACTIVE, Jobs, public
from .reviews import Reviews
from .task_files import GRANTS as OUTPUT_GRANTS
from .task_files import TaskFiles

router = APIRouter()
log = logging.getLogger(__name__)


class Submission(BaseModel):
    model_config = ConfigDict(extra="forbid")
    id: UUID
    thread: UUID
    prompt: str = Field(min_length=1, max_length=16000)
    ref: str | None = Field(None, pattern=r"^[a-f0-9]{32}$")
    project: str | None = Field(None, min_length=1, max_length=255)
    mode: Literal["autonomous", "assisted", "custom"] = "autonomous"
    automatic: list[Literal["chat", "resume"]] = Field(default_factory=list, max_length=2)
    intent: Literal["auto", "chat"] = "auto"
    collect: StrictBool = False
    omitMemory: StrictBool = False

    @field_validator("prompt")
    @classmethod
    def valid_text(cls, value):
        if not value.strip() or "\0" in value:
            raise ValueError("empty_prompt")
        return value.strip()


class DirectSubmission(Submission):
    # Scheduled steps can intentionally wait for a session to change. Keep their
    # wire format and stored digests independent from an immediate handoff.
    sessionUpdated: float | None = Field(None, ge=0, strict=True, allow_inf_nan=False)


class Candidate(BaseModel):
    ref: str = Field(pattern=r"^[a-f0-9]{32}$")
    tool: Literal["Codex App", "Codex CLI", "Claude Code", "OMP", "DeepSeek Harness"]
    state: Literal["busy", "unknown", "idle"]
    project: str = Field(max_length=255)
    updated: float = Field(ge=0, allow_inf_nan=False)
    resumable: bool
    canWaitForIdle: StrictBool = False


class Routing(BaseModel):
    prompt: str = Field(min_length=1, max_length=16000)
    sessions: list[Candidate] = Field(max_length=400)


@router.post("/api/route")
async def route(body: Routing, client=Depends(authenticated)):
    # A suggestion only. The chosen node rescans and checks grants on submission.
    if not {"chat", "sessions"}.intersection(client["grants"]):
        raise HTTPException(403, "not_granted")
    try:
        return await execution.ruby(
            "planner.rb", {**body.model_dump(), "grants": ["chat", "resume"], "preview": True}
        )
    except (execution.ExecutionError, ValueError, TimeoutError) as exc:
        raise HTTPException(503, "planner_unavailable") from exc


class Engine:
    def __init__(self, store, settings, catalog):
        self.profiles = Profiles(store, settings)
        self.jobs = Jobs(store, self.profiles)
        self.outputs = TaskFiles(store, settings)
        self.reviews = Reviews(store, settings)
        self.settings = settings
        self.catalog = catalog
        self.workers = {}
        self.slots = asyncio.Semaphore(4)
        self.closing = False
        self.observer = None
        self.assignment_allowed = None
        self.confirm_queued = None

    async def start(self):
        self.closing = False
        self.observer = asyncio.create_task(self.check_revocations())
        for job in self.jobs.pending():
            owner, identifier = job["owner"], job["id"]
            if job["state"] == "running":
                # A remote operation could have succeeded despite losing its response.
                self.jobs.move(
                    owner, identifier, ("running",), "interrupted", error="check_before_retry"
                )
            elif job["state"] == "queued":
                self.schedule(owner, identifier)

    async def stop(self):
        self.closing = True
        if self.observer:
            self.observer.cancel()
            await asyncio.gather(self.observer, return_exceptions=True)
        workers = list(self.workers.values())
        for worker in workers:
            worker.cancel()
        await asyncio.gather(*workers, return_exceptions=True)

    async def check_revocations(self):
        # The operator can revoke a pairing from a separate process via the CLI.
        while True:
            await asyncio.sleep(2)
            await asyncio.to_thread(self.reviews.cleanup)
            for job in self.jobs.pending():
                owner, identifier = job["owner"], job["id"]
                if not self.jobs.allowed(owner, job["action"]):
                    await self.cancel(owner, identifier)

    def schedule(self, owner, identifier):
        key = (owner, identifier)
        if self.closing or key in self.workers:
            return
        worker = asyncio.create_task(self.run(owner, identifier))
        self.workers[key] = worker
        worker.add_done_callback(lambda _: self.workers.pop(key, None))

    async def submit(self, client, request, *, reservation=None):
        body = request.model_dump(mode="json")
        revision = body.get("sessionUpdated")
        if revision is None:
            body.pop("sessionUpdated", None)
        if not request.omitMemory:
            del body["omitMemory"]
        if not request.collect:
            # Replays from earlier app versions retain their original fingerprint.
            del body["collect"]
        owner = client["id"]
        existing = self.jobs.existing(owner, body, client=client)
        if existing:
            return existing
        if request.project and request.project not in self.settings.projects:
            raise HTTPException(403, "project_not_granted")
        if request.intent == "chat" and request.ref:
            raise HTTPException(422, "invalid_intent")
        if revision is not None:
            if not request.ref or not request.project:
                raise HTTPException(422, "invalid_intent")
            if not {"sessions", "resume"}.issubset(client["grants"]):
                raise HTTPException(403, "not_granted")
        if request.collect and not OUTPUT_GRANTS.issubset(client["grants"]):
            raise HTTPException(403, "file_permission_required")
        snapshot = []
        if request.intent == "auto":
            snapshot = await self.catalog.snapshot(client["grants"], force=revision is not None)
        if revision is not None and not any(
            s["ref"] == request.ref and s["project"] == request.project and s["updated"] == revision
            for s in snapshot
        ):
            raise HTTPException(409, "session_changed")
        try:
            plan = await execution.ruby(
                "planner.rb", {**body, "grants": client["grants"], "sessions": snapshot}
            )
        except (execution.ExecutionError, ValueError, TimeoutError) as exc:
            raise HTTPException(503, "planner_unavailable") from exc
        if plan["action"] == "blocked":
            raise HTTPException(403 if plan["reason"] == "not_granted" else 409, plan["reason"])
        action = plan["action"]
        if revision is not None and (action != "resume" or plan.get("ref") != request.ref):
            raise HTTPException(409, "session_changed")
        if request.collect and action != "resume":
            raise HTTPException(422, "requires_session")
        if action not in ("chat", "resume") or action not in client["grants"]:
            raise HTTPException(403, "not_granted")
        session = None
        if action == "resume":
            session = self.catalog.entries.get(plan.get("ref"))
            if not session or "sessions" not in client["grants"]:
                raise HTTPException(409, "session_missing")
            if request.project and session.project != request.project:
                raise HTTPException(409, "session_changed")
            planned = next((s for s in snapshot if s["ref"] == session.ref), None)
            if not planned or session.updated != planned["updated"]:
                raise HTTPException(409, "session_changed")
        job = self.jobs.insert(owner, body, plan, session, reservation=reservation, client=client)
        if job["state"] == "queued":
            self.schedule(owner, job["id"])
        return job

    async def cancel(self, owner, identifier):
        job = self.jobs.get(owner, identifier)
        if job["state"] not in ACTIVE:
            return job
        worker = self.workers.get((owner, identifier))
        if worker:
            worker.cancel()
            await asyncio.gather(worker, return_exceptions=True)
        self.jobs.move(owner, identifier, ACTIVE, "cancelled")
        return self.jobs.get(owner, identifier)

    async def revoke(self, owner):
        for job in self.jobs.pending(owner):
            await self.cancel(owner, job["id"])

    async def execute(self, job):
        owner, action = job["owner"], job["action"]
        if self.assignment_allowed and not self.assignment_allowed(job):
            raise execution.ExecutionError("not_granted")
        if action not in capabilities(self.settings) or not self.jobs.allowed(owner, action):
            raise execution.ExecutionError("not_granted")
        # Store the first visible fragment immediately. If the agent then pauses
        # for a tool or user decision, flush the latest text even without another token.
        loop = asyncio.get_running_loop()
        due = 0.0
        timer = None
        latest = ""

        def flush():
            nonlocal timer, due
            timer = None
            due = loop.time() + 0.7
            try:
                self.jobs.progress(owner, job["id"], latest)
            except sqlite3.Error:
                log.warning("Could not save an intermediate reply")

        def progress(text):
            nonlocal latest, timer
            if not isinstance(text, str) or not text or latest == text[-8192:]:
                return
            latest = text[-8192:]
            if timer is None:
                if loop.time() >= due:
                    flush()
                else:
                    timer = loop.call_at(due, flush)

        try:
            return await self.perform(job, progress)
        finally:
            if timer is not None:
                timer.cancel()

    async def perform(self, job, progress):
        owner, action = job["owner"], job["action"]

        def activity(kind, detail=None):
            self.jobs.step(owner, job["id"], kind, detail)

        if action == "chat":
            context = self.profiles.context(owner, job["id"])
            answer = await execution.chat(
                self.settings, owner, job["thread"], job["prompt"], progress, activity, context
            )
            try:
                self.profiles.record(owner, job["id"], context)
            except sqlite3.Error:
                log.warning("Usage unavailable for a completed chat")
            return answer
        ref = job["ref"]
        current = (await self.catalog.refresh(force=True)).get(ref)
        if not current or current.updated != job["snapshot"] or current.project != job["project"]:
            raise execution.ExecutionError("session_changed")
        if not current.public(True, ref in self.catalog.active)["resumable"]:
            raise execution.ExecutionError("session_busy")
        self.catalog.active.add(ref)
        slot = None
        try:

            async def ask(prompt, timeout=300):
                activity(prompt.kind)
                return await self.reviews.ask(
                    owner,
                    current.project,
                    current.tool,
                    prompt,
                    ref=current.ref,
                    job=job["id"],
                    timeout=timeout,
                )

            if job.get("output") == "requested":
                try:
                    slot = self.outputs.allocate(job)
                except OSError:
                    pass
            result = await execution.resume(
                current,
                job["prompt"],
                ask=ask,
                progress=progress,
                activity=activity,
                delivery=self.outputs.root / slot.folder if slot else None,
            )
            if job.get("output") == "requested":
                await asyncio.to_thread(self.outputs.finish, job, current.tool, slot)
            return result
        finally:
            self.outputs.discard_empty(slot)
            self.catalog.active.discard(ref)
            self.catalog.scanned = 0

    async def run(self, owner, identifier):
        key = (owner, identifier)
        async with self.slots:
            # Acquire a slot before checking a delayed release. A lost reply leaves
            # the task queued, so restart recovery never mistakes it for an execution.
            if self.confirm_queued and not await self.confirm_queued(*key):
                return
            if not self.jobs.move(*key, ("queued",), "running"):
                return
            try:
                job = self.jobs.get(*key)
                result, tokens = await self.execute(job)
                self.jobs.move(*key, ("running",), "completed", result=result, tokens=tokens)
            except asyncio.CancelledError:
                state = "interrupted" if self.closing else "cancelled"
                self.jobs.move(*key, ("running",), state, error="check_before_retry")
                raise
            except (execution.ExecutionError, TimeoutError) as exc:
                code = "timeout" if isinstance(exc, TimeoutError) else str(exc)
                self.jobs.move(*key, ("running",), "failed", error=code)
            except Exception as exc:
                log.warning("Task failed with %s", type(exc).__name__)
                self.jobs.move(*key, ("running",), "failed", error="execution_failed")


def engine(request: Request) -> Engine:
    return request.app.state.engine


@router.post("/api/tasks")
async def submit(body: DirectSubmission, runner=Depends(engine), client=Depends(authenticated)):
    return public(runner.jobs.check_access(client, await runner.submit(client, body)))


@router.get("/api/tasks")
def history(
    thread: UUID | None = None,
    before: float = 1e15,
    limit: int = Query(40, ge=1, le=100),
    runner=Depends(engine),
    client=Depends(authenticated),
):
    return runner.jobs.history(client, str(thread) if thread else None, before, limit)


@router.get("/api/tasks/{identifier}")
def task(identifier: UUID, runner=Depends(engine), client=Depends(authenticated)):
    return public(runner.jobs.for_client(client, str(identifier)))


@router.post("/api/tasks/{identifier}/approve")
async def approve(identifier: UUID, runner=Depends(engine), client=Depends(authenticated)):
    owner, item = client["id"], str(identifier)
    runner.jobs.for_client(client, item)
    if runner.jobs.move(owner, item, ("waiting",), "queued"):
        runner.schedule(owner, item)
    return public(runner.jobs.for_client(client, item))


@router.post("/api/tasks/{identifier}/decline")
def decline(
    identifier: UUID,
    runner: Annotated[Engine, Depends(engine)],
    client: Annotated[dict, Depends(authenticated)],
):
    # Unlike Stop, a stale response to a confirmation must not interrupt accepted work.
    item = str(identifier)
    runner.jobs.for_client(client, item)
    runner.jobs.move(client["id"], item, ("waiting",), "cancelled")
    return public(runner.jobs.for_client(client, item))


@router.post("/api/tasks/{identifier}/cancel")
async def cancel(identifier: UUID, runner=Depends(engine), client=Depends(authenticated)):
    owner, item = client["id"], str(identifier)
    runner.jobs.for_client(client, item)
    return public(runner.jobs.check_access(client, await runner.cancel(owner, item)))


@router.get("/api/events")
def events(after: int = Query(0, ge=0), runner=Depends(engine), client=Depends(authenticated)):
    return runner.jobs.events(client, after)
