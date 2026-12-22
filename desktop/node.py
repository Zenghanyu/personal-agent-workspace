"""Local pairing controller. No web admin interface or VPN configuration."""

import errno
import hashlib
import http.client
import ipaddress
import os
import socket
import ssl
import subprocess
import sys
import threading
import time
from pathlib import Path

import uvicorn

from device.access import capabilities
from device.api import create_app
from device.config import Settings, ensure_private, tailnet_ip
from device.deliveries import root_fd
from device.identity import Store, certificate, digest

ROOT = Path(__file__).resolve().parent.parent
GRANTS = frozenset({"sessions", "replies", "files", "upload", "terminal", "screen"})


class SetupError(Exception):
    """A safe, localizable error the desktop can show without exposing secrets."""


def local_address():
    try:
        ip = ipaddress.IPv4Address(tailnet_ip())
    except FileNotFoundError as exc:
        raise SetupError("未找到 Tailscale。请确认已安装到应用程序或默认程序目录。") from exc
    except subprocess.TimeoutExpired as exc:
        raise SetupError("读取 Tailscale 状态超时。请检查本机连接后重试。") from exc
    except Exception as exc:
        raise SetupError("未取得 Tailscale 地址。请确认已登录并连接，然后重试。") from exc
    if ip not in ipaddress.IPv4Network("100.64.0.0/10"):
        raise SetupError("没有可用的 Tailscale 私网地址。")
    return str(ip)


def capture_helper():
    if sys.platform == "win32":
        from device.windows_screen import WORKER, supported

        return WORKER if supported() else None
    if sys.platform == "darwin":
        helper = ROOT / "mac" / ".build" / "release" / "WorkspaceCapture"
        if helper.is_file() and os.access(helper, os.X_OK):
            return helper.resolve()
    return None


def ask_for_mac_screen(settings):
    if sys.platform != "darwin" or not settings.capture or settings.capture != capture_helper():
        raise SetupError("请通过原安装方式确认屏幕录制权限。")
    result = subprocess.run(
        [str(settings.capture), "request"], timeout=90, capture_output=True, stdin=subprocess.DEVNULL
    )
    if result.returncode != 0:
        raise SetupError("请在系统设置的「隐私与安全性」中确认屏幕录制权限。")


def new_settings(home, address, name, role, project=None, screen=False, terminal=False):
    name = name.strip()
    if not name or not name.isprintable() or len(name) > 80 or role not in {"primary", "secondary"}:
        raise SetupError("请填写设备名称并选择主设备或副设备。")
    projects = {}
    if project is not None:
        folder = Path(project)
        if not folder.is_absolute() or not folder.is_dir() or folder.is_symlink():
            raise SetupError("请选择本机已有的项目文件夹。")
        folder = folder.resolve(strict=True)
        if (
            not folder.name
            or folder in (Path.home().resolve(), home.resolve())
            or not folder.name.isprintable()
        ):
            raise SetupError("请选择具体项目，不能选择整个用户目录或节点目录。")
        projects[folder.name] = folder
    helper = capture_helper() if screen else None
    if screen and helper is None:
        raise SetupError("屏幕组件尚未安装。")
    settings = Settings(
        name=name,
        address=address,
        role=role,
        projects=projects,
        directory=home / "deliveries",
        capture=helper,
        terminal=terminal,
    )
    if terminal and "terminal" not in capabilities(settings):
        raise SetupError("终端组件不可用。Mac 需要 tmux，Windows 需要 ConPTY。")
    return settings


def verify_service(settings, home, pin):
    """Check the exact local identity and a protected route without forwarding credentials."""
    tls = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    tls.load_verify_locations(cafile=str(home / "identity.pem"))
    connection = http.client.HTTPSConnection(settings.address, settings.port, context=tls, timeout=2)
    try:
        connection.connect()
        if hashlib.sha256(connection.sock.getpeercert(binary_form=True)).hexdigest() != pin:
            raise SetupError("运行中的服务与本机身份不符，已停止配对。")
        connection.request("GET", "/api/status")
        response = connection.getresponse()
        if response.status != 401 or b"pairing_required" not in response.read(128):
            raise SetupError("未能核实 Workspace 服务，已停止配对。")
    finally:
        connection.close()


