"""Local pairing controller. No web admin interface or VPN configuration."""

import asyncio
import errno
import hashlib
import http.client
import ipaddress
import json
import os
import shutil
import socket
import ssl
import subprocess
import sys
import threading
import time
import unicodedata
from dataclasses import dataclass
from pathlib import Path

import uvicorn

from desktop.peer_setup import PeerSetup
from desktop.recovery import OriginalNode, SetupError, preview_node
from device import execution
from device.access import capabilities
from device.api import create_app
from device.config import Settings, ensure_private, tailnet_ip
from device.deliveries import root_fd
from device.identity import Store, certificate, digest, existing_certificate
from device.sessions import COMMANDS, agent_command

ROOT = Path(__file__).resolve().parent.parent
GRANTS = frozenset({"sessions", "replies", "files", "upload", "terminal", "screen"})
PROJECT_GRANTS = frozenset({"sessions", "replies", "resume", "review", "terminal"})


@dataclass(frozen=True)
class ProjectAddition:
    name: str
    folder: Path
    phones: tuple[tuple[str, tuple[str, ...]], ...]
    roots: tuple
    node_id: str
    resume: bool


def project_key(name):
    return unicodedata.normalize("NFKC", name.strip()).casefold()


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


def project_folder(home, project):
    folder = Path(project)
    try:
        if not folder.is_absolute() or not folder.is_dir() or folder.is_symlink() or folder.is_junction():
            raise SetupError("请选择本机已有的项目目录，不能使用链接。")
        folder = folder.resolve(strict=True)
        home = home.resolve()
        if (
            not folder.name.strip()
            or len(folder.name) > 255
            or not folder.name.isprintable()
            or Path.home().resolve().is_relative_to(folder)
            or home.is_relative_to(folder)
            or folder.is_relative_to(home)
        ):
            raise SetupError("请选择具体的项目目录，避开用户目录及节点数据。")
    except (OSError, RuntimeError) as exc:
        raise SetupError("无法检查项目目录。请核对文件夹和访问权限。") from exc
    return folder


def project_roots(home, settings, extra=None):
    """Bind the local confirmation to the same folders, including existing roots."""
    roots = []
    projects = dict(settings.projects)
    if extra:
        projects.update([extra])
    try:
        delivery = settings.directory.resolve()
        for name, folder in projects.items():
            if project_folder(home, folder) != folder:
                raise SetupError("项目目录已改变，请重新核对。")
            if delivery.is_relative_to(folder) or folder.is_relative_to(delivery):
                raise SetupError("项目目录不能与文件交付目录重叠。")
            info = folder.stat()
            identity = (info.st_dev, info.st_ino)
            for _, previous, stamp in roots:
                if identity == stamp or folder.is_relative_to(previous) or previous.is_relative_to(folder):
                    raise SetupError("项目目录重复或互相包含，请选择独立的目录。")
            roots.append((name, folder, identity))
    except (OSError, RuntimeError) as exc:
        raise SetupError("无法核对项目目录，请检查文件夹和访问权限。") from exc
    return tuple(roots)


def new_settings(home, address, name, role, project=None, screen=False, terminal=False):
    name = name.strip()
    if not name or not name.isprintable() or len(name) > 80 or role not in {"primary", "secondary"}:
        raise SetupError("请填写设备名称并选择主设备或副设备。")
    projects = {}
    if project is not None:
        folder = project_folder(home, project)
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


def pending_grants(db):
    rows = db.execute(
        """SELECT grants FROM clients WHERE revoked IS NULL
           UNION ALL SELECT grants FROM invites WHERE expires>?""",
        (int(time.time()),),
    )
    return {grant for row in rows for grant in json.loads(row[0])}


def check_planner():
    """Exercise the same Ruby planner used by submissions, without running any agent."""
    ref = "0" * 32
    probe = {
        "prompt": "Continue",
        "ref": ref,
        "mode": "assisted",
        "grants": ["sessions", "resume"],
        "sessions": [dict(ref=ref, updated=1, state="idle", resumable=True)],
    }
    try:
        result = asyncio.run(execution.ruby("planner.rb", probe))
    except (OSError, execution.ExecutionError, ValueError, TimeoutError):
        result = None
    if result != {"action": "resume", "ref": ref, "approval": True}:
        raise SetupError("Ruby 规划器自检未通过。请检查 Ruby 和电脑端安装，仍可使用只读功能。")


