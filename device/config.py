"""Per-user configuration. Services listen on one tailnet address or loopback."""

import ipaddress
import json
import os
import platform
import re
import subprocess
import sys
import tempfile
import uuid
from pathlib import Path
from typing import Literal

from pydantic import BaseModel, ConfigDict, Field, field_validator, model_validator


def current_project(folder: Path | None) -> bool:
    """Setup stores resolved roots. Don't follow a later redirect of any ancestor."""
    try:
        return bool(
            folder
            and folder.is_absolute()
            and folder.is_dir()
            and not folder.is_symlink()
            and folder.resolve(strict=True) == folder
        )
    except (OSError, RuntimeError, ValueError):
        return False


class PushSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")
    key: Path
    key_id: str = Field(pattern=r"^[A-Z0-9]{10}$")
    team_id: str = Field(pattern=r"^[A-Z0-9]{10}$")
    topic: str = Field(
        default="app.personalagent.workspace",
        max_length=155,
        pattern=r"^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)+$",
    )
    environment: Literal["development", "production"]


class MonitorSource(BaseModel):
    model_config = ConfigDict(extra="forbid")
    kind: Literal["service", "user-service", "container", "log"]
    name: str = Field(pattern=r"^[a-zA-Z0-9_][a-zA-Z0-9_.@-]{0,126}$")

    @model_validator(mode="after")
    def simple_names(self):
        if self.kind == "log" and not self.name.endswith(".log"):
            raise ValueError("Only dedicated .log files are supported")
        if self.kind == "container" and "@" in self.name:
            raise ValueError("Invalid container name")
        return self


class MonitorSettings(BaseModel):
    model_config = ConfigDict(extra="forbid")
    sources: dict[str, MonitorSource] = Field(default_factory=dict, max_length=24)

    @field_validator("sources")
    @classmethod
    def labels(cls, value):
        if any(not re.fullmatch(r"[\w-][\w .-]{0,51}", label) for label in value):
            raise ValueError("Supply short display names")
        return value


class DesktopHelper(BaseModel):
    model_config = ConfigDict(extra="forbid")
    path: Path
    sha256: str = Field(pattern=r"^[0-9a-f]{64}$")

    @field_validator("path")
    @classmethod
    def absolute(cls, path):
        if not path.is_absolute():
            raise ValueError("Use an absolute path")
        return path


