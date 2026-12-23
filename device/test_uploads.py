import hashlib
import os
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from fastapi.testclient import TestClient

from device.api import create_app
from device.config import Settings
from device.uploads import MAX_FILE, MAX_PART


def offer(data, name="成品.txt"):
    return dict(name=name, size=len(data), sha256=hashlib.sha256(data).hexdigest())


class UploadTests(unittest.TestCase):
    def setUp(self):
        self.home = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.directory = self.home / "drop"
        self.directory.mkdir(mode=0o700)
        self.settings = Settings(directory=self.directory)
        self.app = create_app(self.home, self.settings)
        self.api = self.enterContext(TestClient(self.app))
        self.owner = self.auth(["upload", "files"])
        self.other = self.auth(["upload", "files"])

    def auth(self, grants):
        store = self.app.state.store
        code = store.invite(self.settings, grants)["code"]
        token = store.enroll(code, "iOS")["token"]
        return {"authorization": "Bearer " + token}

    def send(self, identifier, data, offset=0, headers=None):
        return self.api.post(
            f"/api/uploads/{identifier}/parts?offset={offset}",
            content=data,
            headers={**(headers or self.owner), "Content-Type": "application/octet-stream"},
        )

    def pending(self, headers=None):
        reply = self.api.get("/api/uploads", headers=headers or self.owner)
        self.assertEqual(reply.status_code, 200, reply.text)
        return reply.json()

    def test_pending_is_private_and_resumes_only_the_selected_version(self):
        for grants in (["files"], ["upload"], []):
            auth = self.auth(grants)
            self.assertFalse(self.api.get("/api/status", headers=auth).json()["pendingUploads"])
            self.assertEqual(self.api.get("/api/uploads", headers=auth).status_code, 403)
        self.assertTrue(self.api.get("/api/status", headers=self.owner).json()["pendingUploads"])
        data = offer(b"abcdef")
        result = self.api.post("/api/uploads", json=data, headers=self.owner).json()
        self.assertEqual(self.pending(self.other), [])
        self.assertEqual(self.api.get("/api/files", headers=self.other).json(), [])
        (first,) = self.pending()
        self.assertEqual(
            set(first),
            {"id", "revision", "offset", "expires", "name", "sha256", "size"},
        )
        self.assertEqual(
            first,
            {
                **data,
                "id": result["id"],
                "offset": 0,
                "revision": result["revision"],
                "expires": first["expires"],
            },
        )
        self.assertEqual(self.pending(), [first])
        handle = result["id"] + "/" + result["revision"]
        self.assertEqual(self.send(handle, b"abc", headers=self.other).status_code, 404)
        cursor = self.send(handle, b"abc").json()
        self.assertEqual(cursor["offset"], 3)
        self.assertNotEqual(first["revision"], cursor["revision"])
        self.assertEqual(
            self.api.delete("/api/uploads/" + handle, headers=self.owner).status_code,
            409,
        )
        self.assertEqual(self.send(handle, b"def", offset=3).status_code, 409)
        self.api = self.enterContext(TestClient(create_app(self.home, self.settings)))
        (row,) = self.pending()
        self.assertEqual(row["offset"], 3)
        self.assertEqual(row["revision"], cursor["revision"])
        current = row["id"] + "/" + row["revision"]
        self.assertEqual(self.send(current, b"def", offset=3).status_code, 200)
        stale = "/api/uploads/" + current + "/finish"
        self.assertEqual(self.api.post(stale, headers=self.owner).status_code, 409)
        (ready,) = self.pending()
        self.assertEqual(ready["offset"], 6)
        url = "/api/uploads/" + ready["id"] + "/" + ready["revision"] + "/finish"
        self.assertEqual(self.api.post(url, headers=self.other).status_code, 404)
        self.assertTrue(self.api.post(url, headers=self.owner).json()["complete"])
        self.assertEqual(self.pending(), [])
        self.assertEqual((self.directory / data["name"]).read_bytes(), b"abcdef")

    def test_replacing_expiring_or_revoking_a_partial_never_revives_it(self):
        store = self.app.state.store
        owner = store.authenticate(self.owner["authorization"])["id"]
        data = offer(b"same")
        job = self.api.post("/api/uploads", json=data, headers=self.owner).json()["id"]
        self.assertEqual(self.send(job, b"sa").status_code, 200)
        (old,) = self.pending()
        url = "/api/uploads/" + job + "/" + old["revision"]
        self.assertEqual(self.api.delete(url, headers=self.owner).status_code, 204)
        new = self.api.post("/api/uploads", json=data, headers=self.owner).json()
        self.assertNotEqual(new["revision"], old["revision"])
        self.assertEqual(self.api.delete(url, headers=self.owner).status_code, 409)
        self.assertEqual(self.send(job, b"sam").status_code, 200)
        self.assertTrue(store.set_grants(owner, ["files"]))
        self.assertTrue(store.set_grants(owner, ["files", "upload"]))
        self.assertEqual(self.pending(), [])
        self.assertEqual(self.send(job, b"e", offset=3).status_code, 404)
        fresh = self.api.post("/api/uploads", json=data, headers=self.owner).json()
        self.assertEqual(fresh["offset"], 0)
        self.assertEqual(self.send(job, b"s").status_code, 200)
        (row,) = self.pending()
        with patch("device.uploads.time.time", return_value=row["expires"] + 1):
            self.assertEqual(self.pending(), [])
            self.assertEqual(self.send(job, b"a", offset=1).status_code, 404)

    def test_missing_part_does_not_break_the_other_uploads(self):
        first, second = offer(b"broken"), offer(b"", "empty.txt")
        job = self.api.post("/api/uploads", json=first, headers=self.owner).json()["id"]
        self.api.post("/api/uploads", json=second, headers=self.owner)
        (self.directory / ("." + job + ".part")).unlink()
        rows = {row["name"]: row for row in self.pending()}
        self.assertEqual(rows["empty.txt"]["offset"], 0)
        broken = rows[first["name"]]
        self.assertIsNone(broken["offset"])
        url = "/api/uploads/" + job + "/" + broken["revision"]
        self.assertEqual(self.api.delete(url, headers=self.owner).status_code, 204)
        self.assertEqual(len(self.pending()), 1)

    def test_regrant_during_checksum_cannot_publish_a_revoked_upload(self):
        store = self.app.state.store
        owner = store.authenticate(self.owner["authorization"])["id"]
        data = offer(b"old")
        job = self.api.post("/api/uploads", json=data, headers=self.owner).json()["id"]
        self.assertEqual(self.send(job, b"old").status_code, 200)
        digest = hashlib.file_digest

        def regrant(stream, algorithm):
            self.assertTrue(store.set_grants(owner, ["files"]))
            self.assertTrue(store.set_grants(owner, ["files", "upload"]))
            return digest(stream, algorithm)

        with patch("device.uploads.hashlib.file_digest", regrant):
            reply = self.api.post(f"/api/uploads/{job}/finish", headers=self.owner)
        self.assertEqual(reply.status_code, 404)
        self.assertFalse((self.directory / data["name"]).exists())
        self.assertEqual(self.pending(), [])

    def test_legacy_partial_gets_one_stable_version_on_upgrade(self):
        data = offer(b"old")
        job = self.api.post("/api/uploads", json=data, headers=self.owner).json()["id"]
        self.assertEqual(self.send(job, b"ol").status_code, 200)
        with self.app.state.store.db() as db:
            db.executescript("""
                DROP TRIGGER upload_created;
                DROP TRIGGER upload_progress;
                DROP TRIGGER upload_removed;
                DROP TRIGGER upload_invalidated;
                DROP TABLE upload_revisions;
            """)
        self.api = self.enterContext(TestClient(create_app(self.home, self.settings)))
        (row,) = self.pending()
        self.assertEqual(row["offset"], 2)
        self.assertRegex(row["revision"], "^[a-f0-9]{32}$")
        self.api = self.enterContext(TestClient(create_app(self.home, self.settings)))
        self.assertEqual(self.pending(), [row])
        self.assertEqual(self.send(job, b"d", 2).status_code, 200)

    def test_resume_after_restart_and_no_duplicate(self):
        data = os.urandom(MAX_PART + 58)
        request = offer(data)
        initial = self.api.post("/api/uploads", json=request, headers=self.owner).json()
        job = initial["id"]
        self.assertFalse(initial["complete"])
        self.assertEqual(self.send(job, data[:MAX_PART]).json()["offset"], MAX_PART)
        self.assertEqual(self.send(job, b"x", 0).status_code, 409)
        self.assertEqual(
            self.api.post(f"/api/uploads/{job}/finish", headers=self.owner).status_code, 409
        )
        self.assertEqual(self.api.get("/api/files", headers=self.owner).json(), [])
        self.api = self.enterContext(TestClient(create_app(self.home, self.settings)))
        duplicate = self.api.post("/api/uploads", json=request, headers=self.owner).json()
        self.assertEqual(duplicate["id"], job)
        self.assertEqual(duplicate["offset"], MAX_PART)
        self.assertEqual(self.send(job, data[MAX_PART:], MAX_PART).status_code, 200)
        done = self.api.post(f"/api/uploads/{job}/finish", headers=self.owner).json()
        self.assertTrue(done["complete"])
        self.assertEqual((self.directory / request["name"]).read_bytes(), data)
        self.assertEqual(self.api.post("/api/uploads", json=request, headers=self.owner).json(), done)
        self.assertEqual(
            self.api.post("/api/uploads", json=offer(b"new"), headers=self.owner).status_code, 409
        )
        self.assertEqual(len(list(self.directory.iterdir())), 1)

    def test_grants_ownership_and_cancellation(self):
        for grants in (["files"], ["sessions"], ["upload"]):
            self.assertEqual(
                self.api.post("/api/uploads", json=offer(b"a"), headers=self.auth(grants)).status_code,
                403,
            )
        job = self.api.post("/api/uploads", json=offer(b"a"), headers=self.owner).json()["id"]
        root = "/api/uploads/" + job
        self.assertEqual(self.send(job, b"x", headers=self.other).status_code, 404)
        self.assertEqual(self.api.delete(root, headers=self.other).status_code, 404)
        self.assertEqual(self.api.post(root + "/finish", headers=self.other).status_code, 404)
        self.assertEqual(self.api.delete(root, headers=self.owner).status_code, 204)
        self.assertEqual(list(self.directory.iterdir()), [])
        self.api.post("/api/uploads", json=offer(b"abc"), headers=self.owner)
        self.assertEqual(self.api.delete("/api/pair", headers=self.owner).status_code, 204)
        self.assertEqual(list(self.directory.iterdir()), [])

    def test_grant_removed_while_verifying_before_publication(self):
        store = self.app.state.store
        client = store.authenticate(self.owner["authorization"])
        job = self.api.post("/api/uploads", json=offer(b"data"), headers=self.owner).json()["id"]
        self.assertEqual(self.send(job, b"data").status_code, 200)
        digest = hashlib.file_digest

        def revoke_while_verifying(stream, algorithm):
            result = digest(stream, algorithm)
            self.assertTrue(store.set_grants(client["id"], ["files"]))
            return result

        with patch("device.uploads.hashlib.file_digest", revoke_while_verifying):
            reply = self.api.post(f"/api/uploads/{job}/finish", headers=self.owner)
        self.assertEqual(reply.status_code, 401)
        self.assertFalse((self.directory / "成品.txt").exists())
        self.app.state.uploads.revoked()
        self.assertEqual(list(self.directory.iterdir()), [])

    def test_content_integrity_size_and_racing_filename(self):
        for name in ["../escape", "/absolute", ".internal", "sub/name", "a\\b"]:
            self.assertEqual(
                self.api.post("/api/uploads", json=offer(b"t", name), headers=self.owner).status_code,
                422,
            )
        self.assertEqual(
            self.api.post(
                "/api/uploads", json={**offer(b""), "size": MAX_FILE + 1}, headers=self.owner
            ).status_code,
            422,
        )
        job = self.api.post("/api/uploads", json=offer(b"x"), headers=self.owner).json()["id"]
        self.assertEqual(self.send(job, b"yy").status_code, 413)
        self.assertEqual(self.send(job, b"x" * (MAX_PART + 1)).status_code, 413)
        self.assertEqual(self.send(job, b"y").status_code, 200)
        self.assertEqual(
            self.api.post("/api/uploads/" + job + "/finish", headers=self.owner).status_code, 422
        )
        self.assertEqual(list(self.directory.iterdir()), [])
        empty = self.api.post("/api/uploads", json=offer(b""), headers=self.owner).json()["id"]
        target = self.directory / "成品.txt"
        target.write_text("preserve")
        self.assertEqual(
            self.api.post("/api/uploads/" + empty + "/finish", headers=self.owner).status_code, 409
        )
        self.assertEqual(target.read_text(), "preserve")
        target.unlink()
        self.assertEqual(
            self.api.post("/api/uploads/" + empty + "/finish", headers=self.owner).status_code, 200
        )
        self.assertEqual(target.read_bytes(), b"")

    @unittest.skipUnless(os.name == "posix", "POSIX symlinks")
    def test_does_not_follow_symlinks_and_checks_free_space(self):
        secret = self.home / "private"
        secret.write_text("private")
        (self.directory / "target").symlink_to(secret)
        self.assertEqual(
            self.api.post("/api/uploads", json=offer(b"x", "target"), headers=self.owner).status_code,
            409,
        )
        job = self.api.post("/api/uploads", json=offer(b"x"), headers=self.owner).json()["id"]
        with patch("device.uploads.RESERVE", 10**20):
            self.assertEqual(self.send(job, b"x").status_code, 507)
        partial = self.directory / ("." + job + ".part")
        partial.unlink()
        partial.symlink_to(secret)
        self.assertEqual(self.send(job, b"x").status_code, 503)
        self.assertEqual(secret.read_text(), "private")

    @unittest.skipUnless(os.name == "posix", "POSIX two-step publication")
    def test_retry_after_link_before_cleanup(self):
        data = offer(b"ok")
        job = self.api.post("/api/uploads", json=data, headers=self.owner).json()["id"]
        self.assertEqual(self.send(job, b"ok").status_code, 200)
        partial = self.directory / ("." + job + ".part")
        os.link(partial, self.directory / data["name"])
        done = self.api.post("/api/uploads", json=data, headers=self.owner).json()
        self.assertTrue(done["complete"])
        self.assertFalse(partial.exists())
        self.assertEqual((self.directory / data["name"]).read_bytes(), b"ok")
