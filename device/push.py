"""Optional APNs delivery for pending decisions. The device API remains the source of truth."""

import asyncio
import contextlib
import json
import logging
import os
import sqlite3
import stat
import time
from dataclasses import dataclass
from typing import Literal

import httpx
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.hazmat.primitives.serialization import load_pem_private_key
from fastapi import APIRouter, Depends, HTTPException, Request, Response
from pydantic import BaseModel, ConfigDict, Field

from .access import authenticated, capabilities
from .bark import Bark
from .reviews import LEASE

router = APIRouter()
log = logging.getLogger(__name__)
GRANTS = {"chat", "resume", "review"}
REGISTRATION_TTL = 7 * 86400


class HidePushSecrets(logging.Filter):
    def filter(self, record):
        message = record.getMessage()
        return not any(marker in message for marker in ("/3/device/", "push.apple.com", "bearer eyJ"))


def protect_logs():
    for name in ("httpx", "httpcore.http2", "httpcore.connection"):
        logger = logging.getLogger(name)
        if not any(isinstance(item, HidePushSecrets) for item in logger.filters):
            logger.addFilter(HidePushSecrets())


class Subscription(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    token: str = Field(pattern=r"^(?:[a-f0-9]{2}){16,256}$", repr=False)
    environment: Literal["development", "production"]


@dataclass(frozen=True, repr=False)
class Alert:
    owner: str
    kind: str
    item: str
    question: bool
    expires: float
    token: str
    attempts: int
    transport: str = "apns"
    plan: str | None = None
    phase: str | None = None

    @property
    def destination(self):
        # Delivery and suppression use the occurrence ID, taps reopen the stable plan.
        return self.plan or self.item

    @property
    def route(self):
        return f"workspace.{self.owner}.{self.kind}.{self.destination}"

    def payload(self):
        title = "助手有问题想问你" if self.question else "助手需要你的授权"
        if self.kind == "job":
            title = "助手等你确认任务"
        return {
            "aps": {
                "alert": {"title": title, "body": "打开助手查看并处理"},
                "sound": "default",
                "thread-id": f"workspace.{self.owner}",
            },
            "workspace": self.route,
        }


class Provider:
    def __init__(self, settings):
        import h2  # noqa: F401 - fail early if the optional HTTP/2 support isn't installed
        import jwt

        self.jwt = jwt
        protect_logs()
        self.settings = settings
        path = settings.key
        metadata = path.lstat()
        if not path.is_absolute() or not stat.S_ISREG(metadata.st_mode) or metadata.st_size > 8192:
            raise ValueError("invalid_key")
        if os.name == "posix" and (metadata.st_uid != os.getuid() or metadata.st_mode & 0o077):
            raise ValueError("insecure_key")
        self.signer = load_pem_private_key(path.read_bytes(), password=None)
        if not isinstance(self.signer, ec.EllipticCurvePrivateKey) or not isinstance(
            self.signer.curve, ec.SECP256R1
        ):
            raise ValueError("invalid_key_type")
        self.endpoint = (
            "https://api.push.apple.com"
            if settings.environment == "production"
            else "https://api.sandbox.push.apple.com"
        )
        self.bearer = None
        self.issued = 0

    def authorization(self, now):
        if self.bearer is None or not (self.issued <= now < self.issued + 50 * 60):
            self.bearer = self.jwt.encode(
                {"iss": self.settings.team_id, "iat": int(now)},
                self.signer,
                algorithm="ES256",
                headers={"kid": self.settings.key_id},
            )
            self.issued = now
        return "bearer " + self.bearer

    async def send(self, client, alert):
        now = time.time()
        if alert.expires <= now:
            return "closed"
        try:
            response = await client.post(
                f"{self.endpoint}/3/device/{alert.token}",
                headers={
                    "authorization": self.authorization(now),
                    "apns-push-type": "alert",
                    "apns-topic": self.settings.topic,
                    "apns-priority": "10",
                    "apns-expiration": str(int(alert.expires)),
                    "apns-collapse-id": alert.owner + "-" + alert.item.replace("-", ""),
                },
                json=alert.payload(),
            )
        except httpx.HTTPError:
            return "retry"
        if response.status_code == 200:
            return "sent"
        reason = None
        with contextlib.suppress(ValueError, AttributeError):
            reason = response.json().get("reason")
        if response.status_code == 410 or reason in (
            "BadDeviceToken",
            "DeviceTokenNotForTopic",
            "Unregistered",
        ):
            return "unregistered"
        if response.status_code == 429 or response.status_code >= 500:
            return "retry"
        return "rejected"


class PushRelay:
    """Only registered, active phones with the exact original grant receive a generic alert."""

    def __init__(self, store, settings, reviews):
        self.db = store.db
        self.settings = settings
        self.reviews = reviews
        self.provider = None
        if settings.push:
            try:
                self.provider = Provider(settings.push)
            except (OSError, ValueError, TypeError, ImportError):
                log.error("APNs disabled. Check the signing key and optional provider dependencies.")
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS push_targets(
                    owner TEXT PRIMARY KEY, token TEXT NOT NULL UNIQUE,
                    environment TEXT NOT NULL, topic TEXT NOT NULL,
                    since REAL NOT NULL, expires REAL NOT NULL, paused_until REAL NOT NULL
                );
                CREATE TABLE IF NOT EXISTS push_attempts(
                    owner TEXT NOT NULL, kind TEXT NOT NULL, item TEXT NOT NULL,
                    attempts INTEGER NOT NULL, next_try REAL NOT NULL, expires REAL NOT NULL,
                    PRIMARY KEY(owner,kind,item)
                );
                CREATE TRIGGER IF NOT EXISTS push_client_revocation AFTER UPDATE OF revoked ON clients
                WHEN NEW.revoked IS NOT NULL BEGIN
                    DELETE FROM push_targets WHERE owner=NEW.id;
                END;
                CREATE TRIGGER IF NOT EXISTS push_target_cleanup AFTER DELETE ON push_targets BEGIN
                    DELETE FROM push_attempts WHERE owner=OLD.owner;
                    DELETE FROM review_push_presence WHERE owner=OLD.owner;
                END;
            """)
            db.execute("DELETE FROM review_push_presence")
            if not settings.push:
                db.execute("DELETE FROM push_targets WHERE environment!='bark'")
            else:
                db.execute(
                    "DELETE FROM push_targets WHERE environment!='bark' AND (environment!=? OR topic!=? OR expires<=?)",
                    (settings.push.environment, settings.push.topic, time.time()),
                )
        self.bark = Bark(store, settings)

    def confirm_bark(self, client, body):
        result = self.bark.confirm(client, body)
        self.renew()
        return result

    def status(self, client):
        extra = self.bark.status(client)
        if not self.provider or not GRANTS.intersection(client["grants"]):
            return extra
        with self.db() as db:
            active = db.execute(
                "SELECT 1 FROM push_targets WHERE owner=? AND environment!='bark' AND expires>?",
                (client["id"], time.time()),
            ).fetchone()
        return {
            **extra,
            "pushEnvironment": self.settings.push.environment,
            "pushSubscribed": bool(active),
        }

    def subscribe(self, client, subscription):
        if not self.provider or self.settings.push.environment != subscription.environment:
            raise HTTPException(409, "push_unavailable")
        now = time.time()
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute(
                "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (client["id"],)
            ).fetchone()
            if not row or not GRANTS.intersection(client["grants"], json.loads(row[0])):
                raise HTTPException(403, "not_granted")
            if db.execute(
                "SELECT 1 FROM push_targets WHERE owner=? AND environment='bark' AND expires>?",
                (client["id"], now),
            ).fetchone():
                raise HTTPException(409, "push_conflict")
            try:
                db.execute(
                    """INSERT INTO push_targets VALUES(?,?,?,?,?,?,0)
                       ON CONFLICT(owner) DO UPDATE SET
                       token=excluded.token, environment=excluded.environment, topic=excluded.topic,
                       expires=excluded.expires, paused_until=0,
                       since=CASE WHEN token=excluded.token AND expires>? THEN since ELSE excluded.since END""",
                    (
                        client["id"],
                        subscription.token,
                        subscription.environment,
                        self.settings.push.topic,
                        now,
                        now + REGISTRATION_TTL,
                        now,
                    ),
                )
            except sqlite3.IntegrityError:
                raise HTTPException(409, "push_unavailable") from None
        return {"registered": True}

    def unsubscribe(self, owner):
        with self.db() as db:
            db.execute("DELETE FROM push_targets WHERE owner=? AND environment!='bark'", (owner,))

    def renew(self):
        now = time.time()
        allowed = capabilities(self.settings)
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            db.execute("DELETE FROM push_targets WHERE expires<=?", (now,))
            db.execute("DELETE FROM push_attempts WHERE expires<=?", (now,))
            db.execute("DELETE FROM bark_pending WHERE expires<=?", (now,))
            db.execute("DELETE FROM review_push_presence")
            if not self.provider and not self.bark.secret:
                return
            for target in db.execute(
                """SELECT owner,grants,environment FROM push_targets JOIN clients ON owner=clients.id
                   WHERE revoked IS NULL AND paused_until<=?""",
                (now,),
            ).fetchall():
                actual = allowed.intersection(json.loads(target["grants"]))
                if not actual.intersection(GRANTS):
                    db.execute("DELETE FROM push_targets WHERE owner=?", (target["owner"],))
                elif "review" in actual and (target["environment"] == "bark" or self.provider):
                    db.execute("INSERT INTO review_push_presence VALUES(?,?)", (target["owner"], now))

    def next_alert(self):
        if not self.provider and not self.bark.secret:
            return None
        now = time.time()
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            rows = db.execute(
                """WITH pending AS (
                       SELECT owner,id,'review' AS category,kind='question' AS question,created,expires,
                              grant_name,project,job,NULL AS plan,NULL AS phase FROM reviews
                       WHERE state='pending' AND expires>? AND heartbeat>=?
                       UNION ALL
                       SELECT owner,id,'job',0,created,created+300,action,project,NULL,NULL,NULL
                           FROM jobs WHERE state='waiting' AND created>?
                       UNION ALL
                       SELECT j.owner,j.id,'result',0,j.updated,j.updated+300,j.action,j.project,NULL,NULL,NULL
                           FROM bark_results r JOIN jobs j ON j.owner=r.owner
                           LEFT JOIN job_outputs o ON o.owner=j.owner AND o.item=j.id
                           WHERE j.updated>=r.since AND j.updated>?
                             AND j.state IN ('completed','failed','interrupted')
                             AND (r.mode='all' OR (r.mode='important' AND
                                 (j.state!='completed' OR o.state IN ('ready','partial','unavailable'))))
                       UNION ALL
                       SELECT b.owner,e.id,'plan',0,e.created,e.created+300,'chat',NULL,NULL,e.plan,e.kind
                           FROM plan_notices e JOIN plans b ON b.id=e.plan
                           JOIN bark_plans r ON r.owner=b.owner
                           WHERE e.created>=r.since AND e.created>?
                             AND (r.mode='all' OR (r.mode='important' AND e.kind!='completed'))
                             AND ((e.kind='attention' AND b.phase='running' AND b.expires>?)
                                  OR (e.kind=b.phase AND b.phase IN ('completed','expired')))
                   )
                   SELECT p.*,t.token,t.environment,c.grants,COALESCE(a.attempts,0) AS attempts
                   FROM pending p JOIN push_targets t ON p.owner=t.owner
                   JOIN clients c ON p.owner=c.id
                   LEFT JOIN push_attempts a ON a.owner=p.owner AND a.kind=p.category AND a.item=p.id
                   WHERE c.revoked IS NULL AND t.expires>? AND t.paused_until<=? AND p.created>=t.since
                         AND (a.item IS NULL OR (a.attempts<4 AND a.next_try<=?))
                   ORDER BY p.category IN ('result','plan'),p.expires""",
                (now, now - LEASE, now - 300, now - 300, now - 300, now, now, now, now),
            )
            for row in rows:
                bark = row["environment"] == "bark"
                if not (self.bark.secret if bark else self.provider):
                    continue
                if row["category"] == "result":
                    if not bark or (
                        row["grant_name"] == "resume" and row["project"] not in self.settings.projects
                    ):
                        continue
                if row["category"] == "plan" and (not bark or not self.bark.coordinates):
                    continue
                if bark and now - row["created"] < (8 if row["category"] in {"result", "plan"} else 4):
                    continue
                if row["category"] == "review":
                    if not self.reviews.authorized(
                        db, row["owner"], row["grant_name"], row["project"], row["job"]
                    ):
                        continue
                elif row["grant_name"] not in capabilities(self.settings).intersection(
                    json.loads(row["grants"])
                ):
                    continue
                alert = Alert(
                    row["owner"],
                    row["category"],
                    row["id"],
                    bool(row["question"]),
                    row["expires"],
                    row["token"],
                    row["attempts"] + 1,
                    "bark" if bark else "apns",
                    row["plan"],
                    row["phase"],
                )
                # A short lease lets a restarted process retry a send interrupted mid-flight.
                db.execute(
                    "INSERT OR REPLACE INTO push_attempts VALUES(?,?,?,?,?,?)",
                    (alert.owner, alert.kind, alert.item, alert.attempts, now + 15, alert.expires),
                )
                return alert
        return None

    def finish(self, alert, outcome):
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            owner = (alert.owner, alert.token)
            if not db.execute("SELECT 1 FROM push_targets WHERE owner=? AND token=?", owner).fetchone():
                return
            if outcome == "unregistered":
                db.execute("DELETE FROM push_targets WHERE owner=? AND token=?", owner)
                return
            retry = outcome == "retry" and alert.attempts < 4
            next_try = time.time() + 2**alert.attempts if retry else alert.expires
            db.execute(
                """UPDATE push_attempts SET next_try=? WHERE owner=? AND kind=? AND item=?
                          AND attempts=?""",
                (next_try, alert.owner, alert.kind, alert.item, alert.attempts),
            )
            if outcome == "rejected" or (outcome == "retry" and not retry):
                db.execute(
                    "UPDATE push_targets SET paused_until=? WHERE owner=?",
                    (time.time() + 120, alert.owner),
                )
                db.execute("DELETE FROM review_push_presence WHERE owner=?", (alert.owner,))
                log.warning(
                    "A notification could not be delivered. Temporarily pausing this subscription."
                )

    async def run(self):
        if not self.provider and not self.bark.secret:
            return
        async with contextlib.AsyncExitStack() as stack:
            client = (
                await stack.enter_async_context(
                    httpx.AsyncClient(
                        http1=False, http2=True, trust_env=False, follow_redirects=False, timeout=5
                    )
                )
                if self.provider
                else None
            )
            bark_client = (
                await stack.enter_async_context(
                    httpx.AsyncClient(trust_env=False, follow_redirects=False, timeout=5)
                )
                if self.bark.secret
                else None
            )
            next_renewal = 0
            while True:
                try:
                    if time.monotonic() >= next_renewal:
                        await asyncio.to_thread(self.renew)
                        next_renewal = time.monotonic() + 4
                    alert = await asyncio.to_thread(self.next_alert)
                    if not alert:
                        await asyncio.sleep(1)
                        continue
                    if alert.transport == "bark":
                        result = await self.bark.send(bark_client, alert)
                    else:
                        result = await self.provider.send(client, alert)
                    await asyncio.to_thread(self.finish, alert, result)
                except (sqlite3.Error, OSError, ValueError, httpx.HTTPError):
                    log.warning("Notification provider is temporarily unavailable.")
                    await asyncio.sleep(3)


@router.post("/api/notifications")
def register(body: Subscription, request: Request, client=Depends(authenticated)):
    return request.app.state.push.subscribe(client, body)


@router.delete("/api/notifications", status_code=204)
def unregister(request: Request, client=Depends(authenticated)):
    request.app.state.push.unsubscribe(client["id"])
    return Response(status_code=204)
