"""Enforce runtime capabilities in addition to the grants on the invite."""

import os
import shutil
import sys
from pathlib import Path

from fastapi import Depends, HTTPException, Request


def capabilities(settings):
    grants = {"sessions"}
    if settings.monitor is not None:
        grants.add("monitor")
    if settings.projects:
        grants.add("review")
        grants.add("replies")
    if settings.previews or settings.web_projects:
        grants.add("preview")
    if settings.gateway:
        grants.add("chat")
    if settings.resume and settings.projects:
        grants.add("resume")
    if settings.terminal and os.name == "posix" and shutil.which("tmux"):
        grants.add("terminal")
    # The project review hook carries only its own small, frozen module set.
    if (
        settings.terminal
        and sys.platform == "win32"
        and Path(__file__).with_name("windows_terminal.py").is_file()
    ):
        from .windows_terminal import supported as terminal_supported

        if terminal_supported():
            grants.add("terminal")
    if (
        sys.platform == "darwin"
        and settings.capture
        and settings.capture.is_absolute()
        and settings.capture.is_file()
        and os.access(settings.capture, os.X_OK)
    ):
        grants.add("screen")
        if settings.role == "primary" and settings.skydive is not None:
            grants.add("skydive")
    if (
        sys.platform == "win32"
        and settings.capture
        and Path(__file__).with_name("windows_screen.py").is_file()
    ):
        from .windows_screen import WORKER, supported

        if settings.capture == WORKER and supported():
            grants.add("screen")
    if os.name == "posix" and settings.directory.is_dir() and not settings.directory.is_symlink():
        grants.update({"files", "upload"})
    if os.name == "nt" and Path(__file__).with_name("windows_files.py").is_file():
        from . import windows_files

        if (
            windows_files.supported()
            and settings.directory.is_dir()
            and not settings.directory.is_symlink()
        ):
            grants.update({"files", "upload"})
    return grants


def authenticated(request: Request):
    client = request.app.state.store.authenticate(request.headers.get("authorization"))
    if not client:
        raise HTTPException(401, "pairing_required")
    client["grants"] = sorted(set(client["grants"]) & capabilities(request.app.state.settings))
    return client


def requires(grant):
    def check(client=Depends(authenticated)):
        if grant not in client["grants"]:
            raise HTTPException(403, "permission_denied")
        return client

    return check
