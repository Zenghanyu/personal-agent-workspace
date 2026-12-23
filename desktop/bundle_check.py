"""Offline installation check. Never open an existing node or call Tailscale."""

import hashlib
import json
import os
import shutil
import socket
import ssl
import sys
import tempfile
import time
import uuid
from pathlib import Path
from unittest.mock import patch

import httpx
from websockets.sync.client import connect


def require(success, stage):
    if not success:
        raise RuntimeError("Workspace package check failed at " + stage)


def sample_session(root, name="Example", identifier="qa-omp"):
    project = root / name
    project.mkdir()
    transcripts = root / "sessions"
    transcripts.mkdir(exist_ok=True)
    source = transcripts / ("sample.jsonl" if identifier == "qa-omp" else f"{identifier}.jsonl")
    rows = [
        dict(type="session", id=identifier, cwd=str(project)),
        dict(type="message", message=dict(role="user", content="excluded-request")),
        dict(type="message", message=dict(role="assistant", stopReason="toolUse")),
        dict(type="message", message=dict(role="toolResult", content="excluded-result")),
        dict(type="message", message=dict(role="assistant", stopReason="stop")),
    ]
    source.write_text("".join(json.dumps(row) + "\n" for row in rows), encoding="utf-8")
    os.utime(source, (time.time() - 30,) * 2)
    return project, {"OMP": transcripts}


def check_resume(client, node, enabled):
    listing = client.get("/api/sessions").raise_for_status().json()
    (session,) = listing["sessions"]
    require(
        listing["activity"] == {session["ref"]: ["request", "tool", "result", "end"]}
        and "excluded-" not in json.dumps(listing),
        "session activity without content",
    )
    require(session["project"] == "Example" and session["resumable"] is enabled, "project discovery")
    if not enabled:
        return
    body = dict(
        id=str(uuid.uuid4()),
        thread=str(uuid.uuid4()),
        prompt="Continue",
        mode="assisted",
        ref=session["ref"],
        project=session["project"],
        sessionUpdated=session["updated"],
    )
    # Exercise the embedded planner and approval boundary without launching an agent.
    with patch("device.interactive.resume", side_effect=AssertionError("unexpected execution")) as agent:
        task = client.post("/api/tasks", json=body).raise_for_status().json()
        require(task["state"] == "waiting", "assisted task")
        path = "/api/tasks/" + body["id"]
        client.post(path + "/decline", json={}).raise_for_status()
        require(client.get(path).raise_for_status().json()["state"] == "cancelled", "decline task")
        stale = client.post(path + "/approve", json={}).raise_for_status().json()
        require(stale["state"] == "cancelled", "cannot approve a declined task")
        agent.assert_not_called()
    (record,) = node.store.clients()
    node.change_permissions(record, node.available(), set(record["grants"]) - {"resume"})
    (session,) = client.get("/api/sessions").raise_for_status().json()["sessions"]
    require(not session["resumable"], "withdraw resume")
    require(client.get(path).status_code == 403, "withdraw task access")
    require(not client.get("/api/tasks").raise_for_status().json(), "withdraw history")
    require(client.post("/api/tasks", json=body).status_code == 403, "withdraw replay")


def upload_part(client, path, offset, data):
    response = client.post(
        path + "/parts",
        params={"offset": offset},
        content=data,
        headers={"Content-Type": "application/octet-stream"},
    ).raise_for_status()
    require(response.json()["offset"] == offset + len(data), "upload offset")
    return response.json()


def begin_transfer(client):
    data = bytes(range(256)) * 4
    offer = dict(name="测试 1.bin", size=len(data), sha256=hashlib.sha256(data).hexdigest())
    job = client.post("/api/uploads", json=offer).raise_for_status().json()
    path = "/api/uploads/" + job["id"]
    partial = upload_part(client, path + "/" + job["revision"], 0, data[:512])
    require(partial["revision"] != job["revision"], "upload progress revision")
    require(client.get("/api/files").raise_for_status().json() == [], "partial file hidden")
    return path, offer, data, partial["revision"]


