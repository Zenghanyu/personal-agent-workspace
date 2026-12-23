"""Exercise real TLS submission and separate, local-only approval with disposable identities."""

import ssl
import tempfile
import time
import unittest
from dataclasses import replace
from pathlib import Path
from unittest.mock import patch

import httpx

from desktop.node import DesktopNode, SetupError
from desktop.test_node import ephemeral_settings
from device.cache_peers import CachePeer
from device.config import Settings
from device.identity import certificate

URL = "/api/peer-setup"


class PeerTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.enterContext(patch("desktop.node.local_address", return_value="127.0.0.1"))
        self.enterContext(patch("desktop.node.new_settings", ephemeral_settings))
        project = self.root / "project"
        project.mkdir()
        self.node = DesktopNode(self.root / "source")
        config = ephemeral_settings(self.node.home, "127.0.0.1", "QA Mac", "primary", project)
        config.resume = True
        config.initialize(self.node.home)
        certificate(self.node.home, config)
        self.node.start()
        self.addCleanup(self.node.close)
        self.inbox = self.node.links
        self.store = self.node.store
        self.grants = {"files", "sessions", "resume"}
        self.owner, self.phone = self.pair(self.grants)
        _, self.other = self.pair(self.grants)
        home = self.root / "host"
        self.target = Settings(role="host", directory=home / "drop", port=17471)
        self.target.initialize(home)
        certificate(home, self.target)
        self.peer = CachePeer.describe(home, self.target)

    def pair(self, grants):
        code = self.store.invite(self.node.settings, grants)["code"]
        phone = self.store.enroll(code, "QA phone")
        tls = ssl.create_default_context(cafile=str(self.node.home / "identity.pem"))
        return phone["id"], self.enterContext(httpx.Client(
            base_url=self.node.settings.endpoint, verify=tls, trust_env=False,
            limits=httpx.Limits(max_keepalive_connections=0),
            headers={"Authorization": "Bearer " + phone["token"]},
        ))

    def offer(self, purpose="cache"):
        self.inbox.begin(self.owner, purpose)
        request = self.phone.get(URL).raise_for_status().json()
        self.assertEqual(request["purpose"], purpose)
        self.assertFalse(request["submitted"])
        self.assertLessEqual(request["seconds"], 120)
        return {"purpose": purpose, "nonce": request["nonce"], "peer": self.peer.model_dump()}

    def propose(self, purpose="cache"):
        data = self.offer(purpose)
        self.assertEqual(self.phone.post(URL, json=data).status_code, 202)
        return self.inbox.current()

    def test_only_selected_phone_and_no_remote_approval_or_connection(self):
        self.assertEqual(self.phone.get(URL).status_code, 404)
        self.assertTrue(self.phone.get("/api/status").json()["peerSetup"])
        data = self.offer()
        self.assertEqual(self.other.get(URL).status_code, 404)
        self.assertEqual(self.other.post(URL, json=data).status_code, 404)
        self.assertEqual(self.phone.post(URL, json=data | {"purpose": "coordinator"}).status_code, 404)
        with patch.object(CachePeer, "connect") as connect:
            self.assertEqual(self.phone.post(URL, json=data).status_code, 202)
            result = self.phone.get(URL).json()
            self.assertTrue(result["submitted"])
            self.assertEqual(result["marker"], self.peer.marker)
            self.assertEqual(result["endpoint"], self.target.endpoint)
            self.assertNotIn("certificate", result)
            self.assertEqual(self.other.get(URL).status_code, 404)
            self.assertEqual(self.phone.post(URL, json=data).status_code, 409)
            self.assertEqual(self.phone.post(URL + "/approve", json=data).status_code, 404)
            self.assertEqual(self.inbox.entries("cache"), [])
            self.assertEqual(self.inbox.entries("coordinator"), [])
            self.inbox.cancel()
            self.assertEqual(self.phone.post(URL, json=data).status_code, 404)
            connect.assert_not_called()

    def test_separate_uses_and_remove_one_without_touching_the_other(self):
        cache = self.propose()
        self.inbox.approve(cache)
        with self.assertRaises(SetupError):
            self.inbox.approve(cache)
        status = self.phone.get("/api/status").json()
        self.assertEqual(status["cacheTargets"], [self.peer.marker])
        self.assertEqual(status["planTargets"], [])
        self.inbox.approve(self.propose("coordinator"))
        status = self.phone.get("/api/status").json()
        self.assertEqual(status["planTargets"], [self.peer.marker])
        (entry,) = self.inbox.entries("cache")
        self.assertEqual(entry.peer, self.peer)
        with self.assertRaises(SetupError):
            self.inbox.remove(replace(entry, profile="stale"))
        self.inbox.remove(entry)
        status = self.phone.get("/api/status").json()
        self.assertEqual(status["cacheTargets"], [])
        self.assertEqual(status["planTargets"], [self.peer.marker])
        self.assertEqual(set(status["grants"]), self.grants)
        self.node.close()
        self.node.start()
        self.assertEqual(self.phone.get("/api/status").json()["planTargets"], [self.peer.marker])
        self.assertEqual(self.phone.get(URL).status_code, 404)

    def test_stale_out_of_order_and_expired_requests(self):
        first = self.propose()
        second = self.propose()
        with self.assertRaises(SetupError):
            self.inbox.approve(first)
        self.assertIs(self.inbox.current(), second)
        with patch("desktop.peer_setup.time.time", return_value=time.time() + 121):
            with self.assertRaises(SetupError):
                self.inbox.approve(second)
            self.assertIsNone(self.inbox.current())
        old = self.offer()
        self.inbox.cancel()
        self.offer()
        self.assertEqual(self.phone.post(URL, json=old).status_code, 404)
        self.assertFalse(self.inbox.entries("cache"))

    def test_regrant_or_revoke_invalidates_already_reviewed_identity(self):
        pending = self.propose()
        self.store.set_grants(self.owner, [])
        self.store.set_grants(self.owner, self.grants)
        with self.assertRaises(SetupError):
            self.inbox.approve(pending)
        pending = self.propose()
        self.store.revoke(self.owner)
        with self.assertRaises(SetupError):
            self.inbox.approve(pending)
        self.assertEqual(self.phone.get(URL).status_code, 401)
        self.assertFalse(self.inbox.entries("cache"))

    def test_scope_and_identity_are_checked_before_local_review(self):
        limited, phone = self.pair([])
        self.assertFalse(phone.get("/api/status").json()["peerSetup"])
        with self.assertRaises(SetupError):
            self.inbox.begin(limited, "cache")
        data = self.offer()
        for change in (
            {"id": self.node.settings.id}, {"address": "example.org"},
            {"port": 80}, {"token": "not accepted"}, {"certificate": "broken"},
        ):
            bad = data | {"peer": data["peer"] | change}
            self.assertEqual(self.phone.post(URL, json=bad).status_code, 422)
        loop = data | {"peer": data["peer"] | {"port": self.node.settings.port}}
        self.assertEqual(self.phone.post(URL, json=loop).status_code, 422)
        self.assertFalse(self.inbox.current().profile)
