"""Offline installation check. Never open an existing node or call Tailscale."""

import hashlib
import os
import shutil
import socket
import ssl
import sys
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

import httpx
from websockets.sync.client import connect


def require(success, stage):
    if not success:
        raise RuntimeError("Workspace package check failed at " + stage)


def upload_part(client, path, offset, data):
    response = client.post(
        path + "/parts",
        params={"offset": offset},
        content=data,
        headers={"Content-Type": "application/octet-stream"},
    ).raise_for_status()
    require(response.json()["offset"] == offset + len(data), "upload offset")


def begin_transfer(client):
    data = bytes(range(256)) * 4
    offer = dict(name="测试 1.bin", size=len(data), sha256=hashlib.sha256(data).hexdigest())
    job = client.post("/api/uploads", json=offer).raise_for_status().json()
    path = "/api/uploads/" + job["id"]
    upload_part(client, path, 0, data[:512])
    require(client.get("/api/files").raise_for_status().json() == [], "partial file hidden")
    return path, offer, data


def finish_transfer(client, path, offer, data):
    job = client.post("/api/uploads", json=offer).raise_for_status().json()
    require("/api/uploads/" + job["id"] == path and job["offset"] == 512, "upload resume")
    upload_part(client, path, 512, data[512:])
    require(client.post(path + "/finish").raise_for_status().json()["complete"], "upload finish")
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


def verify(terminal=False):
    os.environ["QT_QPA_PLATFORM"] = "offscreen"
    from desktop.__main__ import DesktopNode, QApplication, Window
    from desktop.node import capture_helper, new_settings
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
        window.close()

        def settings(*args, **kwargs):
            config = new_settings(*args, **kwargs)
            with socket.socket() as probe:
                probe.bind(("127.0.0.1", 0))
                config.port = probe.getsockname()[1]
            return config

        node = DesktopNode(home)
        with (
            patch.dict(os.environ, {"HOME": str(root), "SHELL": "/bin/sh"} if os.name != "nt" else {}),
            patch("desktop.node.local_address", return_value="127.0.0.1"),
            patch("desktop.node.new_settings", settings),
        ):
            try:
                node.start(name="Workspace QA", role="primary", terminal=terminal)
                grants = {"files", "upload"}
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
                node.start()
                require(node.pin == invite["pin"], "restart")
                with httpx.Client(
                    base_url=invite["endpoint"], verify=tls, trust_env=False, timeout=25
                ) as client:
                    client.headers["Authorization"] = "Bearer " + phone["token"]
                    status = client.get("/api/status").raise_for_status().json()
                    require(
                        status["id"] == node.settings.id and set(status["grants"]) == grants, "identity"
                    )
                    if terminal:
                        terminal_roundtrip(client, tls, node.server.config.app.state.terminals)
                    file_url = finish_transfer(client, *transfer)
                    require(node.store.revoke(phone["id"]), "revoke")
                    require(client.get("/api/status").status_code == 401, "revoked credential")
                    require(client.get(file_url).status_code == 401, "revoked download")
            finally:
                node.close()
    print(
        "Workspace package checked: UI, QR, TLS, pairing, restart, file resume, revocation"
        + (", terminal" if terminal else "")
    )