class DesktopNode:
    """Own at most one listener and one invitation. Never stop an external node."""

    def __init__(self, home):
        self.home = Path(home).absolute()
        self.settings = self.store = self.server = self.thread = None
        self.pin = self.pending = None
        self.expired = False
        self._original_capture = None

    @property
    def configured(self):
        return (self.home / "config.json").exists()

    @property
    def owned(self):
        return self.server is not None

    @property
    def serving(self):
        """This window started the listener and it is still running."""
        return (
            self.owned and self.store is not None and not self.server.should_exit
            and self.thread is not None and self.thread.is_alive()
        )

    def start(self, *, original: OriginalNode | None = None, **options):
        if self.store is not None or self.thread is not None:
            raise SetupError("此窗口已连接。")
        address = local_address()
        home = self.home
        if home.is_symlink():
            raise SetupError("节点目录不能是链接。")
        if original is None:
            ensure_private(home)
        elif options or original.home != home:
            raise SetupError("请重新选择原节点目录。")
        with root_fd(home):
            existing = self.configured
            if original is not None and (not existing or preview_node(home) != original):
                raise SetupError("目录、配置或配对权限已改变。请重新核对原节点。")
            if existing:
                if options:
                    raise SetupError("检测到已有配置，未覆盖。请重新打开窗口。")
                settings = original.settings.model_copy(deep=True) if original else Settings.load(home)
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
                self.pin = existing_certificate(home, settings) if existing else certificate(home, settings)
                if original is not None and self.pin != original.pin:
                    raise SetupError("原节点证书已改变，请重新核对。")
                if sock.fileno() != -1:
                    if original is not None and settings.capture:
                        # A selected folder is data, never a source of executable helpers.
                        self._original_capture = settings.capture
                        settings.capture = capture_helper()
                    self._serve(settings, sock)
                verify_service(settings, home, self.pin)
                self.store = Store(home)
                self.settings = settings
            except BaseException:
                self.close()
                sock.close()
                raise

    def _serve(self, settings, sock):
        application = create_app(self.home, settings)
        if settings.role != "host" and not settings.via_host:
            PeerSetup(application)
        config = uvicorn.Config(
            application,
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

    @property
    def links(self):
        if self.serving:
            return getattr(self.server.config.app.state, "peer_setup", None)
        return None

    def available(self, record=None):
        allowed = capabilities(self.settings) & GRANTS
        if not self.settings.projects:
            allowed.discard("sessions")
        # Resume applies to all registered projects on this device.
        if self.serving and self.settings.projects and self.settings.role != "host":
            try:
                project_roots(self.home, self.settings)
            except SetupError:
                # A missing root rules out a new grant. An existing phone can
                # still access other roots, so keep its withdrawal available.
                if record and "resume" in record["grants"]:
                    allowed.add("resume")
            else:
                allowed.add("resume")
        try:
            with root_fd(self.settings.directory):
                pass
        except (OSError, ValueError):
            allowed.difference_update({"files", "upload"})
        return allowed

    def resume_status(self):
        if "resume" not in self.available():
            if self.serving and self.settings.projects and self.settings.role != "host":
                return False, "无法核对全部项目目录。可以取消勾选，收回这台手机的接续权限。"
            return False, "请通过原服务管理方式配置接续。"
        if not shutil.which("ruby"):
            return False, "未找到 Ruby。安装后重新打开电脑端，仍可只读查看。"
        tools = [name for name in COMMANDS if agent_command(name)]
        if not tools:
            return False, "未找到 codex、claude、omp 或 dsh 命令。安装后重新打开电脑端。"
        return True, "已找到命令 · " + "、".join(tools)

    def _disk_settings(self):
        if self._original_capture is not None:
            return self.settings.model_copy(update={"capture": self._original_capture})
        return self.settings

    def verify_owned(self):
        settings = self.settings
        if (
            not self.owned
            or not self.thread.is_alive()
            or self.server.config.app.state.settings is not settings
            or local_address() != settings.address
            or Settings.load(self.home) != self._disk_settings()
        ):
            raise SetupError("本机服务或项目配置已改变，请重新连接。")
        verify_service(settings, self.home, self.pin)

    def can_add_project(self):
        settings = self.settings
        return (
            self.owned
            and settings.role != "host"
            and not settings.projects
            and not settings.resume
            and not settings.previews
            and not settings.gateway
        )

    def add_project(self, folder):
        self.verify_owned()
        with self.store.db() as db:
            db.execute("BEGIN IMMEDIATE")
            if not self.can_add_project() or project_folder(self.home, folder) != folder:
                raise SetupError("项目或本机配置已改变，请重新核对。")
            if pending_grants(db) & {"sessions", "resume", "replies", "review"}:
                raise SetupError("已有项目相关授权或未使用的配对码，请先通过原服务核对。")
            updated = self._disk_settings().replace(self.home, projects={folder.name: folder})
            self.settings.projects = updated.projects

    def can_extend_projects(self):
        settings = self.settings
        return (
            self.serving and settings.role != "host" and bool(settings.projects)
            and not settings.gateway and not settings.via_host
        )

    def _project_addition(self, db, folder, name):
        if not self.can_extend_projects():
            raise SetupError("请通过原服务管理方式添加项目。")
        name = name.strip()
        key = project_key(name)
        if not key or len(name) > 255 or not name.isprintable() or "/" in key or "\\" in key:
            raise SetupError("请使用 1 至 255 个可见字符作为项目名，不能包含路径分隔符。")
        settings = self.settings
        if any(key == project_key(item) for item in (*settings.projects, *settings.previews)):
            raise SetupError("项目名与已登记的项目或网页重名，请换一个显示名称。")
        roots = project_roots(self.home, settings, (name, folder))
        invites = db.execute("SELECT grants FROM invites WHERE expires>?", (int(time.time()),))
        if any(PROJECT_GRANTS.intersection(json.loads(row[0])) for row in invites):
            raise SetupError("仍有项目相关配对码，请先取消、完成配对或等待过期。")
        phones = []
        for row in db.execute("SELECT id,grants FROM clients WHERE revoked IS NULL ORDER BY id"):
            grants = PROJECT_GRANTS.intersection(json.loads(row["grants"]))
            if grants:
                phones.append((row["id"], tuple(sorted(grants))))
        return ProjectAddition(name, folder, tuple(phones), roots, settings.id, settings.resume)

    def preview_project(self, folder, name):
        self.verify_owned()
        with self.store.db() as db:
            db.execute("BEGIN")
            return self._project_addition(db, folder, name)

    def add_reviewed_project(self, review):
        self.verify_owned()
        with self.store.db() as db:
            db.execute("BEGIN IMMEDIATE")
            if self._project_addition(db, review.folder, review.name) != review:
                raise SetupError("目录或手机权限已改变，请重新确认项目。")
            projects = {**self.settings.projects, review.name: review.folder}
            updated = self._disk_settings().replace(self.home, projects=projects)
            self.settings.projects = updated.projects

    def prepare_resume(self, record=None):
        ready, reason = self.resume_status()
        if not ready:
            raise SetupError(reason)
        check_planner()
        self.verify_owned()
        settings = self.settings
        if settings.resume:
            return
        # The service capability and each phone grant are independent. Before
        # switching on the former, lock out enrollment and check for dormant
        # resume grants, including unused invitations issued by other tools.
        with self.store.db() as db:
            db.execute("BEGIN IMMEDIATE")
            if record:
                current = db.execute(
                    "SELECT grants FROM clients WHERE id=? AND revoked IS NULL", (record["id"],)
                ).fetchone()
                if not current or set(json.loads(current[0])) != set(record["grants"]):
                    raise SetupError("这台手机的权限已有变化，请刷新列表。")
            if "resume" in pending_grants(db):
                raise SetupError("已有接续权限或未使用的接续配对码，请先通过原服务核对。")
            self._disk_settings().replace(self.home, resume=True)
            settings.resume = True

    def invite(self, grants):
        self.cancel()
        grants = set(grants)
        if "replies" in grants and "sessions" not in grants:
            raise SetupError("查看回复需要同时允许发现项目会话。")
        if "resume" in grants and "sessions" not in grants:
            raise SetupError("接续工作需要同时允许发现项目会话。")
        if "resume" in grants and self.serving:
            project_roots(self.home, self.settings)
        if not grants <= self.available() or ("upload" in grants and "files" not in grants):
            raise SetupError("请选择可用权限，上传需要同时允许下载。")
        if Settings.load(self.home) != self._disk_settings() or local_address() != self.settings.address:
            raise SetupError("连接或配置有变化，请重新连接。")
        verify_service(self.settings, self.home, self.pin)
        if "resume" in grants:
            self.prepare_resume()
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
        if not selected <= fields <= self.available(record):
            raise SetupError("本机可用权限已变化，请返回手机列表重新选择。")
        updated = (previous - fields) | selected
        try:
            if "resume" in updated - previous:
                self.store.validate_grants(updated)
                self.prepare_resume(record)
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
            self._original_capture = None
