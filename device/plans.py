"""An explicit dependency graph. Only the phone supplies jobs to paired executors."""

import hashlib
import hmac
import json
import sqlite3
import time
import uuid
from typing import Annotated, Literal

from fastapi import APIRouter, Depends, HTTPException, Query, Request
from pydantic import (
    BaseModel,
    ConfigDict,
    Field,
    StrictBool,
    StrictInt,
    StringConstraints,
    field_validator,
    model_validator,
)

from . import execution
from .access import requires
from .jobs import digest

router = APIRouter(prefix="/api/plans")
ID = Annotated[
    str,
    StringConstraints(pattern=r"^[a-f0-9]{8}-[a-f0-9]{4}-4[a-f0-9]{3}-[89ab][a-f0-9]{3}-[a-f0-9]{12}$"),
]
Hash = Annotated[str, StringConstraints(pattern=r"^[a-f0-9]{64}$")]
Tool = Literal["OpenClaw", "Codex App", "Codex CLI", "Claude Code", "OMP", "DeepSeek Harness"]
MAX_STEPS = 10
MAX_ACTIVE = 8
ACTIVE = {"starting", "waiting", "queued", "running"}
RETRY = {"failed", "cancelled", "interrupted"}
FINAL = RETRY | {"completed"}
CLOSED = {"completed", "cancelled", "expired"}
MEMBER = requires("chat")


class Schema(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)


class Step(Schema):
    id: ID
    target: Hash
    proof: Hash = Field(repr=False)
    tool: Tool
    project: str | None = Field(default=None, min_length=1, max_length=255)
    lane: Hash
    after: list[ID] = Field(default_factory=list, max_length=MAX_STEPS - 1)
    waitForIdle: StrictBool = False

    @model_validator(mode="after")
    def valid(self):
        if self.waitForIdle and self.tool == "OpenClaw":
            raise ValueError("Only project sessions can wait for idle")
        if (self.tool == "OpenClaw") != (self.project is None):
            raise ValueError("Expected project for a coding tool")
        if self.project and not self.project.isprintable():
            raise ValueError("Invalid project")
        if len(set(self.after)) != len(self.after):
            raise ValueError("Repeated prerequisite")
        return self


class Plan(Schema):
    id: ID
    title: str = Field(min_length=1, max_length=80)
    steps: list[Step] = Field(min_length=1, max_length=MAX_STEPS)
    hours: StrictInt = Field(default=6, ge=1, le=24)
    startAt: StrictInt | None = Field(default=None, gt=0, lt=2**53)
    afterPlan: ID | None = None

    @field_validator("title")
    @classmethod
    def plain(cls, value):
        if not value.isprintable() or not value.strip():
            raise ValueError("Plain title required")
        return value.strip()

    @model_validator(mode="after")
    def check(self):
        if self.afterPlan == self.id:
            raise ValueError("A plan cannot depend on itself")
        if len(self.steps) == 1 and not (self.startAt or self.afterPlan or self.steps[0].waitForIdle):
            raise ValueError("A single step needs a trigger")
        # Steps are in topological order. Parallel writers may not share an execution session.
        seen = {}
        lanes = {}
        proofs = set()
        for step in self.steps:
            if step.id in seen or step.proof in proofs or not set(step.after) <= seen.keys():
                raise ValueError("Invalid plan order")
            ancestors = set(step.after)
            for parent in step.after:
                ancestors.update(seen[parent])
            previous = lanes.get((step.target, step.lane))
            if previous and previous not in ancestors:
                raise ValueError("Simultaneous writes to the same session")
            seen[step.id] = ancestors
            lanes[(step.target, step.lane)] = step.id
            proofs.add(step.proof)
        return self


class Pulse(Schema):
    plan: ID
    step: ID
    target: Hash
    lane: Hash
    tool: Tool
    project: str | None = Field(default=None, max_length=255)
    attempt: StrictInt = Field(ge=1, le=3)
    state: Literal[
        "ready", "waiting", "queued", "running", "completed", "failed", "cancelled", "interrupted"
    ]
    issue: str | None = Field(default=None, max_length=80)
    hasJob: StrictBool = False
    idleReady: StrictBool | None = None
    afterPlan: ID | None = None


