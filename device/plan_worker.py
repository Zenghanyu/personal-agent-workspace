"""Clients seal exact task submissions at the executing node. A board can only release or cancel them."""

import asyncio
import contextlib
import http.client
import json
import logging
import time
from uuid import UUID

from cryptography.fernet import InvalidToken
from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import Field, StrictBool, StrictInt, model_validator

from .access import authenticated, capabilities
from .cache_peers import CachePeer
from .identity import certificate
from .jobs import ACTIVE, digest
from .plans import (
    ID,
    RETRY,
    Decision,
    Hash,
    Pulse,
    Schema,
    Tool,
    job_id,
    lane,
    pairing,
    safe_issue,
    sha,
)
from .private_state import private_cipher
from .tasks import DirectSubmission

router = APIRouter()
log = logging.getLogger(__name__)


class Coordinators:
    """Separate from file destinations: installing a cache certificate does not enable coordination."""

    def __init__(self, store, settings):
        self.db = store.db
        self.settings = settings
        with self.db() as db:
            db.execute(
                "CREATE TABLE IF NOT EXISTS coordinators(id TEXT PRIMARY KEY, profile TEXT NOT NULL)"
            )

    def allowed(self, peer):
        return self.settings.id != peer.id and (
            peer.address != "127.0.0.1"
            or (self.settings.address == "127.0.0.1" and not self.settings.via_host)
        )

    def trust(self, peer):
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.trust_in(db, peer)

    def trust_in(self, db, peer):
        if not self.allowed(peer):
            raise ValueError("Invalid coordinator")
        current = db.execute("SELECT profile FROM coordinators WHERE id=?", (peer.id,)).fetchone()
        if current and current[0] != peer.model_dump_json():
            raise ValueError("Forget the previous coordinator first")
        if not current and db.execute("SELECT count(*) FROM coordinators").fetchone()[0] >= 8:
            raise ValueError("Coordinator limit reached")
        db.execute("INSERT OR IGNORE INTO coordinators VALUES(?,?)", (peer.id, peer.model_dump_json()))

    def remove(self, key):
        with self.db() as db:
            return db.execute("DELETE FROM coordinators WHERE id=?", (key,)).rowcount

    def all(self):
        with self.db() as db:
            profiles = db.execute("SELECT id,profile FROM coordinators").fetchall()
        peers = {}
        for key, raw in profiles:
            with contextlib.suppress(ValueError):
                peer = CachePeer.model_validate_json(raw)
                if key == peer.id and self.allowed(peer):
                    peers[peer.marker] = peer
        return peers


class Hold(Schema):
    plan: ID
    coordinator: Hash
    token: Hash = Field(repr=False)
    expires: float = Field(allow_inf_nan=False)
    startAt: StrictInt | None = Field(default=None, gt=0, lt=2**53)
    afterPlan: ID | None = None
    waitForIdle: StrictBool = False
    tool: Tool
    task: DirectSubmission = Field(repr=False)

    @model_validator(mode="after")
    def exact(self):
        if self.afterPlan == self.plan or (self.waitForIdle and not self.task.ref):
            raise ValueError("Invalid automation condition")
        if self.startAt is not None and self.startAt > self.expires - 300:
            raise ValueError("Scheduled step outside plan lifetime")
        job = self.task
        if job.sessionUpdated is not None and (
            not job.ref or self.startAt is not None or self.afterPlan or self.waitForIdle
        ):
            raise ValueError("Only an immediate resume can pin a session")
        if job.id.version != 4 or job.thread != job.id:
            raise ValueError("Each step needs its own thread")
        if self.tool == "OpenClaw":
            if job.intent != "chat" or job.ref or job.project or job.collect:
                raise ValueError("Expected chat")
        elif job.intent != "auto" or not job.ref or not job.project:
            raise ValueError("Expected exact resume")
        return self

    def payload(self):
        omit = {key for key in ("startAt", "afterPlan", "waitForIdle") if not getattr(self, key)}
        payload = self.model_dump(mode="json", exclude=omit)
        # Older encrypted assignments did not have this key, even as null.
        if self.task.sessionUpdated is None:
            del payload["task"]["sessionUpdated"]
        return payload

    @property
    def id(self):
        return str(self.task.id)

    @property
    def action(self):
        return "resume" if self.task.ref else "chat"

    def submission(self, attempt):
        if attempt == 1:
            return self.task
        # A retry requires new approval and takes its own fresh snapshot.
        return self.task.model_copy(
            update={
                "id": UUID(job_id(self.id, attempt)),
                "mode": "assisted",
                "automatic": [],
                "sessionUpdated": None,
            }
        )


