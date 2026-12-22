"""Pinned TLS enrollment and individually revocable clients."""

import datetime as dt
import hashlib
import ipaddress
import json
import secrets
import sqlite3
import time
from contextlib import contextmanager
from pathlib import Path

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.hazmat.primitives.asymmetric import ec
from cryptography.x509.oid import ExtendedKeyUsageOID, NameOID

from .config import Settings, ensure_private

CAPABILITIES = {
    "chat",
    "sessions",
    "replies",
    "resume",
    "review",
    "files",
    "upload",
    "terminal",
    "screen",
    "skydive",
    "preview",
    "monitor",
}


def certificate(home: Path, config: Settings):
    """Generate a unique leaf certificate once. Renew via explicit local re-pairing."""
    ensure_private(home)
    key_path = home / "identity.key"
    cert_path = home / "identity.pem"
    addresses = [ipaddress.ip_address(config.address)]
    if config.via_host:
        addresses.append(ipaddress.ip_address(config.via_host))
    if not cert_path.exists() and not key_path.exists():
        now = dt.datetime.now(dt.timezone.utc)
        key = ec.generate_private_key(ec.SECP256R1())
        name = x509.Name([x509.NameAttribute(NameOID.COMMON_NAME, config.id)])
        cert = (
            x509.CertificateBuilder()
            .subject_name(name)
            .issuer_name(name)
            .public_key(key.public_key())
            .serial_number(x509.random_serial_number())
            .not_valid_before(now - dt.timedelta(minutes=5))
            .not_valid_after(now + dt.timedelta(days=365))
            .add_extension(x509.SubjectAlternativeName([x509.IPAddress(ip) for ip in addresses]), False)
            .add_extension(x509.BasicConstraints(ca=False, path_length=None), True)
            .add_extension(x509.ExtendedKeyUsage([ExtendedKeyUsageOID.SERVER_AUTH]), False)
            .sign(key, hashes.SHA256())
        )
        with key_path.open("xb") as file:
            key_path.chmod(0o600)
            file.write(
                key.private_bytes(
                    serialization.Encoding.PEM,
                    serialization.PrivateFormat.PKCS8,
                    serialization.NoEncryption(),
                )
            )
        with cert_path.open("xb") as file:
            file.write(cert.public_bytes(serialization.Encoding.PEM))
    return existing_certificate(home, config)


def existing_certificate(home: Path, config: Settings):
    """Inspect an existing identity without creating a replacement."""
    cert_path = home / "identity.pem"
    addresses = [ipaddress.ip_address(config.address)]
    if config.via_host:
        addresses.append(ipaddress.ip_address(config.via_host))
    cert = x509.load_pem_x509_certificate(cert_path.read_bytes())
    names = cert.subject.get_attributes_for_oid(NameOID.COMMON_NAME)
    if len(names) != 1 or names[0].value != config.id:
        raise ValueError("Device certificate does not belong to this configuration")
    sans = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
    if not set(addresses).issubset(sans.get_values_for_type(x509.IPAddress)):
        raise ValueError("Device address changed. Renew the certificate and pair again.")
    return cert.fingerprint(hashes.SHA256()).hex()


def digest(value: str):
    return hashlib.sha256(value.encode()).hexdigest()


class Store:
    def __init__(self, home: Path):
        ensure_private(home)
        self.home = home
        self.path = home / "workspace.sqlite"
        with self.db() as db:
            db.executescript("""
                PRAGMA journal_mode=WAL;
                CREATE TABLE IF NOT EXISTS invites (
                    hash TEXT PRIMARY KEY, expires INTEGER, grants TEXT NOT NULL
                );
                CREATE TABLE IF NOT EXISTS clients (
                    id TEXT PRIMARY KEY, name TEXT NOT NULL, hash TEXT UNIQUE,
                    grants TEXT NOT NULL, created INTEGER, revoked INTEGER
                );
            """)

    @contextmanager
    def db(self):
        conn = sqlite3.connect(self.path, timeout=5)
        conn.row_factory = sqlite3.Row
        try:
            with conn:
                yield conn
        finally:
            conn.close()

    def invite(self, config, grants, ttl=300):
        grants = sorted(set(grants))
        if not set(grants) <= CAPABILITIES:
            raise ValueError("Unknown capability")
        if "skydive" in grants and "screen" not in grants:
            raise ValueError("Desktop work requires screen viewing")
        if "replies" in grants and "sessions" not in grants:
            raise ValueError("Reading session replies requires discovery")
        if "resume" in grants and "sessions" not in grants:
            raise ValueError("Resuming sessions requires discovery")
        pin = certificate(self.home, config)
        code = secrets.token_urlsafe(32)
        now = int(time.time())
        with self.db() as db:
            db.execute("DELETE FROM invites WHERE expires <= ?", (now,))
            db.execute(
                "INSERT INTO invites VALUES(?,?,?)",
                (digest(code), now + ttl, json.dumps(grants)),
            )
        return dict(
            version=1, endpoint=config.endpoint, pin=pin, code=code, name=config.name, grants=grants
        )

    def enroll(self, code, name):
        token = secrets.token_urlsafe(32)
        client = secrets.token_hex(12)
        now = int(time.time())
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            row = db.execute(
                "SELECT grants FROM invites WHERE hash=? AND expires>?", (digest(code), now)
            ).fetchone()
            if not row:
                return None
            db.execute("DELETE FROM invites WHERE hash=?", (digest(code),))
            db.execute(
                "INSERT INTO clients VALUES (?,?,?,?,?,NULL)",
                (client, name, digest(token), row["grants"], now),
            )
        return dict(id=client, token=token, grants=json.loads(row["grants"]))

    def authenticate(self, authorization):
        if not authorization or not authorization.startswith("Bearer "):
            return None
        with self.db() as db:
            row = db.execute(
                "SELECT id, grants FROM clients WHERE hash=? AND revoked IS NULL",
                (digest(authorization[7:]),),
            ).fetchone()
        if row:
            return dict(id=row["id"], grants=json.loads(row["grants"]))
        return None

    def revoke(self, client):
        with self.db() as db:
            return db.execute(
                "UPDATE clients SET revoked=?, hash=NULL WHERE id=? AND revoked IS NULL",
                (int(time.time()), client),
            ).rowcount

    def clients(self):
        with self.db() as db:
            return [
                {**dict(row), "grants": json.loads(row["grants"])}
                for row in db.execute(
                    "SELECT id,name,created,grants FROM clients WHERE revoked IS NULL ORDER BY created"
                )
            ]

    @staticmethod
    def validate_grants(grants):
        if not grants <= CAPABILITIES:
            raise ValueError("Unknown capability")
        if any(
            action in grants and prerequisite not in grants
            for action, prerequisite in [
                ("resume", "sessions"),
                ("replies", "sessions"),
                ("upload", "files"),
                ("skydive", "screen"),
            ]
        ):
            raise ValueError("Missing capability dependency")

    def set_grants(self, client, grants, *, expected=None):
        """Local operator action. A phone never receives the authority to change its own grants."""
        grants = set(grants)
        self.validate_grants(grants)
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            if expected is not None:
                current = db.execute(
                    "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (client,)
                ).fetchone()
                if not current or set(json.loads(current["grants"])) != set(expected):
                    return False
            return bool(
                db.execute(
                    "UPDATE clients SET grants=? WHERE id=? AND revoked IS NULL",
                    (json.dumps(sorted(grants)), client),
                ).rowcount
            )
