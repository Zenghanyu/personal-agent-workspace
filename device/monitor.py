"""Local, read-only diagnostics. The client can only select an opaque log id."""

import hashlib
import os
import re
import shutil
import stat
import subprocess
import sys
import threading
import time
from contextlib import suppress
from pathlib import Path

import psutil
from fastapi import APIRouter, Depends, HTTPException, Request

from .access import authenticated, requires
from .config import MonitorSettings, MonitorSource, Settings, ensure_private

router = APIRouter()
MAX_TAIL = 32768
MAX_LINES = 80
WATCH = requires("monitor")


def configure(home: Path, settings: Settings, operation: str, label=None, name=None):
    if operation in {"enable", "disable", "list"}:
        if label is not None or name is not None:
            raise ValueError("No label expected")
    elif not label or (operation == "remove") != (name is None):
        raise ValueError("Expected label and local name")
    sources = dict(settings.monitor.sources) if settings.monitor else {}
    if operation == "list":
        print(settings.monitor.model_dump_json(indent=2) if settings.monitor else "disabled")
        return
    if operation == "remove":
        if label not in sources:
            raise ValueError("Unknown label")
        sources.pop(label)
    elif operation not in {"enable", "disable"}:
        if settings.monitor is None:
            raise ValueError("Enable diagnostics first")
        sources[label] = MonitorSource(kind=operation, name=name)
    config = None if operation == "disable" else MonitorSettings(sources=sources)
    if config and any(spec.kind == "log" for spec in sources.values()):
        if os.name != "posix":
            raise ValueError("A private POSIX log directory is required")
        ensure_private(home / "monitor-logs")
    settings.replace(home, monitor=config)
    print("Restart this Workspace node to apply changes. Grant monitor separately to selected pairings.")


def processes():
    """Only the account running Workspace. No arguments, owners, paths or environment variables."""
    owner = psutil.Process().username()
    sampled = []
    for process in psutil.process_iter():
        with suppress(psutil.Error, OSError):
            if process.username() != owner:
                continue
            process.cpu_percent()
            sampled.append(process)
    time.sleep(0.17)
    rows = []
    for process in sampled:
        with suppress(psutil.Error, OSError):
            if not process.is_running() or process.username() != owner:
                continue
            with process.oneshot():
                name = "".join(c for c in Path(process.name()).name[:80] if c.isprintable())
                rows.append(
                    dict(
                        pid=process.pid,
                        name=name or "—",
                        memory=process.memory_info().rss,
                        cpu=max(0, process.cpu_percent()),
                        state=process.status(),
                    )
                )
    # Present the union of the most active and largest processes, with a fixed response size.
    chosen = {}
    for key in ("cpu", "memory"):
        for row in sorted(rows, key=lambda r: r[key], reverse=True)[:20]:
            chosen[row["pid"]] = row
    return dict(total=len(rows), cores=psutil.cpu_count() or 1, processes=list(chosen.values()))


def command(args):
    env = {"PATH": "/usr/bin:/bin:/usr/local/bin:/opt/homebrew/bin", "LC_ALL": "C"}
    for key in ("HOME", "XDG_RUNTIME_DIR"):
        if key in os.environ:
            env[key] = os.environ[key]
    try:
        result = subprocess.run(
            args,
            shell=False,
            text=True,
            errors="replace",
            timeout=1.5,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.DEVNULL,
            env=env,
        )
    except (OSError, subprocess.TimeoutExpired):
        return []
    return (
        result.stdout.splitlines() if result.returncode == 0 and len(result.stdout) <= 1_048_576 else []
    )


def service_states(names, user):
    if not names:
        return {}
    found = {}
    if sys.platform == "darwin":
        # The current user's launchd domain only. No job descriptors or command lines.
        if not user:
            return {}
        for line in command(["/bin/launchctl", "list"]):
            fields = line.split(None, 2)
            if len(fields) == 3 and fields[2] in names:
                found[fields[2]] = (
                    "running" if fields[0].isdigit() else ("stopped" if fields[1] == "0" else "failed")
                )
    elif sys.platform == "win32" and not user:
        for name in names:
            with suppress(psutil.Error, OSError):
                status = psutil.win_service_get(name).status()
                found[name] = status if status in {"running", "paused", "stopped"} else "unknown"
    elif sys.platform.startswith("linux"):
        units = {n if n.endswith(".service") else n + ".service": n for n in names}
        args = ["/usr/bin/systemctl"] + (["--user"] if user else [])
        lines = command(
            [*args, "show", "--no-pager", "--property=Id,LoadState,ActiveState", "--", *units]
        )
        item = {}
        for line in [*lines, ""]:
            if line:
                key, _, value = line.partition("=")
                item[key] = value
                continue
            name = units.get(item.get("Id"))
            if name and item.get("LoadState") == "loaded":
                found[name] = {
                    "active": "running",
                    "failed": "failed",
                    "inactive": "stopped",
                    "activating": "starting",
                    "deactivating": "stopping",
                    "reloading": "starting",
                }.get(item.get("ActiveState"), "unknown")
            item = {}
    return found


