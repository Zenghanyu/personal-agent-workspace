"""Short-lived human decisions. Only a local bridge can create a request."""

import asyncio
import json
import re
import time
from typing import Literal
from uuid import UUID, uuid4

from fastapi import APIRouter, Depends, HTTPException, Request
from pydantic import BaseModel, ConfigDict, Field, model_validator

from .access import authenticated, capabilities
from .catalog import TOOLS

router = APIRouter()
LEASE = 12
MAX_OPEN = 20
LIVE = ("pending", "sent")
# Do not forward a known credential, a disguised control sequence or a truncated
# operation that could give the reader a misleading reason to approve.
PRIVATE = re.compile(
    r"[\x00-\x08\x0b-\x1f\x7f\u202a-\u202e\u2066-\u2069\u200b-\u200f\ufeff]"
    r"|(?:password|passwd|passphrase|authorization|api[_-]?key|access[_-]?token|secret|token|密码|口令|密钥)\s*['\"]?\s*[=:：]\s*\S"
    r"|(?:--(?:password|token|api-key)|Bearer)\s+\S|(?:sk-|gh[pousr]_|github_pat_)[\w-]{12,}"
    r"|-----BEGIN [A-Z ]*PRIVATE KEY|://[^/\s:]+:[^/\s@]+@",
    re.IGNORECASE,
)


class Shape(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)


class Choice(Shape):
    label: str = Field(min_length=1, max_length=256)
    description: str = Field(default="", max_length=1200)


class Question(Shape):
    id: str = Field(min_length=1, max_length=128)
    header: str = Field(default="", max_length=150)
    text: str = Field(min_length=1, max_length=2400)
    choices: list[Choice] = Field(default_factory=list, max_length=24)
    multiple: bool = False
    allowText: bool = False

    @model_validator(mode="after")
    def supported(self):
        labels = [item.label for item in self.choices]
        if len(labels) != len(set(labels)) or not (self.choices or self.allowText):
            raise ValueError("invalid_options")
        if not self.text.strip() or any(not label.strip() for label in labels):
            raise ValueError("empty_options")
        return self


class Prompt(Shape):
    kind: Literal["permission", "question"]
    title: str = Field(min_length=1, max_length=180)
    detail: str = Field(default="", max_length=16000)
    questions: list[Question] = Field(default_factory=list, max_length=8)

    @model_validator(mode="after")
    def validate_content(self):
        if (self.kind == "question") != bool(self.questions):
            raise ValueError("invalid_questions")
        if self.kind == "permission" and not self.detail.strip():
            raise ValueError("operation_required")
        if len({item.id for item in self.questions}) != len(self.questions):
            raise ValueError("duplicate_question")
        values = [self.title, self.detail]
        for q in self.questions:
            values.extend([q.header, q.text, q.id])
            for option in q.choices:
                values.extend([option.label, option.description])
        if sum(len(s.encode()) for s in values) > 65536 or any(PRIVATE.search(s) for s in values):
            raise ValueError("local_decision_required")
        return self


class Reply(Shape):
    action: Literal["allow", "deny", "answer"]
    answers: dict[str, list[str]] = Field(default_factory=dict, max_length=8)

    def valid_for(self, prompt):
        if self.action == "deny":
            return not self.answers
        if prompt.kind == "permission":
            return self.action == "allow" and not self.answers
        if self.action != "answer" or set(self.answers) != {q.id for q in prompt.questions}:
            return False
        for q in prompt.questions:
            values = self.answers[q.id]
            if not values or len(set(values)) != len(values) or (len(values) > 1 and not q.multiple):
                return False
            if any(not s.strip() or len(s) > 3000 or PRIVATE.search(s) for s in values):
                return False
            if set(values) - {choice.label for choice in q.choices}:
                if not q.allowText or len(values) != 1:
                    return False
        return True


