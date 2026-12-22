"""Read-only preview of a local Workspace identity explicitly selected by its owner."""

import json
import os
import sqlite3
import ssl
import stat
import time
from contextlib import closing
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