class Settings(BaseModel):
    model_config = ConfigDict(extra="forbid")
    id: str = Field(default_factory=lambda: str(uuid.uuid4()))
    name: str = Field(default_factory=platform.node, max_length=80, min_length=1)
    role: Literal["primary", "secondary", "host"] = "secondary"
    address: str = "127.0.0.1"
    via_host: str | None = None
    port: int = Field(default=17443, ge=1024, le=65535)
    directory: Path = Field(default_factory=lambda: Path.home() / ".paw" / "deliveries")
    projects: dict[str, Path] = Field(default_factory=dict)
    previews: dict[str, str] = Field(default_factory=dict)
    web_projects: list[str] = Field(default_factory=list, max_length=32)
    gateway: Path | None = None
    chat_models: list[Literal["deepseek/deepseek-flash", "deepseek/deepseek-v4-pro"]] = Field(
        default_factory=list, max_length=2
    )
    capture: Path | None = None
    skydive: DesktopHelper | None = None
    terminal: bool = False
    resume: bool = False
    push: PushSettings | None = None
    monitor: MonitorSettings | None = None

    @field_validator("address")
    @classmethod
    def private_address(cls, value):
        ip = ipaddress.IPv4Address(value)
        if ip != ipaddress.IPv4Address("127.0.0.1") and ip not in ipaddress.IPv4Network("100.64.0.0/10"):
            raise ValueError("Choose this machine's Tailscale IPv4 address or loopback")
        return str(ip)

    @model_validator(mode="after")
    def validate_relay(self):
        if self.skydive is not None and (self.role != "primary" or not self.capture):
            raise ValueError("Desktop work requires a primary computer with screen viewing")
        if self.via_host is not None:
            if self.address != "127.0.0.1":
                raise ValueError("A forwarded node must listen only on loopback")
            if ipaddress.IPv4Address(self.via_host) not in ipaddress.IPv4Network("100.64.0.0/10"):
                raise ValueError("The relay must be the host's Tailscale IPv4 address")
        if len(self.previews) > 48 or not set(self.web_projects) <= self.projects.keys():
            raise ValueError("Web discovery requires an authorized project")
        for name, origin in self.previews.items():
            if not name.strip() or len(name) > 80 or not name.isprintable():
                raise ValueError("Use a short display name")
            match = re.fullmatch(r"http://127\.0\.0\.1:([1-9][0-9]{3,4})", origin)
            if (
                not match
                or not 1024 <= int(match.group(1)) <= 65535
                or int(match.group(1)) in (self.port, 18789)
            ):
                raise ValueError("Use a fixed loopback web port, separate from Workspace and OpenClaw")
        return self

    @property
    def endpoint(self):
        return f"https://{self.via_host or self.address}:{self.port}"

    @classmethod
    def load(cls, home: Path):
        return cls.model_validate_json((home / "config.json").read_text(encoding="utf-8"))

    def initialize(self, home: Path):
        ensure_private(home)
        with (home / "config.json").open("x", encoding="utf-8") as file:
            json.dump(self.model_dump(mode="json"), file, indent=2, ensure_ascii=False)
        self.directory.mkdir(parents=True, exist_ok=True, mode=0o700)

    def replace(self, home: Path, **changes):
        """Validate the entire configuration before atomically publishing local edits."""
        ensure_private(home)
        new = Settings.model_validate({**self.model_dump(), **changes})
        path = home / "config.json"
        if path.is_symlink() or self != Settings.load(home):
            raise ValueError("Configuration changed, reload before updating")
        with tempfile.NamedTemporaryFile("w", dir=home, encoding="utf-8", delete=False) as output:
            output.write(new.model_dump_json(indent=2))
            output.flush()
            os.fsync(output.fileno())
        try:
            os.replace(output.name, path)
        finally:
            Path(output.name).unlink(missing_ok=True)
        return new


def ensure_private(home: Path):
    home.mkdir(mode=0o700, parents=True, exist_ok=True)
    if os.name == "posix" and (home.is_symlink() or home.stat().st_mode & 0o077):
        raise PermissionError(f"Expected a private directory (0700): {home}")


def tailscale_cli(system, env):
    """Resolve an executable without involving the shell or the working directory."""
    windows = system == "win32"
    binary = "tailscale.exe" if windows else "tailscale"
    candidates = []
    if windows:
        for key in ("PROGRAMW6432", "PROGRAMFILES"):
            if env.get(key):
                candidates.append(Path(env[key]) / "Tailscale" / binary)
    for entry in env.get("PATH", os.defpath).split(os.pathsep):
        folder = Path(entry)
        if folder.is_absolute():
            candidates.append(folder / binary)
    if system == "darwin":
        candidates.append(Path("/Applications/Tailscale.app/Contents/MacOS/Tailscale"))
    for path in candidates:
        if path.is_absolute() and path.is_file() and os.access(path, os.X_OK):
            return str(path)
    raise FileNotFoundError("Tailscale command unavailable")


def tailnet_ip():
    keys = (
        "HOME", "PATH", "USER", "LOGNAME", "LANG", "TMPDIR", "XDG_RUNTIME_DIR",
        "SYSTEMROOT", "WINDIR", "TEMP", "TMP", "USERPROFILE", "LOCALAPPDATA",
        "APPDATA", "PROGRAMFILES", "PROGRAMW6432", "PROGRAMDATA",
    )
    env = {key: os.environ[key] for key in keys if key in os.environ}
    if sys.platform == "darwin":
        env["TAILSCALE_BE_CLI"] = "1"
    result = subprocess.run(
        [tailscale_cli(sys.platform, env), "ip", "-4"],
        env=env,
        check=True,
        timeout=10,
        text=True,
        capture_output=True,
        stdin=subprocess.DEVNULL,
        creationflags=subprocess.CREATE_NO_WINDOW if os.name == "nt" else 0,
    )
    return str(ipaddress.IPv4Address(result.stdout.strip()))