def remote_pulse(peer, token, pulse):
    connection = peer.connect()
    try:
        connection.request(
            "POST",
            "/api/plans/worker/pulse",
            body=pulse.model_dump_json(exclude_none=True).encode(),
            headers={"Authorization": "Plan " + token, "Content-Type": "application/json"},
        )
        response = connection.getresponse()
        payload = response.read(2049)
        if response.status != 200 or len(payload) > 2048:
            raise OSError("Board unavailable")
        return Decision.model_validate_json(payload)
    finally:
        connection.close()


class PlanWorker:
    def __init__(self, store, settings, engine, board):
        self.db = store.db
        self.home = store.home
        self.settings = settings
        self.engine = engine
        self.engine.assignment_allowed = self.assignment_allowed
        self.engine.confirm_queued = self.confirm_queued
        self.board = board
        self.trusted = Coordinators(store, settings)
        self.next = {}
        self.inflight = set()
        self.semaphore = asyncio.Semaphore(5)
        self.changed = asyncio.Event()
        self._marker = None
        with self.db() as db:
            db.execute("""CREATE TABLE IF NOT EXISTS plan_holds(
                owner TEXT NOT NULL, step TEXT PRIMARY KEY, digest TEXT NOT NULL,
                payload BLOB NOT NULL, expires REAL NOT NULL, profile TEXT NOT NULL,
                attempt INTEGER NOT NULL DEFAULT 1, problem TEXT, created REAL NOT NULL
            )""")

    @property
    def local(self):
        if not self.board.enabled:
            return None
        if self._marker is None:
            self._marker = sha(self.settings.id + "." + certificate(self.home, self.settings))
        return self._marker

    def hosts(self, client):
        if not {"chat", "resume"}.intersection(client["grants"]):
            return []
        hosts = list(self.trusted.all())
        if self.local is not None and "chat" in client["grants"]:
            hosts.append(self.local)
        return hosts

    def authorized(self, db, owner, hold):
        row = db.execute(
            "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (owner,)
        ).fetchone()
        grants = set(json.loads(row[0])) & capabilities(self.settings) if row else set()
        if hold.action not in grants or (hold.task.ref and "sessions" not in grants):
            raise HTTPException(403, "not_granted")
        if hold.task.collect and "files" not in grants:
            raise HTTPException(403, "file_permission_required")
        return dict(id=owner, grants=sorted(grants))

    async def check_session(self, hold, *, force=True, attempt=1):
        if not hold.task.ref:
            return True
        session = (await self.engine.catalog.refresh(force=force)).get(hold.task.ref)
        if not session or session.tool != hold.tool or session.project != hold.task.project:
            raise HTTPException(409, "session_changed")
        revision = hold.task.sessionUpdated
        if attempt == 1 and revision is not None and session.updated != revision:
            raise HTTPException(409, "session_changed")
        current = session.public(True, hold.task.ref in self.engine.catalog.active)
        if hold.waitForIdle and current["state"] == "busy" and session.executable:
            return False
        if not current["resumable"]:
            raise HTTPException(409, "session_busy")
        return True

    @staticmethod
    def already_held(db, owner, step, fingerprint):
        old = db.execute("SELECT owner,digest FROM plan_holds WHERE step=?", (step,)).fetchone()
        if old and (old[0] != owner or old[1] != fingerprint):
            raise HTTPException(409, "id_already_used")
        return old is not None

    async def hold(self, client, request):
        owner = client["id"]
        if request.coordinator not in self.hosts(client):
            raise HTTPException(403, "untrusted_coordinator")
        if not time.time() < request.expires <= time.time() + 86400 + 90:
            raise HTTPException(409, "plan_expired")
        payload = request.payload()
        fingerprint = digest(payload)
        with self.db() as db:
            self.authorized(db, owner, request)
            if self.already_held(db, owner, request.id, fingerprint):
                return
        await self.check_session(request)
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.authorized(db, owner, request)
            if self.already_held(db, owner, request.id, fingerprint):
                return
            if db.execute("SELECT count(*) FROM plan_holds WHERE owner=?", (owner,)).fetchone()[0] >= 80:
                raise HTTPException(409, "plan_limit")
            for attempt in range(1, 4):
                item = job_id(request.id, attempt)
                if db.execute("SELECT 1 FROM jobs WHERE owner=? AND id=?", (owner, item)).fetchone():
                    raise HTTPException(409, "id_already_used")
                if not db.execute(
                    "INSERT OR IGNORE INTO reserved_jobs VALUES(?,?,?)", (owner, item, request.id)
                ).rowcount:
                    raise HTTPException(409, "id_already_used")
            version = self.engine.profiles.version(db, owner)
            try:
                sealed = private_cipher(self.home / "plans.key", True).encrypt(
                    json.dumps(dict(owner=owner, hold=payload), ensure_ascii=False).encode()
                )
            except (OSError, ValueError):
                raise HTTPException(503, "work_unavailable") from None
            db.execute(
                """INSERT INTO plan_holds(owner,step,digest,payload,expires,profile,created)
                          VALUES(?,?,?,?,?,?,?)""",
                (owner, request.id, fingerprint, sealed, request.expires, version, time.time()),
            )
        self.changed.set()

    def unpack(self, row):
        raw = json.loads(private_cipher(self.home / "plans.key").decrypt(row["payload"]))
        job = Hold.model_validate(raw["hold"])
        if (
            raw["owner"] != row["owner"]
            or job.id != row["step"]
            or digest(job.payload()) != row["digest"]
        ):
            raise ValueError("Invalid assignment")
        return job

    def assignment(self, owner, identifier):
        """Return the original reservation, or None for a standalone task."""
        with self.db() as db:
            row = db.execute(
                """SELECT h.* FROM reserved_jobs r LEFT JOIN plan_holds h
                           ON h.step=r.step AND h.owner=r.owner WHERE r.owner=? AND r.item=?""",
                (owner, identifier),
            ).fetchone()
            if row is None:
                return None
            if not row["step"] or row["expires"] <= time.time() or row["problem"]:
                raise ValueError("Inactive assignment")
            if identifier != job_id(row["step"], row["attempt"]):
                raise ValueError("Stale attempt")
            hold = self.unpack(row)
            self.authorized(db, owner, hold)
            if time.time() < (hold.startAt or 0):
                raise ValueError("Too early")
            if hold.action == "chat" and row["profile"] != self.engine.profiles.version(db, owner):
                raise ValueError("Changed profile")
        peer = None if hold.coordinator == self.local else self.trusted.all()[hold.coordinator]
        return hold, row["attempt"], peer

    def assignment_allowed(self, job):
        try:
            self.assignment(job["owner"], job["id"])
            return True
        except (OSError, ValueError, InvalidToken, KeyError, TypeError, HTTPException):
            return False

    async def report(self, peer, hold, owner, attempt, state, issue, has_job, idle_ready):
        pulse = Pulse(
            plan=hold.plan,
            step=hold.id,
            tool=hold.tool,
            project=hold.task.project,
            target=pairing(self.settings, owner),
            lane=lane(hold.task.ref, hold.id),
            attempt=attempt,
            state=state,
            issue=issue,
            hasJob=has_job,
            idleReady=idle_ready,
            afterPlan=hold.afterPlan,
        )
        if peer is None:
            return self.board.pulse(hold.token, pulse, local_owner=owner)
        return await asyncio.to_thread(remote_pulse, peer, hold.token, pulse)

    async def confirm_queued(self, owner, identifier):
        """Check for a cancellation after approval, queueing or executor restart."""
        try:
            assignment = self.assignment(owner, identifier)
        except (OSError, ValueError, InvalidToken, KeyError, TypeError, HTTPException):
            self.engine.jobs.move(owner, identifier, ("queued",), "failed", error="not_granted")
            return False
        if assignment is None:
            return True
        hold, attempt, peer = assignment
        try:
            decision = await self.report(
                peer, hold, owner, attempt, "queued", None, True, True if hold.waitForIdle else None
            )
        except (OSError, ValueError, http.client.HTTPException, HTTPException):
            # The regular worker will retry this same job once the board responds.
            return False
        if decision.plan != hold.plan or decision.step != hold.id or decision.attempt != attempt:
            return False
        if decision.order in {"cancel", "discard"} or min(hold.expires, decision.expires) <= time.time():
            self.engine.jobs.move(owner, identifier, ("queued",), "cancelled")
            self.next[hold.id] = 0
            return False
        # In the pulse protocol a released step with an existing job receives
        # "hold" to keep its current assignment. Only ready steps receive "start".
        return decision.order == "hold"

    def change(self, key, attempt, issue=None):
        with self.db() as db:
            db.execute("UPDATE plan_holds SET attempt=?,problem=? WHERE step=?", (attempt, issue, key))

    def remove(self, key):
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("DELETE FROM plan_holds WHERE step=?", (key,))
            db.execute("DELETE FROM reserved_jobs WHERE step=?", (key,))
        self.next.pop(key, None)

    def job(self, owner, key, attempt):
        try:
            return self.engine.jobs.get(owner, job_id(key, attempt))
        except HTTPException as exc:
            if exc.status_code != 404:
                raise
            return None

    async def cancel(self, owner, key, attempt):
        job = self.job(owner, key, attempt)
        if job and job["state"] in ACTIVE:
            await self.engine.cancel(owner, job["id"])

    async def tick(self, row):
        key, owner, attempt = row["step"], row["owner"], row["attempt"]
        self.next[key] = time.monotonic() + 3
        if row["expires"] <= time.time():
            await self.cancel(owner, key, attempt)
            self.remove(key)
            return
        try:
            hold = self.unpack(row)
        except (OSError, ValueError, InvalidToken, KeyError, TypeError):
            await self.cancel(owner, key, attempt)
            self.remove(key)
            return
        local = hold.coordinator == self.local
        peer = None if local else self.trusted.all().get(hold.coordinator)
        if not local and peer is None:
            await self.cancel(owner, key, attempt)
            self.remove(key)
            return
        problem = row["problem"]
        job = self.job(owner, key, attempt)
        state = job["state"] if job else "ready"
        issue = safe_issue(job.get("error")) if job else None
        idle_ready = True if hold.waitForIdle else None
        if not job:
            with self.db() as db:
                try:
                    self.authorized(db, owner, hold)
                except HTTPException:
                    problem = "not_granted"
            if hold.waitForIdle and not problem:
                try:
                    idle_ready = await self.check_session(hold, force=False)
                except HTTPException as exc:
                    problem = safe_issue(exc.detail) or "session_changed"
                    self.change(key, attempt, problem)
            if problem:
                state = "cancelled" if problem == "cancelled" else "failed"
                issue = safe_issue(problem)
        try:
            decision = await self.report(
                peer, hold, owner, attempt, state, issue, job is not None, idle_ready
            )
        except (OSError, ValueError, http.client.HTTPException, HTTPException):
            self.next[key] = time.monotonic() + 6
            return
        if decision.plan != hold.plan or decision.step != key:
            return
        if decision.order == "discard" or min(row["expires"], decision.expires) <= time.time():
            await self.cancel(owner, key, attempt)
            self.remove(key)
            return
        if decision.order == "cancel":
            await self.cancel(owner, key, attempt)
            self.change(key, attempt, "cancelled")
            self.next[key] = 0
            return
        if decision.order != "start":
            if state == "queued" and decision.attempt == attempt:
                self.engine.schedule(owner, job["id"])
            elif state in RETRY:
                self.next[key] = time.monotonic() + 5
            elif state == "ready" and hold.startAt is not None:
                # A day-long wait should not require a TLS handshake every three seconds.
                # Keep checking cancellation and return to the normal rate near release.
                self.next[key] = time.monotonic() + min(30, max(3, hold.startAt - time.time() - 3))
            return
        # The time comes directly from the phone, independent of the board clock.
        if time.time() < (hold.startAt or 0) or idle_ready is False:
            return
        if decision.attempt == attempt + 1 and state in RETRY:
            attempt = decision.attempt
            self.change(key, attempt)
        elif decision.attempt != attempt or state != "ready":
            return
        try:
            if not local and hold.coordinator not in self.trusted.all():
                raise HTTPException(403, "not_granted")
            if not await self.check_session(hold, attempt=attempt):
                return
            with self.db() as db:
                current = self.authorized(db, owner, hold)
                if hold.action == "chat" and row["profile"] != self.engine.profiles.version(db, owner):
                    raise HTTPException(409, "preferences_changed")
            if time.time() >= min(row["expires"], decision.expires):
                raise HTTPException(409, "work_unavailable")
            await self.engine.submit(current, hold.submission(attempt), reservation=key)
        except HTTPException as exc:
            if hold.waitForIdle and exc.detail in {"session_busy", "writer_busy"}:
                return
            self.change(key, attempt, safe_issue(exc.detail) or "work_unavailable")
        self.next[key] = 0

    async def process(self, row):
        key = row["step"]
        async with self.semaphore:
            try:
                await self.tick(row)
            except Exception as exc:
                # Keep one malformed task or unreachable board isolated. No request bodies in logs.
                log.warning("Plan worker interrupted by %s", type(exc).__name__)
                self.next[key] = time.monotonic() + 12

    async def run(self):
        last = -3600.0
        tasks = set()
        try:
            while True:
                self.changed.clear()
                now = time.monotonic()
                if now - last >= 60:
                    self.board.prune()
                    last = now
                with self.db() as db:
                    pending = db.execute("SELECT * FROM plan_holds ORDER BY created").fetchall()
                for row in pending:
                    key = row["step"]
                    if key not in self.inflight and (
                        self.next.get(key, 0) <= now or row["expires"] <= time.time()
                    ):
                        self.inflight.add(key)
                        task = asyncio.create_task(self.process(row))
                        tasks.add(task)
                        task.add_done_callback(tasks.discard)
                        task.add_done_callback(lambda _, item=key: self.inflight.discard(item))
                with contextlib.suppress(asyncio.TimeoutError):
                    await asyncio.wait_for(self.changed.wait(), timeout=0.8 if pending else 10)
        finally:
            for task in tasks:
                task.cancel()
            await asyncio.gather(*tasks, return_exceptions=True)


@router.post("/api/plan-holds")
async def register(request: Request, body: Hold, client=Depends(authenticated)):
    await request.app.state.plan_worker.hold(client, body)
    return {"accepted": True}
