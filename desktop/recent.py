"""One opt-in local shortcut. Loading it never visits the referenced directory."""

import hashlib
import json
import os
import re
import tempfile
from contextlib import contextmanager
from pathlib import Path

from pydantic import BaseModel, ConfigDict, Field, field_validator
from PySide6.QtCore import QLockFile

from desktop.recovery import SetupError, preview_node
from device.deliveries import entry, root_fd


class Shortcut(BaseModel):
    model_config = ConfigDict(extra="forbid", strict=True, frozen=True)
    location: str = Field(max_length=8192, repr=False)
    identity: str = Field(pattern="^[a-f0-9]{64}$", repr=False)

    @field_validator("location")
    @classmethod
    def local(cls, value):
        path = Path(value)
        if (
            not value.isprintable() or not path.is_absolute() or not path.name
            or ".." in path.parts or str(path) != value or value.startswith("//")
            or (os.name == "nt" and not re.fullmatch("[a-zA-Z]:", path.drive))
        ):
            raise ValueError("Invalid local directory")
        return value

    @classmethod
    def for_node(cls, original):
        config = original.settings
        # A change of phone permissions is expected. Show the current grants at every confirmation.
        binding = [str(original.home), original.folder_id, original.database_id,
                   config.id, original.pin, config.address, config.port, config.role]
        return cls(location=str(original.home), identity=hashlib.sha256(json.dumps(binding).encode()).hexdigest())

    def preview(self):
        original = preview_node(Path(self.location))
        if self != Shortcut.for_node(original):
            raise SetupError("目录、配对库或设备身份已变化。请与手机核对后重新选择原目录。")
        return original


class RecentNode:
    """Keep the shortcut separate from the default node and its pairing database."""

    def __init__(self, root):
        self.root = root
        self.file = root / "recent.json"

    def load(self):
        try:
            with root_fd(self.root) as folder, entry(folder, self.file.name) as (stream, info):
                if info.st_size > 65536 or (os.name == "posix" and info.st_mode & 0o077):
                    raise ValueError("Invalid shortcut")
                return Shortcut.model_validate_json(stream.read(65537))
        except FileNotFoundError:
            return None
        except (ValueError, OSError) as exc:
            raise SetupError("无法核对上次的目录记录。仍可手动打开原节点目录。") from exc

    def open(self, expected):
        if not expected or self.load() != expected:
            raise SetupError("已记住的目录发生变化。请重新打开窗口。")
        return expected.preview()

    @contextmanager
    def _edit(self, previous):
        with root_fd(self.root):
            lock = QLockFile(str(self.root / "recent.lock"))
            if not lock.tryLock(0):
                raise ValueError("Shortcut in use")
            try:
                if self.load() != previous:
                    raise ValueError("Shortcut changed")
                yield
            finally:
                lock.unlock()

    def save(self, original, previous):
        try:
            item = Shortcut.for_node(original)
            self.root.mkdir(mode=0o700, exist_ok=True)
            with self._edit(previous):
                temp = None
                try:
                    with tempfile.NamedTemporaryFile(dir=self.root, delete=False) as stream:
                        temp = Path(stream.name)
                        stream.write(item.model_dump_json().encode())
                    os.replace(temp, self.file)
                finally:
                    if temp is not None:
                        temp.unlink(missing_ok=True)
            return item
        except (SetupError, ValueError, OSError) as exc:
            raise SetupError("已连接，但未能记住目录。下次请手动选择。") from exc

    def forget(self, expected):
        try:
            with self._edit(expected):
                self.file.unlink()
        except (SetupError, ValueError, OSError) as exc:
            raise SetupError("无法移除目录记录，请重新打开窗口核对。") from exc