def container_states(names):
    if not names or os.name != "posix":
        return {}
    binary = shutil.which("docker", path="/usr/bin:/usr/local/bin:/opt/homebrew/bin")
    if not binary:
        return {}
    # Never inherit a remote Docker context, TCP daemon or a path supplied by a client.
    args = [
        binary,
        "--host",
        "unix:///var/run/docker.sock",
        "container",
        "ls",
        "--all",
        "--format",
        "{{.Names}}\t{{.State}}",
    ]
    states = {"running", "paused", "restarting", "exited", "dead", "created", "removing"}
    found = {}
    for line in command(args):
        name, _, state = line.partition("\t")
        if name in names:
            found[name] = state if state in states else "unknown"
    return found


def key(label, source):
    return hashlib.sha256(f"{label}\n{source.kind}\n{source.name}".encode()).hexdigest()[:24]


def sources(config):
    values = list(config.sources.values())
    groups = {}
    for kind in ("service", "user-service", "container"):
        names = {s.name for s in values if s.kind == kind}
        groups[kind] = (
            container_states(names)
            if kind == "container"
            else service_states(names, kind == "user-service")
        )
    return [
        dict(
            id=key(label, spec),
            label=label,
            kind=spec.kind,
            state=groups.get(spec.kind, {}).get(spec.name, "unknown"),
        )
        for label, spec in config.sources.items()
    ]


# Additional defense for operator-curated logs. Arbitrary system logs must never be exposed here.
SENSITIVE = re.compile(
    r"(?i)(?:authorization|bearer|cookie|password|passwd|secret|token|api[-_ ]?key|credentials?|"
    r"ssh-(?:rsa|ed25519)|private key|sk-[a-z0-9_-]{8}|https?://|[a-z0-9_+/=-]{32,})"
)


def log_tail(home, name):
    if os.name != "posix" or not re.fullmatch(r"[A-Za-z0-9_][A-Za-z0-9_.@-]{0,122}\.log", name):
        raise OSError("unavailable")
    root = os.open(home / "monitor-logs", os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
    try:
        folder = os.fstat(root)
        if folder.st_uid != os.geteuid() or folder.st_mode & 0o077:
            raise OSError("log directory permissions")
        fd = os.open(name, os.O_RDONLY | os.O_NOFOLLOW | os.O_NONBLOCK, dir_fd=root)
    finally:
        os.close(root)
    try:
        info = os.fstat(fd)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_nlink != 1
            or info.st_uid != os.geteuid()
            or info.st_mode & 0o077
        ):
            raise OSError("log file permissions")
        start = max(0, info.st_size - MAX_TAIL)
        raw = os.pread(fd, MAX_TAIL, start).decode("utf-8", "replace")
    finally:
        os.close(fd)
    if "\0" in raw:
        raise OSError("binary file")
    entries = raw.splitlines()[1 if start else 0 :]
    output = []
    for line in entries[-MAX_LINES:]:
        printable = "".join(c for c in line if c.isprintable())
        if SENSITIVE.search(printable):
            output.append("[已隐藏敏感内容]")
        else:
            output.append(printable[:320])
    return dict(
        lines=output,
        truncated=bool(start or len(entries) > MAX_LINES or any(len(s) > 320 for s in entries)),
    )


class Monitor:
    def __init__(self, home, config):
        self.home = home
        self.config = config
        self.lock = threading.Lock()
        self.last = None
        self.sampled = 0.0

    def snapshot(self):
        with self.lock:
            if self.last is None or time.monotonic() - self.sampled >= 3:
                try:
                    current = processes()
                except (psutil.Error, OSError):
                    raise HTTPException(503, "monitor_unavailable") from None
                self.last = dict(timestamp=time.time(), **current, sources=sources(self.config))
                self.sampled = time.monotonic()
            return self.last

    def read(self, identifier):
        for label, source in self.config.sources.items():
            if source.kind == "log" and key(label, source) == identifier:
                try:
                    return log_tail(self.home, source.name)
                except (ValueError, OSError):
                    raise HTTPException(409, "log_unavailable") from None
        raise HTTPException(404, "unknown_log")


def checked(request, client, payload):
    # Sampling can take several seconds. A revoked client must not receive the result.
    if WATCH(authenticated(request))["id"] != client["id"]:
        raise HTTPException(403, "permission_denied")
    return payload


@router.get("/api/monitor")
def summary(request: Request, client=Depends(WATCH)):
    return checked(request, client, request.app.state.monitor.snapshot())


@router.get("/api/monitor/logs/{identifier}")
def log(request: Request, identifier: str, client=Depends(WATCH)):
    return checked(request, client, request.app.state.monitor.read(identifier))
