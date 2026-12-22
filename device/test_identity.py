import concurrent.futures
import ipaddress
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from cryptography import x509
from fastapi.testclient import TestClient
from pydantic import ValidationError

from device.api import create_app
from device.config import Settings
from device.identity import Store, certificate


class IdentityTests(unittest.TestCase):
    def setUp(self):
        temp = TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.home = Path(temp.name)
        self.settings = Settings(directory=self.home / "files")
        self.store = Store(self.home)
        self.client = TestClient(create_app(self.home, self.settings))

    def test_private_listener_and_pin(self):
        for host in ("0.0.0.0", "192.168.0.1", "example.org", "100.128.0.1"):
            with self.assertRaises(ValidationError):
                Settings(address=host)
        pin = certificate(self.home, self.settings)
        self.assertEqual(pin, certificate(self.home, self.settings))
        self.assertEqual(len(pin), 64)

    def test_one_winner_under_contention(self):
        code = self.store.invite(self.settings, ["sessions"])["code"]
        with concurrent.futures.ThreadPoolExecutor(max_workers=8) as pool:
            clients = list(pool.map(lambda n: self.store.enroll(code, str(n)), range(8)))
        self.assertEqual(sum(c is not None for c in clients), 1)

    def test_invite_preview_does_not_grant_authority(self):
        invite = self.store.invite(self.settings, ["sessions", "sessions"])
        self.assertEqual(invite["grants"], ["sessions"])
        invite["grants"].append("terminal")
        registered = self.client.post("/api/pair", json=invite).json()
        self.assertEqual(registered["grants"], ["sessions"])

    def test_private_forwarding_has_no_local_vpn_dependency(self):
        from device.__main__ import main

        argv = [
            "device",
            "--home",
            str(self.home),
            "init",
            "--role",
            "primary",
            "--name",
            "computer",
            "--port",
            "17444",
            "--via-host",
            "100.64.22.1",
        ]
        with (
            patch("sys.argv", argv),
            patch("device.__main__.tailnet_ip") as detect,
            patch("os.umask"),
            patch("builtins.print"),
        ):
            main()
            detect.assert_not_called()
        settings = Settings.load(self.home)
        self.assertEqual(settings.address, "127.0.0.1")
        invite = self.store.invite(settings, ["sessions"])
        self.assertEqual(invite["endpoint"], "https://100.64.22.1:17444")
        cert = x509.load_pem_x509_certificate((self.home / "identity.pem").read_bytes())
        sans = cert.extensions.get_extension_for_class(x509.SubjectAlternativeName).value
        self.assertCountEqual(
            sans.get_values_for_type(x509.IPAddress),
            [ipaddress.ip_address(addr) for addr in ["127.0.0.1", "100.64.22.1"]],
        )
        with self.assertRaises(ValueError):
            certificate(self.home, Settings(via_host="100.64.22.2"))

    def test_no_public_relay(self):
        for host in ("0.0.0.0", "127.0.0.1", "example.org", "192.168.1.1", "10.0.1.1"):
            with self.assertRaises(ValidationError):
                Settings(via_host=host)
        with self.assertRaises(ValidationError):
            Settings(address="100.64.21.1", via_host="100.64.22.1")

    def test_auth_and_revoke(self):
        api = self.client
        self.assertEqual(api.get("/api/status").status_code, 401)
        expired = self.store.invite(self.settings, [], ttl=-1)
        self.assertEqual(api.post("/api/pair", json=expired).status_code, 401)
        invite = self.store.invite(self.settings, ["sessions"])
        response = api.post("/api/pair", json=invite)
        self.assertEqual(response.status_code, 200)
        api.headers["Authorization"] = "Bearer " + response.json()["token"]
        self.assertEqual(api.get("/api/status").json()["grants"], ["sessions"])
        self.assertEqual(api.post("/api/pair", json=invite).status_code, 401)
        self.assertEqual(api.delete("/api/pair").status_code, 204)
        self.assertEqual(api.get("/api/status").status_code, 401)
        self.assertEqual(self.store.clients(), [])

    def test_local_grant_changes_keep_the_credential_but_cannot_revive_it(self):
        invite = self.store.invite(self.settings, ["sessions"])
        response = self.client.post("/api/pair", json=invite).json()
        identity = response["id"]
        self.client.headers["Authorization"] = "Bearer " + response["token"]
        self.assertEqual(self.store.clients()[0]["grants"], ["sessions"])
        self.assertTrue(self.store.set_grants(identity, []))
        self.assertEqual(self.client.get("/api/status").json()["grants"], [])
        self.assertEqual(self.client.get("/api/sessions").status_code, 403)
        self.assertIn(
            self.client.post("/api/grants", json={"grants": ["terminal"]}).status_code, (404, 405)
        )
        self.assertTrue(self.store.set_grants(identity, ["sessions"]))
        self.assertEqual(self.client.get("/api/sessions").status_code, 200)
        for bad in (["upload"], ["resume"], ["unknown"]):
            with self.assertRaises(ValueError):
                self.store.set_grants(identity, bad)
        self.assertTrue(self.store.revoke(identity))
        self.assertFalse(self.store.set_grants(identity, ["sessions"]))
        self.assertEqual(self.client.get("/api/status").status_code, 401)


if __name__ == "__main__":
    unittest.main()
