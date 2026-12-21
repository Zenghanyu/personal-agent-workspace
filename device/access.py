"""Enforce runtime capabilities in addition to the grants on the invite."""

import os
import shutil

from fastapi import Depends, HTTPException, Request


def capabilities(settings):
    grants = {"sessions", "files", "upload"}
    if settings.gateway:
        grants.add("chat")
    if settings.resume and settings.projects:
        grants.add("resume")
    if settings.terminal and os.name == "posix" and shutil.which("tmux"):
        grants.add("terminal")
    if settings.capture:
        grants.add("screen")
    if settings.previews:
        grants.add("preview")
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
