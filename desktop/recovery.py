"""Read-only preview of a local Workspace identity explicitly selected by its owner."""

import json
import os
import sqlite3
import ssl
import stat
import time
from contextlib import ExitStack, closing
from dataclasses import dataclass, field
from pathlib import Path

from device.config import Settings
from device.deliveries import root_fd
from device.identity import Store, existing_certificate


class SetupError(Exception):
    """A localizable error the desktop can show without exposing secrets."""


@dataclass(frozen=True)
class OriginalNode:
    home: Path
    settings: Settings = field(repr=False)
    pin: str
    phones: tuple = field(repr=False)
    invites: tuple = field(repr=False)
    folder_id: tuple[int, int]
    database_id: tuple[int, int]

    @property
    def grants(self):
        return {grant for _, items in self.phones for grant in items}


def _file_id(path):
    info = path.lstat()
    if (
        not stat.S_ISREG(info.st_mode)
        or info.st_nlink != 1
        or getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
        or (os.name == "posix" and info.st_uid != os.geteuid())
    ):
        raise SetupError("原节点文件不是本机独立文件。请检查链接和文件归属。")
    return (info.st_dev, info.st_ino)


def _permissions(raw):
    grants = json.loads(raw)
    if not isinstance(grants, list):
        raise ValueError("Invalid permissions")
    Store.validate_grants(set(grants))
    return tuple(sorted(grants))


def locate_node(folder: Path) -> OriginalNode:
    """On macOS the picker can grant a project folder containing a hidden node."""
    if os.name != "posix":
        return preview_node(folder)
    if (
        not folder.is_absolute() or not folder.name or ".." in folder.parts
        or folder == Path.home() or not str(folder).isprintable()
    ):
        raise SetupError("请选择具体的项目目录或原节点目录。")
    markers = {"workspace.sqlite", "identity.pem", "identity.key"}
    excluded = {".git", ".build", "node_modules", "__pycache__", ".venv", ".workspace-venv"}
    flags = os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW
    found = []
    folders, entries = 512, 12000

    def visit(fd, path, depth):
        nonlocal folders, entries
        folders -= 1
        if folders < 0:
            raise SetupError("目录过大。请选更接近原节点的文件夹。")
        info = os.fstat(fd)
        if info.st_dev != volume or info.st_uid != os.geteuid():
            return
        names = set()
        for marker in markers:
            try:
                os.stat(marker, dir_fd=fd, follow_symlinks=False)
                names.add(marker)
            except FileNotFoundError:
                pass
        if names:
            # Never descend into a damaged node looking for a backup to substitute.
            if names == markers or depth == 3:
                found.append((path, (info.st_dev, info.st_ino)))
                if len(found) > 1:
                    raise SetupError("找到多个节点。请直接选择原节点目录，避免误用备份。")
            return
        if not depth:
            return
        children = []
        with os.scandir(fd) as listing:
            for item in listing:
                entries -= 1
                if entries < 0:
                    raise SetupError("目录过大。请选更接近原节点的文件夹。")
                if item.name not in excluded and item.is_dir(follow_symlinks=False):
                    children.append(item.name)
        for name in children:
            child = os.open(name, flags, dir_fd=fd)
            try:
                visit(child, path / name, depth - 1)
            finally:
                os.close(child)

    try:
        with ExitStack() as stack:
            fd = None
            for part in folder.parts:
                fd = os.open(part, flags, dir_fd=fd)
                stack.callback(os.close, fd)
            volume = os.fstat(fd).st_dev
            visit(fd, folder, 3)
    except OSError as exc:
        raise SetupError("未能安全检查所选目录。请直接选择原节点目录，避开链接。") from exc
    if not found:
        raise SetupError("所选目录及下三层中未找到原配置和配对库。请选更接近原节点的文件夹。")
    path, identity = found[0]
    if not str(path).isprintable():
        raise SetupError("原目录名称无法安全显示。")
    original = preview_node(path)
    if original.folder_id != identity:
        raise SetupError("查找时目录发生变化。请重新选择原节点。")
    return original


def preview_node(home: Path) -> OriginalNode:
    """Never initialize settings, issue credentials or open a listener during selection."""
    try:
        if not home.is_absolute() or not home.name or home.resolve(strict=True) != home:
            raise SetupError("请选择原节点数据目录，不能选择链接或上级目录。")
        with root_fd(home):
            info = home.stat()
            for name in ("config.json", "identity.pem", "identity.key"):
                _file_id(home / name)
            db = home / "workspace.sqlite"
            database_id = _file_id(db)
            for suffix in ("-wal", "-shm", "-journal"):
                try:
                    _file_id(db.with_name(db.name + suffix))
                except FileNotFoundError:
                    pass
            settings = Settings.load(home)
            if settings.via_host or settings.gateway or settings.skydive or settings.role == "host":
                raise SetupError("中继、智能体主机及外部桌面桥接请使用原服务的启动方式。")
            pin = existing_certificate(home, settings)
            tls = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
            tls.load_cert_chain(home / "identity.pem", home / "identity.key", password=b"")
            # An inactive WAL database must not gain -shm or -wal files on cancel.
            # Include the live WAL when previewing an already running service.
            uri = db.as_uri() + "?mode=ro"
            if not db.with_name(db.name + "-wal").exists():
                uri += "&immutable=1"
            with closing(sqlite3.connect(uri, uri=True, timeout=2)) as conn:
                conn.execute("PRAGMA trusted_schema=OFF")
                conn.execute("BEGIN")
                phones = tuple(
                    (cid, _permissions(raw))
                    for cid, raw in conn.execute(
                        "SELECT id, grants FROM clients WHERE revoked IS NULL AND hash IS NOT NULL ORDER BY id"
                    )
                )
                invites = tuple(
                    (expires, _permissions(raw))
                    for expires, raw in conn.execute(
                        "SELECT expires, grants FROM invites WHERE expires > ? ORDER BY expires, grants",
                        (int(time.time()),),
                    )
                )
            return OriginalNode(
                home, settings, pin, phones, invites, (info.st_dev, info.st_ino), database_id
            )
    except FileNotFoundError as exc:
        raise SetupError("该目录缺少原配置、证书、私钥或配对库。请选择完整的原节点目录。") from exc
    except PermissionError as exc:
        raise SetupError("无法访问原节点目录。请核对本机目录权限和文件归属。") from exc
    except (OSError, ValueError, TypeError, RuntimeError, sqlite3.Error) as exc:
        raise SetupError("无法核对原节点身份或配对库。请检查所选目录是否完整。") from exc
