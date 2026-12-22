"""Offline installation check. Never open an existing node or call Tailscale."""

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


def terminal_roundtrip(client, tls):
    response = client.post("/api/terminals", json=dict(title="QA", rows=24, cols=90))
    require(response.status_code == 200, "terminal start")
    path = "/api/terminals/" + response.json()["id"]
    try:
        headers = {"Authorization": client.headers["Authorization"]}
        url = str(client.base_url).rstrip("/").replace("https:", "wss:") + path + "/stream"
        with connect(url, ssl=tls, additional_headers=headers, proxy=None, open_timeout=15) as stream:
            # Split the marker so an echoed command alone never passes the check.
            command = (
                b"Write-Output ('PAW_' + 'CHECK_OK')\r"
                if os.name == "nt"
                else b"printf 'PAW_%s\\n' CHECK_OK\r"
            )
            stream.recv(timeout=15)
            stream.send(command)
            output = b""
            deadline = time.monotonic() + 15
            while b"PAW_CHECK_OK" not in output:
                require(time.monotonic() < deadline, "terminal echo")
                output = (output + stream.recv(timeout=15))[-65536:]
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
                        terminal_roundtrip(client, tls)
                    require(node.store.revoke(phone["id"]), "revoke")
                    require(client.get("/api/status").status_code == 401, "revoked credential")
            finally:
                node.close()
    print(
        "Workspace package checked: UI, QR, TLS, pairing, restart, revocation"
        + (", terminal" if terminal else "")
    )
