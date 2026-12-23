"""One opt-in, time-limited recovery record per pairing and receiver slot."""

import json
import time

from fastapi import HTTPException
from pydantic import BaseModel, ConfigDict, Field

from .access import capabilities
from .cache import HEX, RESERVATION
from .private_state import private_cipher


class Transfer(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    target: str = Field(pattern=HEX)
    original: str = Field(pattern=HEX)
    identifier: str = Field(alias="copy", pattern=HEX)
    ticket: str = Field(pattern=HEX, repr=False)
    autoResume: bool = False


class TransferQueue:
    def __init__(self, store, settings):
        self.key = store.home / "transfer.key"
        self.settings = settings
        self.db = store.db
        with self.db() as db:
            db.executescript("""
                CREATE TABLE IF NOT EXISTS pending_transfers(
                    owner TEXT NOT NULL, slot TEXT NOT NULL, peer TEXT NOT NULL,
                    payload BLOB NOT NULL, expires REAL NOT NULL, retry REAL NOT NULL,
                    failures INTEGER NOT NULL DEFAULT 0, PRIMARY KEY(owner,slot)
                );
                CREATE TRIGGER IF NOT EXISTS drop_transfers_on_client_change
                AFTER UPDATE OF grants, revoked, hash ON clients
                WHEN OLD.grants IS NOT NEW.grants OR OLD.revoked IS NOT NEW.revoked OR OLD.hash IS NOT NEW.hash
                BEGIN DELETE FROM pending_transfers WHERE owner=OLD.id; END;
                CREATE TRIGGER IF NOT EXISTS drop_transfers_on_forget
                AFTER DELETE ON cache_peers
                BEGIN DELETE FROM pending_transfers WHERE peer=OLD.id; END;
                CREATE TRIGGER IF NOT EXISTS drop_transfers_on_peer_change
                AFTER UPDATE ON cache_peers
                BEGIN DELETE FROM pending_transfers WHERE peer=OLD.id; END;
            """)

    @staticmethod
    def required(private):
        return {"files", "sessions", "resume"} if private else {"files"}

    def save(self, owner, transfer, peer, file, private):
        now = time.time()
        expires = now + RESERVATION
        body = {
            "owner": owner, "node": self.settings.id, "profile": peer.model_dump_json(),
            "private": private, "version": file.version, "expires": expires,
            "transfer": transfer.model_dump(by_alias=True),
        }
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.authorized(db, owner, peer, private)
            db.execute("DELETE FROM pending_transfers WHERE expires<=?", (now,))
            if db.execute("SELECT count(*) FROM pending_transfers").fetchone()[0] >= 8:
                raise HTTPException(429, "transfer_limit")
            try:
                payload = private_cipher(self.key, create=True).encrypt(json.dumps(body).encode())
            except (OSError, ValueError) as exc:
                raise HTTPException(503, "recovery_unavailable") from exc
            db.execute(
                "INSERT INTO pending_transfers(owner,slot,peer,payload,expires,retry) VALUES(?,?,?,?,?,?)",
                (owner, transfer.identifier, peer.id, payload, expires, now),
            )

    def authorized(self, db, owner, peer, private):
        row = db.execute(
            """SELECT grants FROM clients WHERE id=? AND revoked IS NULL AND hash IS NOT NULL
               AND EXISTS (SELECT 1 FROM cache_peers WHERE id=? AND profile=?)""",
            (owner, peer.id, peer.model_dump_json()),
        ).fetchone()
        grants = set(json.loads(row["grants"])) & capabilities(self.settings) if row else set()
        if not self.required(private).issubset(grants):
            raise HTTPException(403, "permission_denied")
        return {"id": owner, "grants": sorted(grants)}

    def restore(self, row, peers):
        body = json.loads(private_cipher(self.key).decrypt(row["payload"], ttl=RESERVATION))
        transfer = Transfer.model_validate(body["transfer"])
        peer = peers.all().get(transfer.target)
        if (
            not transfer.autoResume or transfer.identifier != row["slot"]
            or body["owner"] != row["owner"] or body["node"] != self.settings.id
            or body["expires"] != row["expires"] or row["expires"] <= time.time()
            or not peer or row["peer"] != peer.id or body["profile"] != peer.model_dump_json()
        ):
            raise HTTPException(403, "permission_denied")
        with self.db() as db:
            client = self.authorized(db, row["owner"], peer, body["private"])
        return client, transfer, tuple(body["version"]), body["private"]

    def find(self, key):
        with self.db() as db:
            return db.execute(
                "SELECT * FROM pending_transfers WHERE owner=? AND slot=? AND expires>?",
                (*key, time.time()),
            ).fetchone()

    def due(self):
        with self.db() as db:
            now = time.time()
            if not db.execute("SELECT 1 FROM pending_transfers LIMIT 1").fetchone():
                return []
            if db.execute("SELECT 1 FROM pending_transfers WHERE expires<=?", (now,)).fetchone():
                db.execute("DELETE FROM pending_transfers WHERE expires<=?", (now,))
            return db.execute(
                "SELECT * FROM pending_transfers WHERE retry<=? ORDER BY retry LIMIT 8", (now,)
            ).fetchall()

    @staticmethod
    def active(db, row):
        return db.execute(
            "SELECT 1 FROM pending_transfers WHERE owner=? AND slot=? AND payload=? AND expires>?",
            (row["owner"], row["slot"], row["payload"], time.time()),
        ).fetchone() is not None

    def finish(self, row, *, retry=False):
        key = (row["owner"], row["slot"], row["payload"])
        with self.db() as db:
            if retry and row["expires"] > time.time():
                delay = (5, 15, 30, 60)[min(3, row["failures"])]
                db.execute(
                    """UPDATE pending_transfers SET retry=?, failures=failures+1
                       WHERE owner=? AND slot=? AND payload=?""",
                    (time.time() + delay, *key),
                )
            else:
                db.execute("DELETE FROM pending_transfers WHERE owner=? AND slot=? AND payload=?", key)
