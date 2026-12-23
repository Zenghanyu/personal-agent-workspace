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

    def wait_for(self, state, client=None):
        phone = client or self.client
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            reply = phone.get(self.path)
            if reply.status_code == 200 and reply.json()["state"] == state:
                return reply.json()
            time.sleep(0.04)
        self.fail(f"Timed out waiting for {state} (HTTP {reply.status_code})")

    def pause_copy(self):
        self.reserve()
        self.ticket["autoResume"] = True
        original = forwarding.exchange

        def interrupted(connection, transfer, method, **kw):
            reply = original(connection, transfer, method, **kw)
            if method == "PATCH":
                raise ConnectionResetError("lost acknowledgement")
            return reply

        with patch("device.forwarding.exchange", side_effect=interrupted):
            self.start()
            deadline = time.monotonic() + 6
            while time.monotonic() < deadline:
                status = self.wait_for("waiting")
                if status["issue"] == "receiver_offline":
                    break
                time.sleep(0.04)
            self.assertEqual(status["issue"], "receiver_offline")
            self.assertLess(status["retryAt"], status["expires"])
            self.assertLessEqual(status["expires"], time.time() + 3600)
        self.assertEqual(self.mobile.get("/api/cache").json()[0]["offset"], MAX_PART)
        return status

    def due_now(self):
        with self.node.state.store.db() as db:
            db.execute("UPDATE pending_transfers SET retry=0")

    @property
    def pending(self):
        return self.forwarding.queue.find((self.owner, self.ticket["copy"]))

    def test_source_restart_continues_at_receiver_offset_without_a_phone_request(self):
        self.assertTrue(self.client.get("/api/status").json()["transferRecovery"])
        self.assertFalse(self.forwarding.queue.key.exists())
        self.pause_copy()
        before = self.pending
        self.assertIsNotNone(before)
        self.assertEqual(self.forwarding.queue.key.stat().st_mode & 0o077, 0)
        for value in (self.ticket["ticket"], self.file["name"], self.reader["Authorization"]):
            self.assertNotIn(value.encode(), before["payload"])
        self.assertEqual(self.client.get(self.path, headers=self.other).status_code, 404)
        self.start()  # Duplicate acceptance cannot extend the original deadline.
        self.assertEqual(self.pending["payload"], before["payload"])
        self.client.__exit__(None, None, None)
        self.due_now()
        sent = []
        original = forwarding.exchange

        def track(connection, transfer, method, **kw):
            if method == "PATCH":
                sent.append(kw["offset"])
            return original(connection, transfer, method, **kw)

        with patch("device.forwarding.exchange", side_effect=track), TestClient(
            create_app(self.local, self.origin), headers=self.reader
        ) as restarted:
            deadline = time.monotonic() + 10
            while self.pending and time.monotonic() < deadline:
                time.sleep(0.025)
            self.assertIsNone(self.pending)
            self.assertEqual(sent, [MAX_PART, 2 * MAX_PART])
            self.assertEqual(restarted.get(self.path).json(), {"state": "complete", "issue": None})
        self.assertEqual(self.mobile.get("/api/files/" + self.ticket["copy"]).content, self.data)

    def test_regrant_and_retrust_never_revive_an_automatic_copy(self):
        self.pause_copy()
        store = self.node.state.store
        store.set_grants(self.owner, [])
        store.set_grants(self.owner, ["files"])
        self.assertIsNone(self.pending)
        self.mobile.delete("/api/cache/" + self.ticket["copy"]).raise_for_status()
        self.pause_copy()
        self.peers.remove(self.peer.id)
        self.peers.trust(self.peer)
        self.assertIsNone(self.pending)
        self.mobile.delete("/api/cache/" + self.ticket["copy"]).raise_for_status()
        self.pause_copy()
        store.revoke(self.owner)
        self.assertIsNone(self.pending)

    def test_receiver_cancelled_or_replaced_source_is_not_resumed(self):
        self.pause_copy()
        self.mobile.delete("/api/cache/" + self.ticket["copy"]).raise_for_status()
        self.due_now()
        self.client.portal.call(self.forwarding.wake.set)
        self.assertEqual(self.wait_for("failed")["issue"], "deposit_missing")
        self.assertIsNone(self.pending)
        self.pause_copy()
        self.source.unlink()
        self.source.write_bytes(self.data)
        self.due_now()
        self.client.portal.call(self.forwarding.wake.set)
        self.assertEqual(self.wait_for("failed")["issue"], "file_changed")
        self.assertIsNone(self.pending)
        self.assertEqual(self.mobile.get("/api/cache").json()[0]["offset"], MAX_PART)

    def test_no_retry_after_expiry_or_corrupt_record(self):
        self.pause_copy()
        with self.node.state.store.db() as db:
            db.execute("UPDATE pending_transfers SET expires=0,retry=0")
        self.assertEqual(self.forwarding.queue.due(), [])
        self.assertIsNone(self.pending)
        self.mobile.delete("/api/cache/" + self.ticket["copy"]).raise_for_status()
        self.pause_copy()
        with self.node.state.store.db() as db:
            db.execute("UPDATE pending_transfers SET payload=?,retry=0", (b"corrupt",))
        with patch.object(CachePeer, "connect") as connect:
            self.client.portal.call(self.forwarding.wake.set)
            self.assertEqual(self.wait_for("failed")["issue"], "transfer_interrupted")
            self.assertIsNone(self.pending)
            connect.assert_not_called()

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
        self.assertFalse(self.forwarding.queue.key.exists())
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
