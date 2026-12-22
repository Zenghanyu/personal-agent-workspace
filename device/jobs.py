"""Durable requests. The client's UUID is the idempotency key, not a retry signal."""

import hashlib
import json
import sqlite3
import time

from fastapi import HTTPException

from .reviews import PRIVATE

ACTIVE = ("waiting", "queued", "running")
FINAL = ("completed", "failed", "cancelled", "interrupted")


def task_actions(grants):
    actions = {"chat", "resume"}.intersection(grants)
    if "sessions" not in grants:
        actions.discard("resume")
    return actions


def current_actions(db, owner):
    row = db.execute("SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (owner,)).fetchone()
    return task_actions(json.loads(row[0])) if row else set()


def visible_actions(db, client):
    # The authenticated snapshot also carries the service's runtime capabilities.
    return task_actions(client["grants"]) & current_actions(db, client["id"])


def public(row, include_text=True):
    data = dict(row)
    for key in ("owner", "fingerprint", "snapshot"):
        data.pop(key, None)
    if not include_text:
        data["prompt"] = data["prompt"][:128]
        data["result"] = data["result"][:128] if data["result"] else None
    return data


def digest(body):
    payload = json.dumps(body, sort_keys=True, separators=(",", ":"))
    return hashlib.sha256(payload.encode()).hexdigest()


class Jobs:
    def __init__(self, store, profiles=None):
        self.db = store.db
        self.profiles = profiles
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS jobs (
                    owner TEXT NOT NULL,
                    id TEXT NOT NULL,
                    fingerprint TEXT NOT NULL,
                    thread TEXT NOT NULL,
                    prompt TEXT NOT NULL,
                    action TEXT NOT NULL,
                    ref TEXT,
                    project TEXT,
                    mode TEXT NOT NULL,
                    snapshot REAL,
                    state TEXT NOT NULL,
                    created REAL NOT NULL,
                    updated REAL NOT NULL,
                    started REAL,
                    result TEXT,
                    error TEXT,
                    tokens INTEGER,
                    PRIMARY KEY(owner,id)
                );
                CREATE UNIQUE INDEX IF NOT EXISTS thread_writer ON jobs(owner,thread)
                  WHERE state IN ('waiting','queued','running');
                CREATE UNIQUE INDEX IF NOT EXISTS session_writer ON jobs(ref)
                  WHERE ref IS NOT NULL AND state IN ('waiting','queued','running');
                CREATE INDEX IF NOT EXISTS mobile_history ON jobs(owner,updated);
                CREATE TABLE IF NOT EXISTS reserved_jobs(
                    owner TEXT NOT NULL, item TEXT NOT NULL, step TEXT NOT NULL,
                    PRIMARY KEY(owner,item)
                );
                CREATE INDEX IF NOT EXISTS reserved_step ON reserved_jobs(step);
                CREATE TABLE IF NOT EXISTS events (
                    seq INTEGER PRIMARY KEY AUTOINCREMENT,
                    owner TEXT NOT NULL, item TEXT NOT NULL,
                    kind TEXT NOT NULL, timestamp REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS job_steps (
                    owner TEXT NOT NULL, item TEXT NOT NULL, seq INTEGER NOT NULL,
                    timestamp REAL NOT NULL, kind TEXT NOT NULL, detail TEXT,
                    PRIMARY KEY(owner,item,seq)
                );
                CREATE INDEX IF NOT EXISTS event_history ON events(owner,seq);
                CREATE TABLE IF NOT EXISTS job_outputs (
                    owner TEXT NOT NULL, item TEXT NOT NULL, state TEXT NOT NULL,
                    PRIMARY KEY(owner,item)
                );
                -- Revocation may come from a different process, then be undone
                -- before the worker next polls. Retire unstarted work atomically.
                CREATE TRIGGER IF NOT EXISTS cancel_unstarted_jobs_on_grant_loss
                AFTER UPDATE OF grants,revoked ON clients
                WHEN NEW.revoked IS NOT NULL OR OLD.grants!=NEW.grants BEGIN
                    UPDATE jobs SET state='cancelled',error='withdrawn_before_start',
                        updated=(julianday('now')-2440587.5)*86400
                    WHERE owner=NEW.id AND state IN ('waiting','queued') AND (
                        NEW.revoked IS NOT NULL OR
                        (action='chat' AND instr(NEW.grants,'"chat"')=0) OR
                        (action='resume' AND (instr(NEW.grants,'"resume"')=0 OR
                                             instr(NEW.grants,'"sessions"')=0))
                    );
                END;
                CREATE TRIGGER IF NOT EXISTS record_withdrawn_job
                AFTER UPDATE OF state ON jobs
                WHEN OLD.state IN ('waiting','queued') AND NEW.state='cancelled'
                     AND NEW.error='withdrawn_before_start' BEGIN
                    INSERT INTO events(owner,item,kind,timestamp)
                        VALUES(NEW.owner,NEW.id,NEW.state,NEW.updated);
                END;
            """)

    @staticmethod
    def event(db, owner, item, kind):
        db.execute(
            "INSERT INTO events(owner,item,kind,timestamp) VALUES(?,?,?,?)",
            (owner, item, kind, time.time()),
        )

    def get(self, owner, identifier):
        with self.db() as db:
            row = db.execute("SELECT * FROM jobs WHERE owner=? AND id=?", (owner, identifier)).fetchone()
            if row is not None:
                result = dict(row)
                self.attach_steps(db, owner, [result])
                self.attach_outputs(db, owner, [result])
                return result
        raise HTTPException(404, "task_not_found")

    def check_access(self, client, job):
        with self.db() as db:
            if job["owner"] != client["id"] or job["action"] not in visible_actions(db, client):
                raise HTTPException(403, "not_granted")
        return job

    def for_client(self, client, identifier):
        return self.check_access(client, self.get(client["id"], identifier))

    def existing(self, owner, body, *, client=None):
        try:
            item = self.get(owner, body["id"])
        except HTTPException as exc:
            if exc.status_code != 404:
                raise
            return None
        if client is not None:
            self.check_access(client, item)
        if item["fingerprint"] != digest(body):
            raise HTTPException(409, "id_already_used")
        return item

    def insert(self, owner, body, plan, session, *, reservation=None, client=None):
        identifier = body["id"]
        now = time.time()
        state = "waiting" if plan["approval"] else "queued"
        try:
            with self.db() as db:
                db.execute("BEGIN IMMEDIATE")
                if client is not None and (
                    owner != client["id"] or plan["action"] not in visible_actions(db, client)
                ):
                    raise HTTPException(403, "not_granted")
                row = db.execute(
                    "SELECT step FROM reserved_jobs WHERE owner=? AND item=?", (owner, identifier)
                ).fetchone()
                if (row[0] if row else None) != reservation:
                    raise HTTPException(409, "id_already_used")
                db.execute(
                    """INSERT INTO jobs(owner,id,fingerprint,thread,prompt,action,ref,project,mode,
                       snapshot,state,created,updated) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?)""",
                    (
                        owner,
                        identifier,
                        digest(body),
                        body["thread"],
                        body["prompt"],
                        plan["action"],
                        plan.get("ref"),
                        session.project if session else body.get("project"),
                        body["mode"],
                        session.updated if session else None,
                        state,
                        now,
                        now,
                    ),
                )
                if body.get("collect") and plan["action"] == "resume":
                    db.execute("INSERT INTO job_outputs VALUES(?,?,'requested')", (owner, identifier))
                if plan["action"] == "chat" and self.profiles is not None:
                    self.profiles.pin(db, owner, identifier, body.get("omitMemory", False))
                self.event(db, owner, identifier, state)
        except sqlite3.IntegrityError as exc:
            previous = self.existing(owner, body, client=client)
            if previous:
                return previous
            raise HTTPException(409, "writer_busy") from exc
        return self.get(owner, identifier)

    def attach_outputs(self, db, owner, items):
        if not items:
            return
        targets = {row["id"]: row for row in items}
        if self.profiles is not None:
            usage = f"""SELECT item FROM chat_usage WHERE owner=? AND omit=1
                    AND item IN ({",".join("?" for _ in targets)})"""
            for row in db.execute(usage, (owner, *targets)):
                targets[row[0]]["omitMemory"] = True
        query = f"""SELECT item,state FROM job_outputs
                    WHERE owner=? AND item IN ({",".join("?" for _ in targets)})"""
        for item, state in db.execute(query, (owner, *targets)):
            targets[item]["output"] = state

    @staticmethod
    def attach_steps(db, owner, items):
        if not items:
            return
        targets = {row["id"]: row for row in items}
        query = f"""SELECT item,kind,timestamp,detail FROM job_steps
                    WHERE owner=? AND item IN ({",".join("?" for _ in targets)}) ORDER BY item,seq"""
        for step in db.execute(query, (owner, *targets)):
            row = dict(step)
            targets[row.pop("item")].setdefault("steps", []).append(row)

    def step(self, owner, identifier, kind, detail=None):
        # Allow only public plans or fixed activity categories. Never keep arguments,
        # permission prompts, user answers, tool results or hidden model messages.
        if kind in {"plan", "approach"}:
            if (
                not isinstance(detail, str)
                or not detail.strip()
                or len(detail) > 480
                or PRIVATE.search(detail)
            ):
                return
            detail = detail.strip()
        elif kind in {"command", "edit", "read", "search", "tool", "question", "permission"}:
            detail = None
        else:
            return
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            last = db.execute(
                """SELECT seq,kind,detail FROM job_steps WHERE owner=? AND item=?
                   ORDER BY seq DESC LIMIT 1""",
                (owner, identifier),
            ).fetchone()
            if last and (last["seq"] >= 24 or (kind, detail) == (last["kind"], last["detail"])):
                return
            db.execute(
                """INSERT INTO job_steps(owner,item,seq,timestamp,kind,detail)
                   SELECT owner,id,?,?,?,? FROM jobs WHERE owner=? AND id=? AND state='running'""",
                ((last["seq"] if last else 0) + 1, time.time(), kind, detail, owner, identifier),
            )

    def progress(self, owner, identifier, message):
        # Only the latest visible assistant text is needed while the worker is running.
        with self.db() as db:
            db.execute(
                """UPDATE jobs SET result=?,updated=?
                         WHERE owner=? AND id=? AND state='running'""",
                (message[-8192:], time.time(), owner, identifier),
            )

    def move(self, owner, identifier, states, target, *, result=None, error=None, tokens=None):
        now = time.time()
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            changed = db.execute(
                f"""UPDATE jobs SET state=?,updated=?,result=?,error=?,tokens=?,
                started=CASE WHEN ?='running' THEN ? ELSE started END
                WHERE owner=? AND id=? AND state IN ({",".join("?" for _ in states)})""",
                (target, now, result, error, tokens, target, now, owner, identifier, *states),
            ).rowcount
            if changed:
                self.event(db, owner, identifier, target)
        return bool(changed)

    def history(self, client, thread, before, limit):
        owner = client["id"]
        with self.db() as db:
            actions = visible_actions(db, client)
            rows = db.execute(
                """SELECT * FROM jobs WHERE owner=? AND (? IS NULL OR thread=?) AND created<?
                   AND ((? AND action='chat') OR (? AND action='resume'))
                   ORDER BY created DESC LIMIT ?""",
                (owner, thread, thread, before, "chat" in actions, "resume" in actions, limit),
            )
            result = [public(r, include_text=thread is not None) for r in rows]
            self.attach_outputs(db, owner, result)
            if thread is not None:
                self.attach_steps(db, owner, result)
            return result

    def events(self, client, after):
        with self.db() as db:
            actions = visible_actions(db, client)
            return [
                dict(r)
                for r in db.execute(
                    """SELECT e.seq,e.item,e.kind,e.timestamp FROM events e
                       JOIN jobs j ON j.owner=e.owner AND j.id=e.item
                       WHERE e.owner=? AND e.seq>?
                       AND ((? AND j.action='chat') OR (? AND j.action='resume'))
                       ORDER BY e.seq LIMIT 250""",
                    (client["id"], after, "chat" in actions, "resume" in actions),
                )
            ]

    def pending(self, owner=None):
        with self.db() as db:
            return [
                dict(r)
                for r in db.execute(
                    """SELECT owner,id,state,action FROM jobs WHERE (? IS NULL OR owner=?)
                   AND state IN ('waiting','queued','running')""",
                    (owner, owner),
                )
            ]

    def allowed(self, owner, action):
        with self.db() as db:
            return action in current_actions(db, owner)
