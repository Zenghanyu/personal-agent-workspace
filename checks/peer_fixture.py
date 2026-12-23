"""Isolated offscreen approvals for one synthetic server, never an operator's desktop."""

import argparse
import contextlib
import os
import tempfile
import time
from pathlib import Path
from unittest.mock import patch

from checks.cache_fixture import caches, invite
from desktop.__main__ import QApplication, Window
from desktop.node import DesktopNode
from desktop.peer_dialog import PeerDialog
from desktop.test_node import ephemeral_settings
from device.cache_peers import CachePeer
from device.identity import certificate


def disposable(root, host, stack):
    node = DesktopNode(root / ("target" if host else "computer"))
    cfg = ephemeral_settings(node.home, "127.0.0.1", "QA Server" if host else "QA Computer", "primary")
    if host:
        cfg.role = "host"
        cfg.gateway = root / "unused.json"
    else:
        project = root / "sample"
        project.mkdir()
        cfg.projects = {"sample": project}
        cfg.resume = True
    cfg.initialize(node.home)
    certificate(node.home, cfg)
    node.start()
    stack.callback(node.close)
    return node


def run(root, folder, stack):
    stack.enter_context(patch("desktop.node.local_address", return_value="127.0.0.1"))
    stack.enter_context(patch("device.catalog.roots", return_value={}))
    app = QApplication(["Workspace"])
    app.setQuitOnLastWindowClosed(False)
    origin, target = (disposable(root, host, stack) for host in (False, True))
    peer = CachePeer.describe(target.home, target.settings)
    for node, path, grants in (
        (origin, "LinkOrigin.json", ["files", "resume", "sessions"]),
        (target, "LinkTarget.json", ["files", "upload", "chat"]),
    ):
        invite(folder, path, node.settings, node.server.config.app.state, grants)
    print("Ready for link setup tests", flush=True)
    timeout = time.monotonic() + 240

    def wait(until):
        while not until():
            if time.monotonic() > timeout:
                raise TimeoutError("Timed out waiting for simulator")
            app.processEvents()
            time.sleep(0.05)

    wait(lambda: len(origin.store.clients()) == len(target.store.clients()) == 1)
    window = Window(origin)
    stack.callback(window.close)
    window.show()
    window.list_clients(origin.store.clients())
    dialog = PeerDialog(window, window.clients[0])
    stack.callback(dialog.close)
    dialog.show()
    for index, purpose in enumerate(("cache", "coordinator")):
        dialog.purpose.setCurrentIndex(index)
        dialog.start.click()
        assert dialog.timer.isActive() and dialog.kind == purpose
        print("Receiving", purpose, flush=True)
        wait(lambda: dialog.proposal is not None)
        assert dialog.proposal.purpose == purpose
        assert dialog.proposal.profile == peer.model_dump_json()
        assert peer.pin[:12] in dialog.details.text() and peer.pin[-12:] in dialog.details.text()
        assert not origin.links.entries(purpose)
        delay = time.monotonic() + (26 if index == 0 else 6)
        wait(lambda delay=delay: time.monotonic() >= delay)
        # Only this disposable window and pre-checked synthetic server have an automatic answer.
        with patch.object(window, "confirm", return_value=True):
            dialog.accept_peer.click()
        assert [e.peer for e in origin.links.entries(purpose)] == [peer]
        assert len(origin.links.entries("coordinator")) == index
        assert len(origin.links.entries("cache")) == 1
        print("Verified phone and desktop identity for", purpose, flush=True)
        delay = time.monotonic() + 9
        wait(lambda delay=delay: time.monotonic() >= delay)
    for node in (origin, target):
        for client in node.store.clients():
            node.store.revoke(client["id"])
        assert not node.store.clients()
    print("Temporary pairings removed", flush=True)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--sim", required=True)
    args = parser.parse_args()
    os.umask(0o077)
    os.environ["QT_QPA_PLATFORM"] = "offscreen"
    directory = caches(args.sim, "Workspace Link Setup QA")
    with tempfile.TemporaryDirectory() as scratch, contextlib.ExitStack() as stack:
        run(Path(scratch).resolve(), directory, stack)