class Decision(Schema):
    order: Literal["hold", "start", "cancel", "discard"]
    attempt: StrictInt = Field(ge=1, le=3)
    expires: float
    plan: ID
    step: ID


def sha(text):
    return hashlib.sha256(text.encode()).hexdigest()


def pairing(settings, owner):
    return sha(settings.id + "." + owner)


def lane(ref, job):
    return sha(ref or job)


def job_id(step, attempt):
    return step if attempt == 1 else str(uuid.uuid5(uuid.UUID(step), f"attempt-{attempt}"))


def safe_issue(value):
    return (
        value
        if value
        in {
            "session_missing",
            "session_changed",
            "session_busy",
            "not_granted",
            "read_only",
            "writer_busy",
            "gateway_policy",
            "gateway_failed",
            "gateway_refused",
            "gateway_unavailable",
            "tool_failed",
            "timeout",
            "model_not_granted",
            "tool_unavailable",
            "tool_protocol",
            "preferences_changed",
            "check_before_retry",
            "file_permission_required",
            "planner_unavailable",
            "device_missing",
            "work_unavailable",
        }
        else None
    )


class Board:
    def __init__(self, store, settings):
        self.db = store.db
        self.settings = settings
        with self.db() as db:
            db.executescript("""
            CREATE TABLE IF NOT EXISTS plans(
                id TEXT PRIMARY KEY,owner TEXT NOT NULL,title TEXT NOT NULL, fingerprint TEXT NOT NULL,
                phase TEXT NOT NULL,created REAL NOT NULL,expires REAL NOT NULL,updated REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS plan_by_user ON plans(owner,created);
            CREATE TABLE IF NOT EXISTS plan_schedule(
                plan TEXT PRIMARY KEY, start_at INTEGER NOT NULL
            );
            CREATE TABLE IF NOT EXISTS plan_predecessors(
                plan TEXT PRIMARY KEY, previous TEXT NOT NULL
            );
            CREATE TABLE IF NOT EXISTS plan_idle(
                step TEXT PRIMARY KEY, busy INTEGER NOT NULL DEFAULT 0
            );
            CREATE TABLE IF NOT EXISTS plan_notices(
                plan TEXT PRIMARY KEY,id TEXT NOT NULL UNIQUE,kind TEXT NOT NULL,created REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS recent_plan_notices ON plan_notices(created);
            CREATE TABLE IF NOT EXISTS plan_steps(
                id TEXT PRIMARY KEY, plan TEXT NOT NULL, ordinal INTEGER NOT NULL,
                target TEXT NOT NULL, lane TEXT NOT NULL, proof TEXT UNIQUE NOT NULL,
                tool TEXT NOT NULL,project TEXT, parents TEXT NOT NULL, attempt INTEGER NOT NULL DEFAULT 1,
                state TEXT NOT NULL,issue TEXT, seen REAL, updated REAL NOT NULL,
                job_exists INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS step_by_plan ON plan_steps(plan,ordinal);
            """)

    @property
    def enabled(self):
        return self.settings.role == "host" and bool(self.settings.gateway)

    @staticmethod
    def has_chat(db, owner):
        entry = db.execute(
            "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (owner,)
        ).fetchone()
        return bool(entry and "chat" in json.loads(entry[0]))

    def require(self, db, owner):
        if not self.enabled or not self.has_chat(db, owner):
            raise HTTPException(403, "coordinator_disabled")

    @staticmethod
    def rows(db, key):
        return db.execute("SELECT * FROM plan_steps WHERE plan=? ORDER BY ordinal", (key,)).fetchall()

    @staticmethod
    def get(db, owner, key):
        row = db.execute("SELECT * FROM plans WHERE owner=? AND id=?", (owner, key)).fetchone()
        if not row:
            raise HTTPException(404, "plan_missing")
        return row

    @staticmethod
    def phase(db, key, phase):
        db.execute(
            "UPDATE plans SET phase=?,updated=? WHERE id=? AND phase<>?",
            (phase, time.time(), key, phase),
        )

    @staticmethod
    def cancel_ready(db, key):
        db.execute(
            """UPDATE plan_steps SET state='cancelled',updated=?
                      WHERE plan=? AND state IN ('pending','ready')""",
            (time.time(), key),
        )

    @staticmethod
    def start_at(db, key):
        row = db.execute("SELECT start_at FROM plan_schedule WHERE plan=?", (key,)).fetchone()
        return row[0] if row else None

    @staticmethod
    def predecessor(db, plan):
        # Always join against the same pairing. A missing parent must not open the gate.
        return db.execute(
            """SELECT link.previous, p.title, p.phase, p.expires FROM plan_predecessors link
               LEFT JOIN plans p ON p.id=link.previous AND p.owner=? WHERE link.plan=?""",
            (plan["owner"], plan["id"]),
        ).fetchone()

    @staticmethod
    def blocked_steps(rows):
        blocked = set()
        for row in rows:
            if row["state"] in RETRY or any(p in blocked for p in json.loads(row["parents"])):
                blocked.add(row["id"])
        return blocked

    @classmethod
    def stalled(cls, rows):
        if not any(r["state"] in RETRY for r in rows) or any(r["state"] in ACTIVE for r in rows):
            return False
        blocked = cls.blocked_steps(rows)
        return not any(r["state"] == "ready" and r["id"] not in blocked for r in rows)

    @classmethod
    def record_notice(cls, db, plan, phase, rows, now, registering):
        # One opaque occurrence per transition. An acknowledgement from a previous
        # failure must never hide a later failure of the same retried step.
        kind = None
        created = now
        if phase == "running" and cls.stalled(rows):
            kind = "attention"
            if plan["phase"] == "running":
                created = max(plan["updated"], *(row["updated"] for row in rows))
        elif phase == "completed":
            kind = phase
        elif phase == "expired" and plan["phase"] not in {"draft", "cancelling"}:
            kind = phase
            created = min(plan["expires"], plan["created"] + 1800) if registering else plan["expires"]
        current = db.execute("SELECT kind FROM plan_notices WHERE plan=?", (plan["id"],)).fetchone()
        if current and current["kind"] == kind:
            return
        if current:
            db.execute("DELETE FROM plan_notices WHERE plan=?", (plan["id"],))
        if kind:
            db.execute(
                "INSERT INTO plan_notices VALUES(?,?,?,?)", (plan["id"], str(uuid.uuid4()), kind, created)
            )

    def advance(self, db, plan):
        key = plan["id"]
        phase = plan["phase"]
        if phase in CLOSED:
            return phase
        now = time.time()
        parent = self.predecessor(db, plan)
        waiting = parent is not None and parent["phase"] != "completed"
        if waiting and (
            parent["phase"] in {None, "cancelled", "cancelling", "expired"} or parent["expires"] <= now
        ):
            phase = "cancelling"
        if not self.enabled or not self.has_chat(db, plan["owner"]):
            phase = "cancelling"
        rows = self.rows(db, key)
        states = {r["state"] for r in rows}
        registering = phase == "draft" or (phase in {"linking", "paused"} and "pending" in states)
        if now >= plan["expires"] or (registering and now >= plan["created"] + 1800):
            self.cancel_ready(db, key)
            phase = "expired"
        elif phase == "cancelling":
            self.cancel_ready(db, key)
            if not states.intersection(ACTIVE):
                phase = "cancelled"
        elif states == {"completed"}:
            phase = "completed"
        elif phase == "linking" and "pending" not in states and not waiting:
            if now >= (self.start_at(db, key) or 0):
                phase = "running"
        self.phase(db, key, phase)
        self.record_notice(db, plan, phase, rows, now, registering)
        return phase

    def show(self, db, plan):
        phase = self.advance(db, plan)
        rows = self.rows(db, plan["id"])
        parent = self.predecessor(db, plan)
        idle = dict(
            db.execute(
                """SELECT step,busy FROM plan_idle JOIN plan_steps ON step=id WHERE plan=?""",
                (plan["id"],),
            )
        )
        blocked = self.blocked_steps(rows)
        tasks = []
        for row in rows:
            parents = json.loads(row["parents"])
            state = row["state"]
            tasks.append(
                dict(
                    id=row["id"],
                    target=row["target"],
                    tool=row["tool"],
                    project=row["project"],
                    after=parents,
                    attempt=row["attempt"],
                    state=state,
                    issue=row["issue"],
                    seen=row["seen"],
                    updated=row["updated"],
                    blocked=state in {"pending", "ready"} and row["id"] in blocked,
                    waitForIdle=row["id"] in idle,
                    waitingForIdle=state == "ready" and bool(idle.get(row["id"])),
                    job=job_id(row["id"], row["attempt"]) if row["job_exists"] else None,
                )
            )
        if phase == "running" and self.stalled(rows):
            phase = "attention"
        notice = db.execute(
            "SELECT id FROM plan_notices WHERE plan=? AND kind=? AND created>?",
            (plan["id"], phase, time.time() - 300),
        ).fetchone()
        return dict(
            id=plan["id"],
            notice=notice["id"] if notice else None,
            title=plan["title"],
            phase=phase,
            created=plan["created"],
            expires=plan["expires"],
            startAt=self.start_at(db, plan["id"]),
            afterPlan=parent["previous"] if parent else None,
            previousTitle=parent["title"] if parent else None,
            previousCompleted=bool(parent and parent["phase"] == "completed"),
            steps=tasks,
        )

    def create(self, owner, plan):
        now = time.time()
        # Old clients omit optional constraints. Keep their fingerprints stable across upgrades.
        payload = plan.model_dump()
        for name in ("startAt", "afterPlan"):
            if payload[name] is None:
                del payload[name]
        for step in payload["steps"]:
            if not step["waitForIdle"]:
                del step["waitForIdle"]
        fingerprint = digest(payload)
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.require(db, owner)
            old = db.execute("SELECT * FROM plans WHERE id=?", (plan.id,)).fetchone()
            if old:
                if old["owner"] != owner or old["fingerprint"] != fingerprint:
                    raise HTTPException(409, "id_already_used")
                return self.show(db, old)
            expires = now + 3600 * plan.hours
            if plan.startAt is not None and not now < plan.startAt <= expires - 300:
                raise HTTPException(409, "invalid_start_time")
            if plan.afterPlan:
                # Only existing, started plans may become prerequisites. Links are immutable,
                # so the resulting graph cannot acquire a cycle even under concurrent creation.
                parent = self.get(db, owner, plan.afterPlan)
                if self.advance(db, parent) not in {"linking", "running", "paused", "completed"}:
                    raise HTTPException(409, "prerequisite_unavailable")
            existing = db.execute(
                """SELECT * FROM plans WHERE owner=? AND phase NOT IN
                        ('cancelled','completed','expired')""",
                (owner,),
            ).fetchall()
            if sum(self.advance(db, row) not in CLOSED for row in existing) >= MAX_ACTIVE:
                raise HTTPException(409, "plan_limit")
            try:
                db.execute(
                    "INSERT INTO plans VALUES(?,?,?,?,'draft',?,?,?)",
                    (plan.id, owner, plan.title, fingerprint, now, expires, now),
                )
                if plan.startAt is not None:
                    db.execute("INSERT INTO plan_schedule VALUES(?,?)", (plan.id, plan.startAt))
                if plan.afterPlan:
                    db.execute("INSERT INTO plan_predecessors VALUES(?,?)", (plan.id, plan.afterPlan))
                for pos, step in enumerate(plan.steps):
                    if step.waitForIdle:
                        db.execute("INSERT INTO plan_idle(step) VALUES(?)", (step.id,))
                    db.execute(
                        """INSERT INTO plan_steps(id,plan,ordinal,target,lane,proof,tool,project,
                                   parents,state,updated) VALUES(?,?,?,?,?,?,?,?,?,'pending',?)""",
                        (
                            step.id,
                            plan.id,
                            pos,
                            step.target,
                            step.lane,
                            step.proof,
                            step.tool,
                            step.project,
                            json.dumps(step.after),
                            now,
                        ),
                    )
            except sqlite3.IntegrityError as exc:
                raise HTTPException(409, "id_already_used") from exc
            return self.show(db, self.get(db, owner, plan.id))

    def listing(self, owner, key=None, limit=40, *, single=True):
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.require(db, owner)
            if key:
                return self.show(db, self.get(db, owner, key))
            rows = db.execute(
                """SELECT * FROM plans WHERE owner=? AND
                   (? OR EXISTS(SELECT 1 FROM plan_steps WHERE plan=plans.id AND ordinal=1))
                   ORDER BY phase IN ('completed','cancelled','expired'),created DESC LIMIT ?""",
                (owner, single, limit),
            ).fetchall()
            return [self.show(db, row) for row in rows]

    def control(self, owner, key, operation, step=None, attempt=None):
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.require(db, owner)
            row = self.get(db, owner, key)
            phase = self.advance(db, row)
            if operation == "start" and phase == "draft":
                self.phase(db, key, "linking")
            elif operation == "pause" and phase in {"running", "linking"}:
                self.phase(db, key, "paused")
            elif operation == "resume" and phase == "paused":
                self.phase(db, key, "linking")
            elif operation == "cancel" and phase not in CLOSED:
                self.phase(db, key, "cancelling")
            elif operation == "retry" and phase in {"running", "paused"}:
                changed = db.execute(
                    """UPDATE plan_steps SET attempt=attempt+1,state='ready',
                    issue=NULL,job_exists=0,updated=? WHERE plan=? AND id=? AND attempt=? AND attempt<3 AND
                    state IN ('failed','interrupted','cancelled')""",
                    (time.time(), key, step, attempt),
                )
                if not changed.rowcount:
                    raise HTTPException(409, "retry_unavailable")
            elif operation == "start" and phase in {"linking", "running"}:
                pass
            elif operation == "cancel" and phase in CLOSED:
                pass
            else:
                raise HTTPException(409, "plan_changed")
            return self.show(db, self.get(db, owner, key))

    def pulse(self, token, pulse, local_owner=None):
        now = time.time()
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute(
                "SELECT * FROM plan_steps WHERE id=? AND plan=?", (pulse.step, pulse.plan)
            ).fetchone()
            if not row or not hmac.compare_digest(row["proof"], sha(token)):
                raise HTTPException(404, "plan_missing")
            plan = db.execute("SELECT * FROM plans WHERE id=?", (pulse.plan,)).fetchone()
            if not plan or (local_owner is not None and plan["owner"] != local_owner):
                raise HTTPException(404, "plan_missing")
            if any(row[k] != getattr(pulse, k) for k in ("target", "tool", "project", "lane")):
                raise HTTPException(409, "plan_changed")
            parent = self.predecessor(db, plan)
            idle = db.execute("SELECT busy FROM plan_idle WHERE step=?", (pulse.step,)).fetchone()
            if (parent["previous"] if parent else None) != pulse.afterPlan or (
                (idle is None) != (pulse.idleReady is None)
            ):
                raise HTTPException(409, "plan_changed")
            phase = self.advance(db, plan)
            expected = row["attempt"]

            def reply(order):
                return Decision(
                    order=order,
                    attempt=expected,
                    expires=plan["expires"],
                    plan=pulse.plan,
                    step=pulse.step,
                )

            if pulse.attempt > expected or pulse.attempt < expected - 1:
                raise HTTPException(409, "plan_changed")
            if phase in CLOSED:
                return reply("cancel" if pulse.state in ACTIVE else "discard")
            # One delayed status report must not undo a terminal result or an explicit retry.
            state = row["state"]
            if idle is not None and pulse.attempt == expected and state not in FINAL:
                busy = pulse.state == "ready" and not pulse.idleReady
                db.execute("UPDATE plan_idle SET busy=? WHERE step=?", (busy, pulse.step))
                if busy and state == "starting" and not row["job_exists"]:
                    # The session became busy between the previous pulse and the lease check.
                    state = "ready"
                    db.execute(
                        "UPDATE plan_steps SET state='ready',updated=? WHERE id=?", (now, pulse.step)
                    )
            if pulse.attempt == expected and state not in FINAL:
                candidate = pulse.state
                if state in {"pending", "ready"} and candidate not in {"ready", "failed", "cancelled"}:
                    raise HTTPException(409, "plan_changed")
                rank = {"pending": 0, "ready": 1, "starting": 2, "waiting": 3, "queued": 4, "running": 5}
                if rank.get(candidate, 6) > rank.get(state, 6):
                    state = candidate
                    db.execute(
                        """UPDATE plan_steps SET state=?,issue=?,updated=? WHERE id=? AND state<>?""",
                        (state, safe_issue(pulse.issue), now, pulse.step, state),
                    )
            db.execute(
                "UPDATE plan_steps SET seen=?,job_exists=max(job_exists,?) WHERE id=?",
                (now, int(pulse.hasJob and pulse.attempt == expected), pulse.step),
            )
            phase = self.advance(db, self.get(db, plan["owner"], pulse.plan))
            if phase == "cancelling":
                return reply("cancel" if state in ACTIVE else "discard")
            if phase in CLOSED or state == "completed":
                return reply("discard")
            if phase != "running" or state not in {"ready", "starting"}:
                return reply("hold")
            if pulse.idleReady is False or (parent and parent["phase"] != "completed"):
                return reply("hold")
            if time.time() < (self.start_at(db, pulse.plan) or 0):
                return reply("hold")
            rows = self.rows(db, pulse.plan)
            done = {item["id"] for item in rows if item["state"] == "completed"}
            if not set(json.loads(row["parents"])) <= done:
                return reply("hold")
            if state == "ready":
                if sum(item["state"] in ACTIVE for item in rows) >= 4:
                    return reply("hold")
                db.execute(
                    "UPDATE plan_steps SET state='starting',updated=? WHERE id=?", (now, pulse.step)
                )
            return reply("start")

    def prune(self):
        now = time.time()
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            for row in db.execute(
                "SELECT * FROM plans WHERE phase NOT IN ('completed','expired','cancelled')"
            ).fetchall():
                self.advance(db, row)
            db.execute(
                "DELETE FROM plan_steps WHERE plan IN (SELECT id FROM plans WHERE expires<?)",
                (now - 30 * 86400,),
            )
            db.execute("DELETE FROM plans WHERE expires<?", (now - 30 * 86400,))
            db.execute("DELETE FROM plan_schedule WHERE plan NOT IN (SELECT id FROM plans)")
            db.execute("DELETE FROM plan_predecessors WHERE plan NOT IN (SELECT id FROM plans)")
            db.execute("DELETE FROM plan_idle WHERE step NOT IN (SELECT id FROM plan_steps)")
            db.execute("DELETE FROM plan_notices WHERE plan NOT IN (SELECT id FROM plans)")


