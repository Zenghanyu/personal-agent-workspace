"""Loopback-only resumed session for iOS UI checks. No real CLI or model calls."""

import argparse
import json
import os
import sys
import time
from pathlib import Path
from tempfile import TemporaryDirectory
from unittest.mock import patch

import uvicorn

from device import interactive
from device.api import create_app
from device.config import Settings
from device.identity import Store
from device.task_files import GRANTS
from device.test_task_files import SCRIPT


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--home", type=Path, required=True)
    home = parser.parse_args().home.resolve(strict=True)
    os.umask(0o077)
    settings = Settings.load(home)
    clients = Store(home).clients()
    project = home / "QA"
    if not (
        settings.name == "Workspace Output QA"
        and settings.address == "127.0.0.1"
        and not settings.via_host
        and settings.projects == {"QA": project}
        and settings.resume
        and not any(
            [
                settings.previews,
                settings.web_projects,
                settings.gateway,
                settings.push,
                settings.terminal,
                settings.capture,
            ]
        )
        and not project.is_symlink()
        and not any(project.iterdir())
        and settings.directory.resolve() == home / "deliveries"
        and not settings.directory.is_symlink()
        and (not clients or len(clients) == 1 and set(clients[0]["grants"]) == GRANTS)
    ):
        parser.error("Use a dedicated Workspace Output QA loopback node with an empty QA project")
    with TemporaryDirectory(dir=home) as directory:
        path = Path(directory) / "sample.jsonl"
        path.write_text(
            json.dumps(dict(type="session", id="test-omp", cwd=str(project)))
            + "\n"
            + json.dumps(dict(type="message", message=dict(role="assistant", stopReason="stop")))
            + "\n"
        )
        os.utime(path, (time.time() - 90,) * 2)
        with (
            patch("device.catalog.roots", return_value={"OMP": Path(directory)}),
            patch.dict("device.sessions.COMMANDS", {"OMP": sys.executable}),
            patch("device.interactive.adapter", return_value=(interactive.omp, ["-u", "-c", SCRIPT])),
        ):
            app = create_app(home, settings)
            uvicorn.run(
                app,
                host="127.0.0.1",
                port=settings.port,
                ssl_keyfile=str(home / "identity.key"),
                ssl_certfile=str(home / "identity.pem"),
                log_level="warning",
                access_log=False,
                proxy_headers=False,
            )


if __name__ == "__main__":
    main()