def finish_transfer(client, path, offer, data, revision):
    (pending,) = client.get("/api/uploads").raise_for_status().json()
    require(
        "/api/uploads/" + pending["id"] == path and pending["offset"] == 512
        and pending["revision"] == revision and all(pending[key] == val for key, val in offer.items()),
        "restore pending upload after restart",
    )
    previous = path + "/" + revision
    final = upload_part(client, previous, 512, data[512:])
    require(client.delete(previous).status_code == 409, "stale cancellation")
    publish = path + "/" + final["revision"] + "/finish"
    require(client.post(publish).raise_for_status().json()["complete"], "upload finish")
    require(client.get("/api/uploads").raise_for_status().json() == [], "no leftover uploads")
    require(client.post("/api/uploads", json=offer).raise_for_status().json()["complete"], "lost receipt")
    (item,) = client.get("/api/files").raise_for_status().json()
    require(item["name"] == offer["name"] and item["sha256"] == offer["sha256"], "delivery metadata")
    url = "/api/files/" + item["id"]
    first = client.get(url, params={"length": 512}).raise_for_status()
    second = client.get(url, params={"offset": 512}).raise_for_status()
    require(first.content + second.content == data, "download resume")
    return url


def wait_for_marker(stream, marker, *, settle=False):
    # Emulate the cursor-position report a real terminal sends to ConPTY.
    # A report request may straddle two WebSocket messages.
    probe = b"\x1b[6n"
    output = b""
    deadline = time.monotonic() + 15
    while True:
        found = marker in output
        if found and not settle:
            return
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            raise TimeoutError("Terminal did not become ready")
        try:
            # PSReadLine can query the cursor immediately after the visible
            # prompt. Answer that exchange before sending the first keystroke.
            data = stream.recv(timeout=min(0.4, remaining) if found else remaining)
        except TimeoutError:
            if found:
                return
            raise
        probe_window = output[-(len(probe) - 1) :] + data
        for _ in range(probe_window.count(probe)):
            stream.send(b"\x1b[1;1R")
        output = (output + data)[-65536:]


def terminal_roundtrip(client, tls, manager):
    response = client.post("/api/terminals", json=dict(title="QA", rows=24, cols=90))
    require(response.status_code == 200, "terminal start")
    path = "/api/terminals/" + response.json()["id"]
    try:
        headers = {"Authorization": client.headers["Authorization"]}
        url = (
            str(client.base_url).rstrip("/").replace("https:", "wss:")
            + path
            + "/stream?cols=140&rows=28"
        )
        with connect(url, ssl=tls, additional_headers=headers, proxy=None, open_timeout=15) as stream:
            # Never put the expected answer in the input. Echo alone cannot pass.
            if os.name == "nt":
                wait_for_marker(stream, b">", settle=True)
                command, answer = b"12345*6789\r", str(12345 * 6789).encode()
            else:
                stream.recv(timeout=15)
                command, answer = b"printf 'PAW_%s\\n' CHECK_OK\r", b"PAW_CHECK_OK"
            stream.send(command)
            wait_for_marker(stream, answer)
    except Exception:
        statuses = client.get("/api/terminals").raise_for_status().json()
        alive = any(row["id"] == response.json()["id"] and row["alive"] for row in statuses)
        print("Temporary shell alive after WebSocket failure:", alive, flush=True)
        if manager.windows is not None:
            # Only report numeric failure metadata from this temporary node.
            shell = manager.windows.get(response.json()["id"])
            print(
                "ConPTY worker exit:",
                shell.proc.returncode,
                "output length:",
                len(shell.log.text),
                "prompts:",
                shell.log.text.count("PS "),
                "input seen:",
                "12345" in shell.log.text,
                "answer seen:",
                str(12345 * 6789) in shell.log.text,
                "error marker:",
                "error" in shell.log.text.lower(),
                flush=True,
            )
        raise
    finally:
        require(client.delete(path).status_code == 204, "terminal cleanup")