class DesktopNode:
    """Own at most one listener and one invitation. Never stop an external node."""

    def __init__(self, home):
        self.home = Path(home).absolute()
        self.settings = self.store = self.server = self.thread = None
        self.pin = self.pending = None
        self.expired = False

    @property
    def configured(self):
        return (self.home / "config.json").exists()

    @property
    def owned(self):
        return self.server is not None

    def start(self, **options):
        if self.store is not None or self.thread is not None:
            raise SetupError("此窗口已连接。")
        address = local_address()
        home = self.home
        if home.is_symlink():
            raise SetupError("节点目录不能是链接。")
        ensure_private(home)
        with root_fd(home):
            existing = self.configured
            if existing:
                if options:
                    raise SetupError("检测到已有配置，未覆盖。请重新打开窗口。")
                settings = Settings.load(home)
                if settings.address != address or settings.via_host is not None:
                    raise SetupError("当前私网地址与节点配置不符。请检查原连接，配对保持不变。")
                for name in ("config.json", "identity.key", "identity.pem"):
                    path = home / name
                    if path.is_symlink() or not path.is_file():
                        raise SetupError("原有节点身份不完整，请先核对原配置。")
            else:
                if any(home.iterdir()):
                    raise SetupError("节点目录已有数据，为保护原配对未继续初始化。")
                settings = new_settings(home, address, **options)
            sock = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
            try:
                if os.name == "nt":
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
                else:
                    sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
                try:
                    sock.bind((settings.address, settings.port))
                    sock.listen(128)
                except OSError as exc:
                    if not existing or exc.errno not in (errno.EADDRINUSE, errno.EACCES):
                        raise SetupError("无法启动服务，请检查私网连接和端口占用。") from exc
                    sock.close()
                if not existing:
                    settings.initialize(home)
                self.pin = certificate(home, settings)
                if sock.fileno() != -1:
                    self._serve(settings, sock)
                verify_service(settings, home, self.pin)
                self.store = Store(home)
                self.settings = settings
            except BaseException:
                self.close()
                sock.close()
                raise

    def _serve(self, settings, sock):
        config = uvicorn.Config(
            create_app(self.home, settings),
            host=settings.address,
            port=settings.port,
            ssl_keyfile=str(self.home / "identity.key"),
            ssl_certfile=str(self.home / "identity.pem"),
            access_log=False,
            log_config=None,
            proxy_headers=False,
            server_header=False,
            ws_max_size=262144,
            timeout_graceful_shutdown=5,
        )
        self.server = uvicorn.Server(config)
        self.thread = threading.Thread(target=self.server.run, kwargs={"sockets": [sock]}, daemon=True)
        self.thread.start()
        deadline = time.monotonic() + 10
        while not self.server.started:
            if not self.thread.is_alive() or time.monotonic() > deadline:
                raise SetupError("节点启动失败，请核对组件和端口。")
            time.sleep(0.025)

    def available(self):
        allowed = capabilities(self.settings) & GRANTS
        if not self.settings.projects:
            allowed.discard("sessions")
        try:
            with root_fd(self.settings.directory):
                pass
        except (OSError, ValueError):
            allowed.difference_update({"files", "upload"})
        return allowed

    def invite(self, grants):
        self.cancel()
        grants = set(grants)
        if "replies" in grants and "sessions" not in grants:
            raise SetupError("查看回复需要同时允许发现项目会话。")
        if not grants <= self.available() or ("upload" in grants and "files" not in grants):
            raise SetupError("请选择可用权限，上传需要同时允许下载。")
        if Settings.load(self.home) != self.settings or local_address() != self.settings.address:
            raise SetupError("连接或配置有变化，请重新连接。")
        verify_service(self.settings, self.home, self.pin)
        data = self.store.invite(self.settings, grants)
        self.pending = digest(data["code"])
        self.expired = False
        if data["pin"] != self.pin:
            self.cancel()
            raise SetupError("节点身份已改变，未生成配对码。")
        return data

    def change_permissions(self, record, fields, selected):
        # Only the checkboxes visible when this editor opened may change. Never
        # silently drop CLI-only grants or overwrite a concurrent local edit.
        previous = set(record["grants"])
        if not selected <= fields <= self.available():
            raise SetupError("本机可用权限已变化，请返回手机列表重新选择。")
        updated = (previous - fields) | selected
        try:
            saved = self.store.set_grants(record["id"], updated, expected=previous)
        except ValueError as exc:
            raise SetupError("其他操作依赖所选权限，请先通过原配置方式调整。") from exc
        if not saved:
            raise SetupError("这台手机的配对或权限已有变化，请返回手机列表刷新。")

    def remaining(self):
        if not self.pending:
            return 0
        with self.store.db() as db:
            row = db.execute("SELECT expires FROM invites WHERE hash=?", (self.pending,)).fetchone()
        seconds = max(0, row["expires"] - int(time.time())) if row else 0
        if not seconds:
            self.expired = row is not None
            self.cancel()
        return seconds

    def cancel(self):
        if self.pending:
            with self.store.db() as db:
                db.execute("DELETE FROM invites WHERE hash=?", (self.pending,))
            self.pending = None

    def close(self):
        try:
            self.cancel()
        finally:
            if self.server is not None:
                self.server.should_exit = True
                if self.thread.ident is not None:
                    self.thread.join(timeout=10)
                if self.thread.is_alive():
                    raise SetupError("节点正在退出，请稍后再试。")
            self.thread = self.server = self.store = self.settings = self.pin = None