class Control(Schema):
    operation: Literal["start", "pause", "resume", "cancel", "retry"]
    step: ID | None = None
    attempt: StrictInt | None = Field(default=None, ge=1, le=3)


class Option(Schema):
    slot: StrictInt = Field(ge=0, le=399)
    device: str = Field(min_length=1, max_length=80)
    project: str | None = Field(default=None, min_length=1, max_length=255)
    tool: Tool
    updated: float = Field(ge=0, allow_inf_nan=False)
    available: StrictBool


class Proposal(Schema):
    prompt: str = Field(min_length=1, max_length=6000)
    candidates: list[Option] = Field(max_length=400)

    @model_validator(mode="after")
    def validate_options(self):
        if not self.prompt.strip() or "\x00" in self.prompt:
            raise ValueError("Supply a description")
        if len({v.slot for v in self.candidates}) != len(self.candidates):
            raise ValueError("Duplicate index")
        return self


@router.post("/preview")
async def preview(request: Request, body: Proposal, client=Depends(MEMBER)):
    if not request.app.state.board.enabled:
        raise HTTPException(403, "coordinator_disabled")
    try:
        return await execution.ruby("coordination.rb", body.model_dump())
    except (execution.ExecutionError, ValueError, TimeoutError) as exc:
        raise HTTPException(503, "planner_unavailable") from exc


@router.post("")
def create(request: Request, body: Plan, client=Depends(MEMBER)):
    return request.app.state.board.create(client["id"], body)


@router.get("")
def listing(
    request: Request, limit: int = Query(40, ge=1, le=80), single: bool = False, client=Depends(MEMBER)
):
    # Older phones reject the whole list if any plan has fewer than two steps.
    return request.app.state.board.listing(client["id"], limit=limit, single=single)


@router.get("/{identifier}")
def details(request: Request, identifier: uuid.UUID, client=Depends(MEMBER)):
    return request.app.state.board.listing(client["id"], str(identifier))


@router.post("/{identifier}/control")
def control(request: Request, identifier: uuid.UUID, body: Control, client=Depends(MEMBER)):
    return request.app.state.board.control(
        client["id"], str(identifier), body.operation, body.step, body.attempt
    )


@router.post("/worker/pulse")
def report(request: Request, body: Pulse):
    header = request.headers.get("authorization", "")
    if not header.startswith("Plan ") or len(header) != 69:
        raise HTTPException(401, "invalid_credential")
    return request.app.state.board.pulse(header[5:], body)
