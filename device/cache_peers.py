"""An operator-maintained allowlist. No remotely supplied address becomes an endpoint."""

import hashlib
import ipaddress
import ssl
import time
from http.client import HTTPSConnection
from urllib.parse import urlsplit

from cryptography import x509
from cryptography.hazmat.primitives import hashes, serialization
from cryptography.x509.oid import NameOID
from pydantic import BaseModel, ConfigDict, Field, model_validator

from .cache import NODE


class CachePeer(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True)
    id: str = Field(pattern=NODE)
    address: str
    port: int = Field(ge=1024, le=65535)
    certificate: str = Field(max_length=4096)

    @model_validator(mode="after")
    def check(self):
        address = ipaddress.IPv4Address(self.address)
        if str(address) != self.address or (
            self.address != "127.0.0.1" and address not in ipaddress.IPv4Network("100.64.0.0/10")
        ):
            raise ValueError("Expected a loopback or tailnet address")
        cert = x509.load_pem_x509_certificate(self.certificate.encode())
        if cert.public_bytes(serialization.Encoding.PEM).decode() != self.certificate:
            raise ValueError("Expected a single Workspace certificate")
        names = cert.subject.get_attributes_for_oid(NameOID.COMMON_NAME)
        if len(names) != 1 or names[0].value != self.id:
            raise ValueError("Identity mismatch")
        try:
            ips = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
            if address not in ips.get_values_for_type(x509.IPAddress):
                raise ValueError("Address mismatch")
            if cert.extensions.get_extension_for_class(x509.BasicConstraints).value.ca:
                raise ValueError("Expected an end entity")
        except x509.ExtensionNotFound as exc:
            raise ValueError("Incomplete certificate") from exc
        if (
            not cert.not_valid_before_utc.timestamp()
            <= time.time()
            < cert.not_valid_after_utc.timestamp()
        ):
            raise ValueError("Certificate expired or not yet valid")
        return self

    @property
    def pin(self):
        return (
            x509.load_pem_x509_certificate(self.certificate.encode()).fingerprint(hashes.SHA256()).hex()
        )

    @property
    def marker(self):
        # Clients see only opaque identifiers for known machines. They must also have paired the receiver.
        return hashlib.sha256((self.id + "." + self.pin).encode()).hexdigest()

    @classmethod
    def describe(cls, home, settings):
        if settings.role not in ("host", "secondary"):
            raise ValueError("Only a secondary node can be a cache receiver")
        return cls(
            id=settings.id,
            address=urlsplit(settings.endpoint).hostname,
            port=settings.port,
            certificate=(home / "identity.pem").read_text(),
        )

    def connect(self):
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        context.load_verify_locations(cadata=self.certificate)
        connection = HTTPSConnection(self.address, self.port, timeout=10, context=context)
        try:
            connection.connect()
            if hashlib.sha256(connection.sock.getpeercert(binary_form=True)).hexdigest() != self.pin:
                raise ssl.SSLError("Unexpected receiver identity")
            return connection
        except BaseException:
            connection.close()
            raise


class Peers:
    def __init__(self, store, settings):
        self.db = store.db
        self.settings = settings
        with self.db() as db:
            db.execute(
                "CREATE TABLE IF NOT EXISTS cache_peers(id TEXT PRIMARY KEY, profile TEXT NOT NULL)"
            )

    def suitable(self, peer):
        if peer.id == self.settings.id:
            return False
        if peer.address == "127.0.0.1":
            return self.settings.address == "127.0.0.1" and not self.settings.via_host
        return True

    def trust(self, peer):
        with self.db() as db:
            db.execute("BEGIN IMMEDIATE")
            self.trust_in(db, peer)

    def trust_in(self, db, peer):
        if not self.suitable(peer):
            raise ValueError("Cannot relay to this node")
        previous = db.execute("SELECT profile FROM cache_peers WHERE id=?", (peer.id,)).fetchone()
        if previous:
            if previous["profile"] != peer.model_dump_json():
                raise ValueError("Forget the former identity first")
            return
        if db.execute("SELECT count(*) FROM cache_peers").fetchone()[0] >= 32:
            raise ValueError("Cache destination limit reached")
        db.execute("INSERT INTO cache_peers VALUES(?,?)", (peer.id, peer.model_dump_json()))

    def remove(self, identifier):
        with self.db() as db:
            return db.execute("DELETE FROM cache_peers WHERE id=?", (identifier,)).rowcount

    def all(self):
        with self.db() as db:
            profiles = db.execute("SELECT id,profile FROM cache_peers").fetchall()
        active = {}
        for identifier, profile in profiles:
            try:
                peer = CachePeer.model_validate_json(profile)
            except ValueError:
                continue
            if peer.id == identifier and self.suitable(peer):
                active[peer.marker] = peer
        return active
