"""Direct file transfer to a locally trusted VPS. The phone hands over no pairing secret."""

import asyncio
import http.client
import json
import sqlite3
import ssl
import threading
import time
from dataclasses import dataclass

from fastapi import APIRouter, Depends, HTTPException, Request

from .access import requires
from .cache_peers import Peers
from .transfer_queue import Transfer, TransferQueue
from .uploads import MAX_FILE, MAX_PART

router = APIRouter(prefix="/api/transfers")
reader = requires("files")


@dataclass
class Progress:
    state: str = "sending"
    issue: str | None = None
    done: float | None = None


class Stopped(Exception):
    pass


def exchange(connection, transfer, method, *, offset=None, content=b""):
    path = "/api/cache/deposit/" + transfer.identifier
    if offset is not None:
        path += "?offset=" + str(offset)
    if connection.sock is None:
        raise ConnectionError("receiver closed")
    connection.request(
        method,
        path,
        body=content,
        headers={
            "Authorization": "Deposit " + transfer.ticket,
            "Content-Type": "application/octet-stream",
        },
    )
    response = connection.getresponse()
    data = response.read(8193)
    if len(data) > 8192:
        raise Stopped("invalid_receiver")
    if response.status in (502, 503, 504, 429):
        raise ConnectionError("receiver busy")
    if response.status != 200:
        raise Stopped(
            {404: "deposit_missing", 507: "storage_full", 422: "upload_corrupt"}.get(
                response.status, "deposit_rejected"
            )
        )
    try:
        reply = json.loads(data)
    except (ValueError, UnicodeError, RecursionError) as exc:
        raise Stopped("invalid_receiver") from exc
    if not isinstance(reply, dict) or type(reply.get("offset")) is not int:
        raise Stopped("invalid_receiver")
    return reply


