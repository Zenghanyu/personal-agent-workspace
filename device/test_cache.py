import hashlib
import os
import tempfile
import time
import unittest
import uuid
from pathlib import Path
from unittest.mock import patch

from fastapi.testclient import TestClient

from device.api import create_app
from device.cache import FOLDER
from device.config import Settings


def pair(app, grants=("files", "upload")):
    store = app.state.store
    token = store.invite(app.state.settings, grants)["code"]
    registration = store.enroll(token, "qa")
    return registration["id"], {"Authorization": "Bearer " + registration["token"]}


def reservation(content=b"cache sample", **kw):
    return (
        dict(
            source=str(uuid.uuid4()),
            original="b" * 64,
            name="数据.txt",
            days=1,
            size=len(content),
            sha256=hashlib.sha256(content).hexdigest(),
        )
        | kw
    )


@unittest.skipUnless(os.name == "posix", "Private POSIX files")
class CopyTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(tempfile.TemporaryDirectory())).resolve()
        self.settings = Settings(role="host", directory=self.home / "delivery")
        self.settings.initialize(self.home)
        self.app = create_app(self.home, self.settings)
        self.client = self.enterContext(TestClient(self.app))
        self.owner, self.auth = pair(self.app)
        _, self.other = pair(self.app)
        _, self.read = pair(self.app, ("files",))
        self.data = b"cache sample"
        self.offer = reservation()

    def begin(self):
        response = self.client.post("/api/cache", headers=self.auth, json=self.offer)
        self.assertEqual(response.status_code, 200, response.text)
        payload = response.json()
        self.id = payload["id"]
        self.key = "Deposit " + payload["ticket"]
        self.deposit = {"Authorization": self.key, "Content-Type": "application/octet-stream"}
        self.transfer = "/api/cache/deposit/" + self.id
        self.manage = "/api/cache/" + self.id
        self.file = "/api/files/" + self.id
        self.path = self.settings.directory / FOLDER / self.id
        return payload

    def append(self, data, offset=0):
        return self.client.patch(
            self.transfer, params={"offset": offset}, headers=self.deposit, content=data
        )

    def finish(self):
        self.begin()
        self.append(self.data).raise_for_status()
        self.client.post(self.transfer, headers=self.deposit).raise_for_status()

    def test_one_file_write_only_then_private_read(self):
        payload = self.begin()
        self.assertEqual((payload["offset"], payload["complete"]), (0, False))
        with self.app.state.store.db() as db:
            self.assertNotIn(
                payload["ticket"], str(tuple(db.execute("SELECT * FROM cached_copies").fetchone()))
            )
        self.assertEqual(self.client.get(self.transfer, headers=self.auth).status_code, 401)
        self.assertEqual(
            self.client.get(self.transfer, headers={"Authorization": "Deposit " + "0" * 64}).status_code,
            404,
        )
        self.assertEqual(self.client.get("/api/files", headers=self.deposit).status_code, 401)
        self.assertEqual(self.client.get("/api/cache", headers=self.other).json(), [])
        self.assertEqual(
            self.client.post("/api/cache", headers=self.auth, json=self.offer).status_code, 409
        )
        self.assertEqual(self.append(self.data[:5]).json()["offset"], 5)
        self.assertEqual(self.append(b"x").status_code, 409)
        self.assertEqual(self.client.post(self.transfer, headers=self.deposit).status_code, 409)
        self.assertEqual(self.client.get(self.file, headers=self.auth).status_code, 404)
        self.assertEqual(self.client.get("/api/files", headers=self.auth).json(), [])
        self.assertEqual(self.client.get(self.transfer, headers=self.deposit).json()["offset"], 5)
        self.append(self.data[5:], 5).raise_for_status()
        self.assertTrue(self.client.post(self.transfer, headers=self.deposit).json()["complete"])
        self.assertEqual(self.client.get(self.transfer, headers=self.deposit).status_code, 404)
        self.assertEqual(self.client.get(self.file, headers=self.other).status_code, 404)
        self.assertEqual(self.client.get("/api/files", headers=self.other).json(), [])
        self.assertEqual(self.client.get(self.file, headers=self.auth).content, self.data)
        (item,) = self.client.get("/api/files", headers=self.auth).json()
        self.assertEqual(item["name"], self.offer["name"])
        self.assertEqual(item["cache"]["original"], self.offer["original"])
        self.assertEqual(item["cache"]["source"], self.offer["source"])
        self.assertAlmostEqual(item["cache"]["expires"] - item["modified"], 86400, delta=1)
        self.assertNotIn(payload["ticket"], str(item))
        duplicate = self.client.post("/api/cache", headers=self.auth, json=self.offer).json()
        self.assertTrue(duplicate["complete"])
        self.assertNotIn("ticket", duplicate)
        self.assertEqual(self.client.delete(self.manage, headers=self.other).status_code, 404)
        self.assertEqual(self.client.delete(self.manage, headers=self.auth).status_code, 204)
        self.assertFalse(self.path.exists())

    def test_scope_and_limits(self):
        self.assertTrue(self.client.get("/api/status", headers=self.auth).json()["cacheReceiver"])
        self.assertFalse(self.client.get("/api/status", headers=self.read).json()["cacheReceiver"])
        for values in (
            dict(days=2),
            dict(days=True),
            dict(name=".."),
            dict(size=-1),
            dict(size=1024**3 + 1),
            dict(source="../"),
            dict(original="invalid"),
            dict(url="https://example.invalid"),
        ):
            self.assertEqual(
                self.client.post("/api/cache", headers=self.auth, json=self.offer | values).status_code,
                422,
            )
        self.assertEqual(
            self.client.post("/api/cache", headers=self.read, json=self.offer).status_code, 403
        )
        self.assertEqual(
            self.client.post(
                "/api/cache", headers=self.auth, json=self.offer | dict(source=self.settings.id)
            ).status_code,
            403,
        )
        with patch("device.cache.LIMIT", 1):
            self.assertEqual(
                self.client.post("/api/cache", headers=self.auth, json=self.offer).status_code, 429
            )
        with patch("device.cache.RESERVE", 10**19):
            self.assertEqual(
                self.client.post("/api/cache", headers=self.auth, json=self.offer).status_code, 507
            )
        self.settings.role = "primary"
        self.assertEqual(
            self.client.post("/api/cache", headers=self.auth, json=self.offer).status_code, 403
        )

    def test_restart_resume_revoked_authority_and_tampering(self):
        self.begin()
        self.append(self.data[:5]).raise_for_status()
        with TestClient(create_app(self.home, self.settings)) as other:
            self.assertEqual(other.get(self.transfer, headers=self.deposit).json()["offset"], 5)
        old = self.deposit
        with patch("device.cache.time.time", return_value=time.time() + 24):
            self.assertEqual(self.begin()["offset"], 5)
        self.assertEqual(self.client.get(self.transfer, headers=old).status_code, 404)
        self.append(b"x" * (len(self.data) - 5), 5).raise_for_status()
        self.assertEqual(self.client.post(self.transfer, headers=self.deposit).status_code, 422)
        self.app.state.store.set_grants(self.owner, ["files"])
        self.assertEqual(self.client.get(self.transfer, headers=self.deposit).status_code, 404)
        self.assertEqual(self.client.get("/api/files", headers=self.auth).json(), [])
        self.client.delete("/api/pair", headers=self.auth).raise_for_status()
        self.assertFalse(self.path.exists())

    def test_expiry_never_deletes_regular_deliveries_or_replacements(self):
        self.finish()
        permanent = self.settings.directory / self.offer["name"]
        permanent.write_bytes(b"permanent")
        with patch("device.cache.time.time", return_value=time.time() + 86500):
            self.assertEqual(self.client.get(self.file, headers=self.auth).status_code, 404)
            self.app.state.copies.prune()
            self.assertFalse(self.path.exists())
            self.assertEqual(permanent.read_bytes(), b"permanent")
        self.finish()
        self.path.unlink()
        self.path.symlink_to(permanent)
        self.assertEqual(self.client.get(self.file, headers=self.auth).status_code, 409)
        self.assertEqual(self.client.delete(self.manage, headers=self.auth).status_code, 409)
        with patch("device.cache.time.time", return_value=time.time() + 86500):
            self.app.state.copies.prune()
        self.assertTrue(self.path.is_symlink())
        self.assertEqual(permanent.read_bytes(), b"permanent")

    def test_private_directory_and_zero_bytes(self):
        target = self.home / "outside"
        target.mkdir(mode=0o700)
        private = self.settings.directory / FOLDER
        private.symlink_to(target)
        self.assertEqual(
            self.client.post("/api/cache", headers=self.auth, json=self.offer).status_code, 409
        )
        self.assertEqual(list(target.iterdir()), [])
        private.unlink()
        self.offer = reservation(b"", days=7)
        self.begin()
        self.client.post(self.transfer, headers=self.deposit).raise_for_status()
        (copy,) = self.client.get("/api/files", headers=self.auth).json()
        self.assertAlmostEqual(copy["cache"]["expires"] - copy["modified"], 604800, delta=1)
        self.assertEqual(self.client.get(self.file, headers=self.auth).content, b"")

    def test_missing_cache_folder_does_not_hide_regular_files(self):
        self.finish()
        private = self.settings.directory / FOLDER
        private.rename(self.home / "stored")
        regular = self.settings.directory / "normal.txt"
        regular.write_bytes(b"normal")
        self.assertEqual(
            [r["name"] for r in self.client.get("/api/files", headers=self.auth).json()], ["normal.txt"]
        )
        self.assertEqual(self.client.get(self.file, headers=self.auth).status_code, 409)
        with patch("device.cache.time.time", return_value=time.time() + 86500):
            self.app.state.copies.prune()
            self.assertEqual(self.client.get("/api/cache", headers=self.auth).json(), [])
        self.assertEqual(regular.read_bytes(), b"normal")
