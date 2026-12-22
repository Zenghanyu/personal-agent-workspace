import hashlib
import os
import unittest
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

from fastapi.testclient import TestClient

from device.api import create_app
from device.config import Settings
from device.deliveries import CHUNK, filename


class DeliveryTests(unittest.TestCase):
    def setUp(self):
        self.root = Path(self.enterContext(TemporaryDirectory())).resolve()
        self.directory = self.root / "deliveries"
        self.directory.mkdir(mode=0o700)
        self.settings = Settings(directory=self.directory)
        self.app = create_app(self.root, self.settings)
        self.client = self.enterContext(TestClient(self.app))
        self.reader = self.auth(["files"])
        self.limited = self.auth(["sessions"])

    def auth(self, grants):
        store = self.app.state.store
        code = store.invite(self.settings, grants)["code"]
        token = store.enroll(code, "phone")["token"]
        return {"authorization": "Bearer " + token}

    def listing(self):
        response = self.client.get("/api/files", headers=self.reader)
        self.assertEqual(response.status_code, 200)
        return response.json()

    def test_private_resumable_download(self):
        self.assertEqual(self.client.get("/api/files").status_code, 401)
        self.assertEqual(self.client.get("/api/files", headers=self.limited).status_code, 403)
        contents = os.urandom(CHUNK + 37)
        (self.directory / "报告 3.pdf").write_bytes(contents)
        (item,) = self.listing()
        self.assertEqual(item["name"], "报告 3.pdf")
        self.assertEqual(item["sha256"], hashlib.sha256(contents).hexdigest())
        self.assertNotIn(str(self.root), str(item))
        with patch("hashlib.file_digest", side_effect=AssertionError("recomputed unchanged hash")):
            self.assertEqual([item], self.listing())
        url = "/api/files/" + item["id"]
        self.assertEqual(self.client.get(url, headers=self.limited).status_code, 403)
        first = self.client.get(url, headers=self.reader)
        self.assertEqual(first.content, contents[:CHUNK])
        self.assertEqual(first.headers["cache-control"], "no-store")
        self.assertEqual(first.headers["x-content-sha256"], item["sha256"])
        self.assertEqual(self.client.get(url + "?offset=-1", headers=self.reader).status_code, 422)
        self.assertEqual(
            self.client.get(url + f"?length={CHUNK + 1}", headers=self.reader).status_code, 422
        )
        self.assertEqual(
            self.client.get(url + f"?offset={len(contents)}", headers=self.reader).status_code, 416
        )
        last = self.client.get(url + f"?offset={CHUNK}", headers=self.reader)
        self.assertEqual(last.headers["x-file-offset"], str(CHUNK))
        self.assertEqual(first.content + last.content, contents)
        self.client.delete("/api/pair", headers=self.reader)
        self.assertEqual(self.client.get(url, headers=self.reader).status_code, 401)

    @unittest.skipUnless(os.name == "posix", "POSIX pipes and links")
    def test_hidden_links_non_files_and_changed_sources(self):
        secret = self.root / "private.txt"
        secret.write_text("private")
        os.link(secret, self.directory / "hardlink")
        (self.directory / "link").symlink_to(secret)
        os.mkfifo(self.directory / "pipe")
        (self.directory / "folder").mkdir()
        (self.directory / ".secret").write_text("hidden")
        for name in ("..", "../secret", "a:b", "name\n", "x\\y", ".hidden", " ", "abc\u202efile"):
            self.assertFalse(filename(name))
        self.assertEqual(self.listing(), [])
        public = self.directory / "public.txt"
        public.write_text("ok")
        (item,) = self.listing()
        url = "/api/files/" + item["id"]
        public.write_text("updated")
        self.assertEqual(self.client.get(url, headers=self.reader).status_code, 409)
        (new,) = self.listing()
        self.assertNotEqual(item["id"], new["id"])
        self.assertEqual(self.client.get(url, headers=self.reader).status_code, 404)
        public.unlink()
        public.symlink_to(secret)
        response = self.client.get("/api/files/" + new["id"], headers=self.reader)
        self.assertEqual(response.status_code, 409)
        self.assertNotIn(b"private", response.content)
        self.assertEqual(self.listing(), [])

    @unittest.skipUnless(os.name == "posix", "POSIX directory permissions")
    def test_empty_file_and_folder_permissions(self):
        (self.directory / "empty.txt").touch()
        (item,) = self.listing()
        self.assertEqual(self.client.get("/api/files/" + item["id"], headers=self.reader).content, b"")
        self.directory.chmod(0o755)
        self.assertEqual(self.client.get("/api/files", headers=self.reader).status_code, 503)
        self.assertEqual(
            self.client.get("/api/files/" + item["id"], headers=self.reader).status_code, 409
        )