class Forwarding:
    def __init__(self, store, settings, shared, outputs):
        self.db = store.db
        self.settings = settings
        self.peers = Peers(store, settings)
        self.shared = shared
        self.outputs = outputs
        self.tasks = {}
        self.history = {}
        self.closed = threading.Event()
        self.queue = TransferQueue(store, settings)
        self.wake = asyncio.Event()
        self.register = asyncio.Lock()

    def prepare(self, client, transfer):
        peer = self.peers.all().get(transfer.target)
        if not peer:
            raise HTTPException(403, "untrusted_destination")
        identifier = transfer.original
        private = False
        file = self.shared.items.get(identifier)
        if not file:
            rows = self.outputs.rows(client, identifier)
            if rows:
                private = True
                _, file = self.outputs.unpack(rows[0])
            else:
                try:
                    self.shared.refresh()
                except OSError as exc:
                    raise HTTPException(409, "delivery_directory_unavailable") from exc
                file = self.shared.items.get(identifier)
        if not file:
            raise HTTPException(404, "file_missing")
        if file.size > MAX_FILE:
            raise HTTPException(413, "file_too_large")
        return peer, file, private

    def check(self, owner, peer, private, saved):
        if self.closed.is_set():
            raise Stopped("transfer_interrupted")
        with self.db() as db:
            if saved is not None and not self.queue.active(db, saved):
                raise Stopped("deposit_missing" if saved["expires"] <= time.time() else "permission_denied")
            row = db.execute(
                """SELECT grants FROM clients c WHERE c.id=? AND c.revoked IS NULL
                   AND EXISTS (SELECT 1 FROM cache_peers WHERE id=? AND profile=?)""",
                (owner, peer.id, peer.model_dump_json()),
            ).fetchone()
        required = self.queue.required(private)
        if not row or not required.issubset(json.loads(row["grants"])):
            raise Stopped("permission_denied")

    def transfer(self, client, transfer, peer, file, private, saved=None):
        expected = {
            "name": file.name,
            "size": file.size,
            "sha256": file.sha256,
            "original": transfer.original,
            "source": self.settings.id,
            "target": peer.id,
            "id": transfer.identifier,
        }
        for attempt in range(4):
            self.check(client["id"], peer, private, saved)
            connection = None
            try:
                connection = peer.connect()
                self.check(client["id"], peer, private, saved)
                receipt = exchange(connection, transfer, "GET")
                offset = receipt["offset"]
                if not 0 <= offset <= file.size or any(receipt.get(k) != v for k, v in expected.items()):
                    raise Stopped("copy_mismatch")
                while offset < file.size:
                    self.check(client["id"], peer, private, saved)
                    if private:
                        current, chunk = self.outputs.download(
                            client, transfer.original, offset, MAX_PART
                        )
                    else:
                        current, chunk = self.shared.download(transfer.original, offset, MAX_PART)
                    if current != file or not chunk:
                        raise Stopped("file_changed")
                    if saved is not None:
                        self.check(client["id"], peer, private, saved)
                    reply = exchange(connection, transfer, "PATCH", offset=offset, content=chunk)
                    if reply["offset"] != offset + len(chunk):
                        raise Stopped("copy_mismatch")
                    offset = reply["offset"]
                # Also verify a zero-byte source or a copy resumed after the last PATCH.
                if private:
                    current, _ = self.outputs.download(client, transfer.original, 0, 0)
                else:
                    current, _ = self.shared.download(transfer.original, 0, 0)
                if current != file:
                    raise Stopped("file_changed")
                self.check(client["id"], peer, private, saved)
                final = exchange(connection, transfer, "POST")
                if final.get("complete") is not True or final["offset"] != file.size:
                    raise Stopped("copy_mismatch")
                return
            except ssl.SSLError as exc:
                raise Stopped("invalid_receiver") from exc
            except (OSError, http.client.HTTPException) as exc:
                if saved is not None or attempt == 3 or self.closed.wait(2**attempt):
                    raise Stopped("receiver_offline") from exc
            finally:
                if connection:
                    connection.close()

    async def start(self, client, transfer):
        key = (client["id"], transfer.identifier)
        for item, state in list(self.history.items()):
            if state.done and state.done < time.monotonic() - 3600:
                del self.history[item]
        async with self.register:
            if len(self.history) >= 512 and key not in self.history:
                raise HTTPException(429, "transfer_limit")
            existing = await asyncio.to_thread(self.queue.find, key)
            if existing is not None:
                try:
                    _, original, _, _ = await asyncio.to_thread(self.queue.restore, existing, self.peers)
                except Exception as exc:
                    raise HTTPException(409, "recovery_unavailable") from exc
                if original == transfer:
                    return
                raise HTTPException(409, "copy_busy")
            if key in self.tasks:
                raise HTTPException(409, "copy_busy")
            prepared = await asyncio.to_thread(self.prepare, client, transfer)
            if self.closed.is_set():
                raise HTTPException(503, "transfer_interrupted")
            if transfer.autoResume:
                await asyncio.to_thread(self.queue.save, client["id"], transfer, *prepared)
                self.history.pop(key, None)
                self.wake.set()
                return
            if len(self.tasks) >= 2:
                raise HTTPException(429, "transfer_limit")
            self.launch(key, lambda: self.transfer(client, transfer, *prepared))

    def resume(self, row):
        client, transfer, version, private = self.queue.restore(row, self.peers)
        peer, file, is_private = self.prepare(client, transfer)
        if file.version != version or private != is_private:
            raise Stopped("file_changed")
        self.transfer(client, transfer, peer, file, private, row)

    def launch(self, key, send, saved=None):
        progress = self.history[key] = Progress()

        async def run():
            try:
                await asyncio.to_thread(send)
                progress.state = "complete"
            except Stopped as exc:
                progress.state, progress.issue = "failed", str(exc)
            except HTTPException as exc:
                progress.state = "failed"
                progress.issue = "permission_denied" if exc.status_code == 403 else "file_changed"
            except Exception:
                progress.state, progress.issue = "failed", "transfer_interrupted"
            finally:
                try:
                    if saved is not None:
                        retry = progress.issue == "receiver_offline" or (
                            self.closed.is_set() and progress.issue == "transfer_interrupted"
                        )
                        await asyncio.to_thread(self.queue.finish, saved, retry=retry)
                except sqlite3.Error:
                    progress.state, progress.issue = "failed", "transfer_interrupted"
                finally:
                    progress.done = time.monotonic()
                    self.tasks.pop(key, None)
                    self.wake.set()

        self.tasks[key] = asyncio.create_task(run())

    async def recover(self):
        while not self.closed.is_set():
            self.wake.clear()
            try:
                busy = set(self.tasks)
                rows = await asyncio.to_thread(self.queue.due)
                for row in rows:
                    if len(self.tasks) >= 2:
                        break
                    key = (row["owner"], row["slot"])
                    if key not in busy and key not in self.tasks:
                        self.launch(key, lambda row=row: self.resume(row), row)
            except sqlite3.Error:
                pass
            try:
                await asyncio.wait_for(self.wake.wait(), timeout=5)
            except TimeoutError:
                pass

    async def close(self):
        self.closed.set()
        await asyncio.gather(*list(self.tasks.values()), return_exceptions=True)


@router.post("", status_code=202)
async def start(request: Request, transfer: Transfer, client=Depends(reader)):
    await request.app.state.forwarding.start(client, transfer)
    return {"accepted": True}


@router.get("/{key}")
async def status(request: Request, key: str, client=Depends(reader)):
    forwarding = request.app.state.forwarding
    pair = (client["id"], key)
    row = await asyncio.to_thread(forwarding.queue.find, pair)
    task = forwarding.history.get(pair)
    if row is not None:
        sending = pair in forwarding.tasks
        return {
            "state": "sending" if sending else "waiting",
            "issue": None if sending or not row["failures"] else "receiver_offline",
            "expires": row["expires"], "retryAt": None if sending else row["retry"],
        }
    if not task:
        raise HTTPException(404, "transfer_missing")
    return {"state": task.state, "issue": task.issue}