def reconnect_window(app, root, profile):
    """Exercise the packaged dialog with the temporary node from this check only."""
    from PySide6.QtCore import QTimer
    from PySide6.QtWidgets import QMessageBox

    from desktop.__main__ import DesktopNode, Window

    require(profile.home == root / "node" and profile.settings.address == "127.0.0.1", "test home")
    window = Window(DesktopNode(root / "unused"))
    window.show()
    app.processEvents()

    def confirm_test_folder():
        box = app.activeModalWidget()
        if not isinstance(box, QMessageBox) or box.parent() is not window:
            return
        if str(profile.home) in box.informativeText() and box.checkBox() and not box.checkBox().isChecked():
            box.checkBox().click()
            for option in box.buttons():
                if box.buttonRole(option) == QMessageBox.ButtonRole.AcceptRole:
                    option.click()
                    return
        box.reject()

    def timeout():
        for box in window.findChildren(QMessageBox):
            box.reject()

    timer = QTimer(window)
    timer.setSingleShot(True)
    timer.timeout.connect(timeout)
    try:
        timer.start(5000)
        QTimer.singleShot(0, confirm_test_folder)
        window.confirm_original(profile)
        timer.stop()
        deadline = time.monotonic() + 20
        while window.job and time.monotonic() < deadline:
            app.processEvents()
            time.sleep(0.02)
        require(window.node.serving and window.saved and window.recent.load() == window.saved, "remember dialog")
        return window
    except BaseException:
        window.close()
        raise


