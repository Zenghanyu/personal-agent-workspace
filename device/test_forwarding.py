"""A real loopback HTTPS receiver, with a separate source identity and file store."""

import os
import socket
import tempfile
import threading
import time
import unittest
from pathlib import Path
from unittest.mock import patch

import httpx
import uvicorn
from fastapi.testclient import TestClient
from pydantic import ValidationError

from device import forwarding
from device.api import create_app
from device.cache_peers import CachePeer
from device.config import Settings
from device.identity import certificate
from device.test_cache import pair
from device.uploads import MAX_PART


@unittest.skipUnless(os.name == "posix", "Private POSIX files")
class RelayTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.local = self.root / "source"
        self.remote = self.root / "receiver"
        listener = socket.socket()
        self.addCleanup(listener.close)
        listener.bind(("127.0.0.1", 0))
        self.origin = Settings(role="primary", directory=self.local / "delivery")
        self.target = Settings(
            role="host", port=listener.getsockname()[1], directory=self.remote / "delivery"
        )
        self.origin.initialize(self.local)
        self.target.initialize(self.remote)
        certificate(self.remote, self.target)
        self.peer = CachePeer.describe(self.remote, self.target)
        self.receiver = create_app(self.remote, self.target)
        self.recipient, self.auth = pair(self.receiver)
        self.node = create_app(self.local, self.origin)
        self.owner, self.reader = pair(self.node, ["files"])
        self.other = pair(self.node, ["files"])[1]
        self.forwarding = self.node.state.forwarding
        self.client = self.enterContext(TestClient(self.node, headers=self.reader))
        self.peers = self.forwarding.peers
        self.peers.trust(self.peer)
        self.source = self.origin.directory / "my document.txt"
        self.data = os.urandom(MAX_PART * 2 + 123)
        self.source.write_bytes(self.data)
        (self.file,) = self.client.get("/api/files").json()
        self.offer = dict(
            source=self.origin.id,
            original=self.file["id"],
            name=self.file["name"],
            size=self.file["size"],
            sha256=self.file["sha256"],
            days=1,
        )
        server = uvicorn.Server(
            uvicorn.Config(
                self.receiver,
                host="127.0.0.1",
                port=self.target.port,
                ssl_keyfile=str(self.remote / "identity.key"),
                ssl_certfile=str(self.remote / "identity.pem"),
                log_level="error",
                access_log=False,
                proxy_headers=False,
            )
        )
        thread = threading.Thread(target=server.run, kwargs=dict(sockets=[listener]), daemon=True)
        thread.start()

        def stop():
            server.should_exit = True
            thread.join(timeout=10)

        self.addCleanup(stop)
        for _ in range(300):
            if server.started:
                break
            time.sleep(0.01)
        self.assertTrue(server.started)
        import ssl

        self.mobile = self.enterContext(
            httpx.Client(
                base_url=self.target.endpoint,
                verify=ssl.create_default_context(cafile=str(self.remote / "identity.pem")),
                headers=self.auth,
                trust_env=False,
            )
        )

    def reserve(self, **changes):
        reply = self.mobile.post("/api/cache", json=self.offer | changes)
        self.assertEqual(reply.status_code, 200, reply.text)
        ticket = reply.json()
        self.ticket = dict(
            copy=ticket["id"], ticket=ticket["ticket"], target=self.peer.marker, original=self.file["id"]
        )
        self.path = "/api/transfers/" + ticket["id"]

    def start(self):
        response = self.client.post("/api/transfers", json=self.ticket)
        self.assertEqual(response.status_code, 202, response.text)
        self.assertNotIn(self.ticket["ticket"], response.text)

    def outcome(self):
        for _ in range(400):
            status = self.client.get(self.path).json()
            if status["state"] != "sending":
                return status
            time.sleep(0.025)
        self.fail("The forwarding worker did not terminate")

    def test_direct_transfer_survives_mobile_disconnect_and_retry(self):
        self.reserve()
        original = forwarding.exchange
        chunks = []

        def once(connection, ticket, method, **kw):
            result = original(connection, ticket, method, **kw)
            if method == "PATCH":
                chunks.append(kw["offset"])
                if len(chunks) == 1:
                    raise ConnectionResetError("simulated response loss")
            return result

        with patch("device.forwarding.exchange", side_effect=once):
            self.start()
            self.mobile.close()
            self.assertEqual(self.outcome(), {"state": "complete", "issue": None})
        self.assertEqual(chunks, [0, MAX_PART, MAX_PART * 2])
        self.assertEqual(self.client.get(self.path, headers=self.other).status_code, 404)
        self.source.unlink()
        with TestClient(create_app(self.remote, self.target), headers=self.auth) as phone:
            (item,) = phone.get("/api/files").json()
            self.assertEqual(item["cache"]["source"], self.origin.id)
            self.assertEqual(item["sha256"], self.file["sha256"])
            self.assertEqual(phone.get("/api/files/" + item["id"]).content, self.data)
            self.assertTrue(phone.post("/api/cache", json=self.offer).json()["complete"])

    def test_never_connects_to_an_address_from_a_client(self):
        self.reserve()
        markers = self.client.get("/api/status").json()["cacheTargets"]
        self.assertEqual(markers, [self.peer.marker])
        self.assertNotIn(self.peer.certificate, str(markers))
        self.assertEqual(
            self.client.post("/api/transfers", json=self.ticket | {"host": "127.0.0.1"}).status_code, 422
        )
        self.peers.remove(self.peer.id)
        with patch.object(CachePeer, "connect") as connect:
            self.assertEqual(self.client.post("/api/transfers", json=self.ticket).status_code, 403)
            connect.assert_not_called()
        bad = self.peer.model_dump()
        for values in (
            {"address": "example.invalid"},
            {"address": "192.168.0.1"},
            {"port": 80},
            {"id": self.origin.id},
            {"certificate": self.peer.certificate * 2},
        ):
            with self.assertRaises(ValidationError):
                CachePeer.model_validate(bad | values)
        self.origin.via_host = "100.64.0.1"
        with self.assertRaises(ValueError):
            self.peers.trust(self.peer)

    def test_wrong_pinned_certificate_sends_nothing(self):
        alternative = self.root / "alternate"
        certificate(alternative, self.target)
        peer2 = CachePeer.describe(alternative, self.target)
        with self.assertRaises(ValueError):
            self.peers.trust(peer2)
        self.peers.remove(self.peer.id)
        self.peers.trust(peer2)
        self.reserve()
        self.ticket["target"] = peer2.marker
        self.start()
        self.assertEqual(self.outcome()["issue"], "invalid_receiver")
        self.assertEqual(self.mobile.get("/api/cache").json()[0]["offset"], 0)

    def test_changed_file_and_wrong_descriptor_send_no_content(self):
        self.reserve(name="other.txt")
        self.start()
        self.assertEqual(self.outcome()["issue"], "copy_mismatch")
        self.assertEqual(self.mobile.get("/api/cache").json()[0]["offset"], 0)
        self.mobile.delete("/api/cache/" + self.ticket["copy"]).raise_for_status()
        self.reserve()
        self.source.write_bytes(b"different")
        self.start()
        self.assertEqual(self.outcome()["issue"], "file_changed")
        self.assertEqual(self.mobile.get("/api/cache").json()[0]["offset"], 0)

    def test_revocation_stops_at_the_next_block(self):
        self.reserve()
        original = forwarding.exchange

        def revoke(connection, ticket, method, **kw):
            result = original(connection, ticket, method, **kw)
            if method == "PATCH":
                self.node.state.store.set_grants(self.owner, [])
            return result

        with patch("device.forwarding.exchange", side_effect=revoke):
            self.start()
            for _ in range(300):
                if not self.forwarding.tasks:
                    break
                time.sleep(0.02)
        self.assertFalse(self.forwarding.tasks)
        self.assertEqual(self.mobile.get("/api/cache").json()[0]["offset"], MAX_PART)
        self.assertEqual(self.mobile.get("/api/files").json(), [])
        self.assertEqual(self.client.get(self.path).status_code, 403)