class Reviews:
    """Local hook and node share a private database. A request has one intended phone."""

    def __init__(self, store, settings):
        self.db = store.db
        self.settings = settings
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS reviews(
                    id TEXT PRIMARY KEY, owner TEXT NOT NULL, job TEXT, project TEXT NOT NULL,
                    tool TEXT NOT NULL, ref TEXT, kind TEXT NOT NULL, grant_name TEXT NOT NULL,
                    payload TEXT, reply TEXT, state TEXT NOT NULL, decision TEXT,
                    created REAL NOT NULL, expires REAL NOT NULL, heartbeat REAL NOT NULL,
                    updated REAL NOT NULL
                );
                CREATE INDEX IF NOT EXISTS review_owner ON reviews(owner,updated DESC);
                CREATE TABLE IF NOT EXISTS review_routes(
                    project TEXT PRIMARY KEY,owner TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS review_presence(
                    owner TEXT PRIMARY KEY,last_poll REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS review_push_presence(
                    owner TEXT PRIMARY KEY,refreshed REAL NOT NULL
                );
                -- A grant may be removed and restored between two bridge polls.
                -- Invalidate outstanding decisions inside the revocation transaction.
                CREATE TRIGGER IF NOT EXISTS review_grants_changed
                AFTER UPDATE OF grants,revoked ON clients
                WHEN NEW.revoked IS NOT NULL OR OLD.grants!=NEW.grants BEGIN
                    UPDATE reviews SET state='cancelled',payload=NULL,reply=NULL,
                        updated=(julianday('now')-2440587.5)*86400
                    WHERE owner=NEW.id AND state IN ('pending','sent') AND (
                        NEW.revoked IS NOT NULL OR
                        (grant_name='review' AND instr(NEW.grants,'"review"')=0) OR
                        (grant_name='resume' AND (instr(NEW.grants,'"resume"')=0 OR
                                                 instr(NEW.grants,'"sessions"')=0))
                    );
                    DELETE FROM review_presence WHERE owner=NEW.id
                        AND (NEW.revoked IS NOT NULL OR instr(NEW.grants,'"review"')=0);
                    DELETE FROM review_push_presence WHERE owner=NEW.id
                        AND (NEW.revoked IS NOT NULL OR instr(NEW.grants,'"review"')=0);
                END;
            """)

    def route(self, owner, project):
        if project not in self.settings.projects:
            raise ValueError("unknown_project")
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute(
                "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (owner,)
            ).fetchone()
            if not row or "review" not in json.loads(row[0]):
                raise PermissionError("review_grant_required")
            current = db.execute(
                "SELECT owner FROM review_routes WHERE project=?", (project,)
            ).fetchone()
            if current and current[0] != owner:
                raise ValueError("project_already_connected")
            db.execute("INSERT OR IGNORE INTO review_routes VALUES(?,?)", (project, owner))

    def unroute(self, owner, project):
        with self.db() as db:
            db.execute("DELETE FROM review_routes WHERE project=? AND owner=?", (project, owner))
            db.execute(
                """UPDATE reviews SET state='cancelled',updated=?,payload=NULL,reply=NULL
                      WHERE project=? AND owner=? AND grant_name='review' AND state IN ('sent','pending')""",
                (time.time(), project, owner),
            )

    def present(self, owner):
        now = time.time()
        with self.db() as db:
            return bool(
                db.execute(
                    """SELECT 1 FROM review_presence WHERE owner=? AND last_poll BETWEEN ? AND ?
                       UNION ALL
                       SELECT 1 FROM review_push_presence WHERE owner=? AND refreshed BETWEEN ? AND ?""",
                    (owner, now - 15, now + 1, owner, now - 15, now + 1),
                ).fetchone()
            )

    def _grants(self, db, owner):
        row = db.execute(
            "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (owner,)
        ).fetchone()
        return capabilities(self.settings).intersection(json.loads(row[0])) if row else set()

    def authorized(self, db, owner, grant, project, job, ref):
        grants = self._grants(db, owner)
        if grant not in grants or (grant == "resume" and "sessions" not in grants):
            return False
        if project not in self.settings.projects:
            return False
        if job is not None:
            if grant != "resume" or not ref:
                return False
            return bool(
                db.execute(
                    """SELECT 1 FROM jobs WHERE owner=? AND id=? AND state='running'
                       AND action='resume' AND project=? AND ref=?""",
                    (owner, job, project, ref),
                ).fetchone()
            )
        return grant == "review" and bool(
            db.execute(
                "SELECT 1 FROM review_routes WHERE project=? AND owner=?", (project, owner)
            ).fetchone()
        )

    def authorized_row(self, db, row):
        return self.authorized(
            db, row["owner"], row["grant_name"], row["project"], row["job"], row["ref"]
        )

    def create(self, owner, project, tool, prompt: Prompt, *, job=None, ref=None, timeout=300):
        now = time.time()
        grant = "resume" if job else "review"
        if tool not in TOOLS or not 1 <= timeout <= 600:
            raise ValueError("invalid_source")
        identifier = str(uuid4())
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self._expire(db, now)
            if not self.authorized(db, owner, grant, project, job, ref):
                raise PermissionError("not_granted")
            count = db.execute(
                "SELECT count(*) FROM reviews WHERE owner=? AND state IN ('pending','sent')", (owner,)
            ).fetchone()[0]
            if count >= MAX_OPEN:
                raise ValueError("review_limit")
            db.execute(
                """INSERT INTO reviews VALUES(?,?,?,?,?,?,?,?,?,NULL,'pending',NULL,?,?,?,?)""",
                (
                    identifier,
                    owner,
                    job,
                    project,
                    tool,
                    ref,
                    prompt.kind,
                    grant,
                    prompt.model_dump_json(),
                    now,
                    now + timeout,
                    now,
                    now,
                ),
            )
        return identifier

    def _expire(self, db, now):
        db.execute(
            """UPDATE reviews SET state='expired',updated=?,payload=NULL,reply=NULL
                     WHERE state IN ('pending','sent') AND (expires<=? OR heartbeat<?)""",
            (now, now, now - LEASE),
        )
        db.execute(
            """DELETE FROM reviews WHERE updated<? AND state NOT IN ('pending','sent')""",
            (now - 30 * 86400,),
        )

    def cleanup(self):
        with self.db() as db:
            self._expire(db, time.time())
            for row in db.execute("SELECT * FROM reviews WHERE state IN ('pending','sent')").fetchall():
                if not self.authorized_row(db, row):
                    self._finish(db, row["id"], "cancelled")

    def _finish(self, db, identifier, state):
        db.execute(
            """UPDATE reviews SET reply=NULL,payload=NULL,state=?,updated=?
                      WHERE id=? AND state IN ('pending','sent')""",
            (state, time.time(), identifier),
        )

    def cancel(self, identifier):
        with self.db() as db:
            self._finish(db, identifier, "cancelled")

    def items(self, client, history=False, identifier=None):
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            now = time.time()
            grants = self._grants(db, client["id"]).intersection(client["grants"])
            desktop = "review" in grants
            resumed = {"resume", "sessions"} <= grants
            if not desktop and not resumed:
                return []
            if desktop and identifier is None:
                db.execute("INSERT OR REPLACE INTO review_presence VALUES(?,?)", (client["id"], now))
            if identifier is not None:
                # A receipt lookup can race the periodic expiry sweep.
                db.execute(
                    """UPDATE reviews SET state='expired',updated=?,payload=NULL,reply=NULL
                       WHERE id=? AND owner=? AND state IN ('pending','sent')
                       AND (expires<=? OR heartbeat<?)""",
                    (now, identifier, client["id"], now, now - LEASE),
                )
            rows = db.execute(
                """SELECT * FROM reviews WHERE owner=? AND
              (? IS NULL OR id=?) AND ((? AND grant_name='review') OR (? AND grant_name='resume')) AND
              ((state IN ('pending','sent') AND expires>? AND heartbeat>=?) OR
              (? AND state NOT IN ('pending','sent'))) ORDER BY (state='pending') DESC,updated DESC LIMIT 80""",
                (client["id"], identifier, identifier, desktop, resumed, now, now - LEASE, history),
            ).fetchall()
            return [
                dict(
                    **{
                        k: r[k]
                        for k in (
                            "id",
                            "project",
                            "tool",
                            "job",
                            "ref",
                            "created",
                            "updated",
                            "expires",
                            "state",
                            "decision",
                        )
                    },
                    **(
                        json.loads(r["payload"])
                        if r["payload"]
                        else dict(kind=r["kind"], title="", detail="", questions=[])
                    ),
                )
                for r in rows
                if r["project"] in self.settings.projects
                and (r["state"] not in LIVE or self.authorized_row(db, r))
            ]

    def respond(self, client, identifier, reply: Reply):
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            now = time.time()
            row = db.execute(
                "SELECT * FROM reviews WHERE id=? AND owner=?", (identifier, client["id"])
            ).fetchone()
            if not row or row["grant_name"] not in client["grants"]:
                raise HTTPException(404, "review_missing")
            if row["state"] != "pending" or row["expires"] <= now or row["heartbeat"] < now - LEASE:
                raise HTTPException(409, "review_closed")
            if not self.authorized_row(db, row):
                raise HTTPException(409, "review_closed")
            if not reply.valid_for(Prompt.model_validate_json(row["payload"])):
                raise HTTPException(422, "invalid_answer")
            db.execute(
                """UPDATE reviews SET reply=?,decision=?,state='sent',updated=?,payload=NULL
                          WHERE id=?""",
                (reply.model_dump_json(), reply.action, now, identifier),
            )
        return {"state": "sent"}

    def poll(self, identifier):
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            now = time.time()
            row = db.execute("SELECT * FROM reviews WHERE id=?", (identifier,)).fetchone()
            if not row or row["state"] not in LIVE:
                return Reply(action="deny")
            if row["expires"] <= now or row["heartbeat"] < now - LEASE:
                self._finish(db, identifier, "expired")
                return Reply(action="deny")
            if not self.authorized_row(db, row):
                self._finish(db, identifier, "cancelled")
                return Reply(action="deny")
            if row["state"] == "sent":
                self._finish(db, identifier, "received")
                return Reply.model_validate_json(row["reply"])
            if row["heartbeat"] < now - 2:
                db.execute("UPDATE reviews SET heartbeat=? WHERE id=?", (now, identifier))
        return None

    async def ask(self, owner, project, tool, prompt, *, job=None, ref=None, timeout=300, online=False):
        identifier = self.create(owner, project, tool, prompt, job=job, ref=ref, timeout=timeout)
        try:
            while True:
                answer = self.poll(identifier)
                if answer is not None:
                    return answer
                if online and not self.present(owner):
                    return None
                await asyncio.sleep(0.25)
        finally:
            self.cancel(identifier)


@router.get("/api/reviews")
def reviews(
    request: Request, history: bool = False, identifier: UUID | None = None, client=Depends(authenticated)
):
    if not {"review", "resume"}.intersection(client["grants"]):
        raise HTTPException(403, "not_granted")
    return request.app.state.reviews.items(client, history, str(identifier) if identifier else None)


@router.post("/api/reviews/{identifier}/reply")
def respond(identifier: UUID, body: Reply, request: Request, client=Depends(authenticated)):
    return request.app.state.reviews.respond(client, str(identifier), body)