def verify(terminal=False):
    os.environ["QT_QPA_PLATFORM"] = "offscreen"
    from desktop.__main__ import DesktopNode, QApplication, Window
    from desktop.node import SetupError, capture_helper, new_settings
    from desktop.recovery import preview_node
    from desktop.view import ROOT, invitation_image

    app = QApplication(["Workspace"])
    if getattr(sys, "frozen", False) and sys.platform == "darwin":
        expected = ROOT / "workspace-bin/tmux"
        require(
            expected.is_file() and Path(shutil.which("tmux") or ".").samefile(expected), "bundled tmux"
        )
    require(capture_helper() is not None, "screen helper")
    require((ROOT / "core/planner.rb").is_file(), "planner")
    require(
        (ROOT / "ios/Workspace/Assets.xcassets/AppIcon.appiconset/AppIcon-Dark-1024.png").is_file(),
        "logo",
    )
    with tempfile.TemporaryDirectory() as folder:
        root = Path(folder).resolve()
        home = root / "node"
        node = DesktopNode(home)
        window = Window(node)
        window.show()
        app.processEvents()
        require(not window.grab().isNull() and not home.exists(), "first launch")
        require(window.idle.isHidden() and window.idle.timer.request is None, "no idle request at launch")
        window.close()

        def settings(*args, **kwargs):
            config = new_settings(*args, **kwargs)
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                config.port = probe.getsockname()[1]
            return config

        node = DesktopNode(home)
        project, roots = sample_session(root)
        with (
            patch.dict(os.environ, {"HOME": str(root), "SHELL": "/bin/sh"} if os.name != "nt" else {}),
            patch("desktop.node.local_address", return_value="127.0.0.1"),
            patch("desktop.node.new_settings", settings),
            patch("device.catalog.roots", return_value=roots),
            patch.dict("device.sessions.COMMANDS", {"OMP": sys.executable}),
        ):
            try:
                node.start(name="Workspace QA", role="primary", terminal=terminal)
                require("sessions" not in node.available(), "skipped project")
                node.add_project(project)
                require("sessions" in node.available(), "first project")
                grants = {"files", "upload", "sessions"}
                if shutil.which("ruby"):
                    grants.add("resume")
                else:
                    try:
                        node.invite(grants | {"resume"})
                    except SetupError:
                        require(not node.settings.resume, "missing Ruby")
                    else:
                        raise RuntimeError("Granted resume without Ruby")
                if terminal:
                    grants.add("terminal")
                invite = node.invite(grants)
                require(not invitation_image(invite).isNull(), "QR")
                tls = ssl.create_default_context(cafile=str(home / "identity.pem"))
                with httpx.Client(
                    base_url=invite["endpoint"], verify=tls, trust_env=False, timeout=25
                ) as client:
                    data = {"name": "QA", "code": invite["code"]}
                    phone = client.post("/api/pair", json=data).raise_for_status().json()
                    require(client.post("/api/pair", json=data).status_code == 401, "one-time invite")
                    client.headers["Authorization"] = "Bearer " + phone["token"]
                    transfer = begin_transfer(client)
                node.close()
                profile = preview_node(home)
                require(profile.pin == invite["pin"] and len(profile.phones) == 1, "original pairing preview")
                restarted = reconnect_window(app, root, profile)
                recent, saved = restarted.recent, restarted.saved
                restarted.close()
                node.start(original=recent.open(saved))
                recent.forget(saved)
                require(recent.load() is None, "forgotten folder")
                require(node.pin == invite["pin"], "restart")
                with httpx.Client(
                    base_url=invite["endpoint"], verify=tls, trust_env=False, timeout=25
                ) as client:
                    client.headers["Authorization"] = "Bearer " + phone["token"]
                    status = client.get("/api/status").raise_for_status().json()
                    require(
                        status["id"] == node.settings.id and set(status["grants"]) == grants, "identity"
                    )
                    require(
                        status.get("peerSetup") is True and status.get("transferRecovery") is True
                        and status.get("pendingUploads") is True,
                        "desktop setup capabilities",
                    )
                    require(client.get("/api/peer-setup").status_code == 404, "setup closed by default")
                    check_resume(client, node, "resume" in grants)
                    second, _ = sample_session(root, "Second", "qa-other")
                    change = node.preview_project(second, "Other")
                    require(len(change.phones) == 1, "review second project access")
                    node.add_reviewed_project(change)
                    status = client.get("/api/status").raise_for_status().json()
                    require(status["projects"] == ["Example", "Other"], "second project")
                    require(set(status["grants"]) == grants - {"resume"}, "no grant changes")
                    sessions = client.get("/api/sessions").raise_for_status().json()["sessions"]
                    require({s["project"] for s in sessions} == {"Example", "Other"}, "live project list")
                    require(not any(s["resumable"] for s in sessions), "still read-only")
                    if "resume" in grants:
                        (record,) = node.store.clients()
                        node.change_permissions(record, node.available(record), grants)
                        (record,) = node.store.clients()
                        require("resume" in record["grants"], "multiple project consent")
                        moved = second.rename(root / "Moved")
                        require("resume" not in node.available(), "missing project stops new grants")
                        node.change_permissions(record, node.available(record), grants - {"resume"})
                        status = client.get("/api/status").raise_for_status().json()
                        require(set(status["grants"]) == grants - {"resume"}, "missing project withdrawal")
                        moved.rename(second)
                    if terminal:
                        terminal_roundtrip(client, tls, node.server.config.app.state.terminals)
                    file_url = finish_transfer(client, *transfer)
                    require(node.store.revoke(phone["id"]), "revoke")
                    require(client.get("/api/status").status_code == 401, "revoked credential")
                    require(client.get(file_url).status_code == 401, "revoked download")
            finally:
                node.close()
    print(
        "Workspace package checked: UI, QR, TLS, pairing, restart, setup closed, file resume, revocation, first project, original folder, shortcut dialog, multiple projects"
        + ", session activity, pending upload recovery, stale cancellation"
        + (", assisted session, missing project withdrawal" if "resume" in grants else ", read-only without Ruby")
        + (", terminal" if terminal else "")
    )
