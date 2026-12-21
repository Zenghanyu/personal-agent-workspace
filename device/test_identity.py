import concurrent.futures
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory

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


if __name__ == "__main__":
    unittest.main()
