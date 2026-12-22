"""Load the local key for a single feature in the private Workspace directory."""

import os
import stat

from cryptography.fernet import Fernet


def private_cipher(path, create=False):
    if create and not path.exists():
        fd = os.open(path, os.O_CREAT | os.O_EXCL | os.O_WRONLY, 0o600)
        with os.fdopen(fd, "wb") as f:
            f.write(Fernet.generate_key())
    fd = os.open(path, os.O_RDONLY | getattr(os, "O_NOFOLLOW", 0) | getattr(os, "O_NONBLOCK", 0))
    try:
        info = os.fstat(fd)
        if (
            not stat.S_ISREG(info.st_mode)
            or info.st_size != 44
            or info.st_nlink != 1
            or os.name == "posix"
            and (info.st_mode & 0o077 or info.st_uid != os.geteuid())
        ):
            raise ValueError("invalid_profile_key")
        return Fernet(os.read(fd, 44))
    finally:
        os.close(fd)
