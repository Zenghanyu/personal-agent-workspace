"""Run the local Workspace pairing window with python -m desktop."""

import html
import os
import platform
import sys
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path

from PySide6.QtCore import Qt, QTimer, QUrl
from PySide6.QtGui import QDesktopServices, QIcon
from PySide6.QtWidgets import (
    QApplication,
    QCheckBox,
    QComboBox,
    QFileDialog,
    QInputDialog,
    QLabel,
    QLineEdit,
    QListWidget,
    QMessageBox,
    QStackedWidget,
    QVBoxLayout,
    QWidget,
)

from desktop.awake_menu import IdleButton
from desktop.node import (
    DesktopNode,
    SetupError,
    ask_for_mac_screen,
    capture_helper,
    project_folder,
)
from desktop.peer_dialog import PeerDialog
from desktop.recent import RecentNode
from desktop.recovery import locate_node
from desktop.view import STYLE, brand, button, card, invitation_image, stack, text
from device.access import capabilities
from device.config import Settings

LABELS = {
    "files": "浏览与下载",
    "upload": "上传文件",
    "sessions": "发现项目会话",
    "replies": "查看最近回复",
    "screen": "只读观看屏幕",
    "terminal": "交互终端",
    "chat": "助手对话",
    "resume": "接续工作",
    "review": "处理授权与提问",
    "monitor": "查看诊断",
    "preview": "预览网页",
    "skydive": "Skydive 协作",
}


def rights(grants):
    return "、".join(LABELS.get(item, item) for item in sorted(grants)) or "仅设备状态"


class Window(QWidget):
    def __init__(self, node):
        super().__init__()
        self.default_node = self.node = node
        self.pool = ThreadPoolExecutor(max_workers=1)
        self.job = self.project = None
        self.closing = False
        self.setWindowTitle("Workspace · 电脑端")
        self.setObjectName("window")
        self.setStyleSheet(STYLE)
        self.resize(760, 574)
        body = QVBoxLayout(self)
        body.setContentsMargins(28, 20, 28, 18)
        body.setSpacing(16)
        header = stack(True)
        mark = QLabel()
        mark.setPixmap(brand())
        self.setWindowIcon(QIcon(mark.pixmap()))
        header.addWidget(mark)
        header.addWidget(text("Workspace", "brand"))
        header.addStretch()
        self.idle = IdleButton(self)
        header.addWidget(self.idle)
        self.paired = button("已配对的手机", self.show_clients)
        self.paired.hide()
        header.addWidget(self.paired)
        self.badge = text("电脑端", "badge")
        header.addWidget(self.badge)
        body.addLayout(header)
        self.pages = QStackedWidget()
        body.addWidget(self.pages, 1)
        self.notice = text("", "error", wrap=True)
        body.addWidget(self.notice)
        self.existing = node.configured
        self.setup_page()
        self.permissions_page()
        self.scan_page()
        self.clients_page()
        self.recent = RecentNode(node.home.parent / ".paw-desktop")
        self.saved = None
        try:
            self.saved = self.recent.load()
        except SetupError as exc:
            self.notice.setText(str(exc))
        if self.saved:
            self.recent_page()
        self.timer = QTimer(self)
        self.timer.timeout.connect(self.tick)
        self.timer.start(1000)
        self.work = QTimer(self)
        self.work.timeout.connect(self.finish)

    def setup_page(self):
        page, layout = card()
        self.pages.addWidget(page)
        layout.addWidget(text("01   /   设置电脑", "step"))
        layout.addWidget(text("连接已有电脑" if self.existing else "把这台电脑带到 iPhone", "title"))
        layout.addWidget(text("请先让电脑和 iPhone 登录并连接同一个 Tailscale 网络。"))
        if self.existing:
            layout.addSpacing(18)
            layout.addWidget(text("已找到本机配置", "section"))
            layout.addWidget(
                text("沿用原有身份、权限和配对。服务已经运行时会直接连接，否则将在本机启动。", wrap=True)
            )
        else:
            fields = stack(True, 16)
            for label, control, weight in (("设备名称", QLineEdit(), 3), ("设备角色", QComboBox(), 2)):
                column = stack(gap=6)
                column.addWidget(text(label, "section"))
                column.addWidget(control)
                fields.addLayout(column, weight)
                if isinstance(control, QLineEdit):
                    self.name = control
                    control.setMaxLength(80)
                    control.setText(platform.node()[:80])
                    control.setPlaceholderText("例如 工作电脑")
                else:
                    self.role = control
                    control.addItem("主设备", "primary")
                    control.addItem("副设备", "secondary")
            layout.addLayout(fields)
            row = stack(True)
            self.project_button = button("选择项目", self.pick_project)
            row.addWidget(self.project_button)
            self.project_name = text("可选。选定目录后，可单独授权发现、查看回复和接续。")
            row.addWidget(self.project_name, 1)
            layout.addLayout(row)
            layout.addWidget(text("本机可用功能", "section"))
            self.shell = QCheckBox("允许配对时选择交互终端")
            self.screen = QCheckBox("允许配对时选择只读屏幕")
            if "terminal" not in capabilities(Settings(terminal=True)):
                self.shell.setEnabled(False)
                self.shell.setText("终端组件未就绪")
            if not capture_helper():
                self.screen.setEnabled(False)
                self.screen.setText("屏幕组件未安装")
            layout.addWidget(self.shell)
            layout.addWidget(self.screen)
            layout.addWidget(text("文件收发默认可选。在下一步为这台手机单独授权。"))
        layout.addStretch()
        self.connect_button = button(
            "连接服务" if self.existing else "启动并选择权限", self.start, "primary"
        )
        actions = stack(True)
        self.return_recent = button("返回上次的目录", self.back_to_recent)
        self.return_recent.hide()
        actions.addWidget(self.return_recent)
        self.restore_button = button("打开原节点目录", self.pick_original)
        actions.addWidget(self.restore_button)
        actions.addWidget(self.connect_button, 1)
        layout.addLayout(actions)

    def recent_page(self):
        page, layout = card()
        self.shortcut_page = page
        self.pages.addWidget(page)
        layout.addWidget(text("01   /   重新连接", "step"))
        layout.addWidget(text("恢复与 iPhone 的连接", "title"))
        layout.addWidget(text("在 iPhone 打开「设备 → 这台电脑 → 核对原配对」，查看地址和证书指纹。", wrap=True))
        layout.addStretch()
        layout.addWidget(text("已记住的节点目录", "section"))
        location = text()
        location.setText(location.fontMetrics().elidedText(
            self.saved.location, Qt.TextElideMode.ElideMiddle, 610
        ))
        location.setToolTip("<p>" + html.escape(self.saved.location) + "</p>")
        layout.addWidget(location)
        layout.addWidget(text("点击后才读取原目录。确认身份和当前手机权限后连接，不会创建新配对。", wrap=True))
        self.reconnect = button("核对原目录", self.reopen, "primary")
        layout.addWidget(self.reconnect)
        layout.addStretch()
        options = stack(True)
        self.forget_location = button("忘记目录", self.remove_location)
        options.addWidget(self.forget_location)
        options.addStretch()
        self.alternate = button("其他连接方式", self.other_connections)
        options.addWidget(self.alternate)
        layout.addLayout(options)
        self.pages.setCurrentWidget(page)

    def other_connections(self):
        self.notice.clear()
        self.return_recent.setVisible(self.saved is not None)
        self.pages.setCurrentIndex(0)

    def back_to_recent(self):
        if self.saved:
            self.notice.clear()
            self.pages.setCurrentWidget(self.shortcut_page)

    def reopen(self):
        self.run(lambda: self.recent.open(self.saved), lambda item: self.confirm_original(item, saved=True))

    def remove_location(self):
        if not self.confirm("忘记上次的目录？", "仅删除本机的目录记录。不会打开原目录、删除文件或撤销配对。"):
            return
        try:
            self.recent.forget(self.saved)
        except SetupError as exc:
            self.notice.setText(str(exc))
            return
        self.saved = None
        self.other_connections()
        self.pages.removeWidget(self.shortcut_page)
        self.shortcut_page.deleteLater()

    def pick_original(self, *, initial=""):
        title = "选择原节点目录或其上层项目目录（最多查找下三层）" if os.name == "posix" else "选择原节点目录"
        selected = QFileDialog.getExistingDirectory(
            self, title, initial,
            QFileDialog.Option.ShowDirsOnly | QFileDialog.Option.DontResolveSymlinks,
        )
        if selected:
            self.run(lambda: locate_node(Path(selected)), self.confirm_original)

    def confirm_original(self, original, *, saved=False):
        settings = original.settings
        role = "主设备" if settings.role == "primary" else "副设备"
        details = [
            f"{settings.name} · {role} · {settings.address}:{settings.port}",
            f"指纹  {original.pin[:12]}…{original.pin[-12:]}",
            str(original.home),
            f"已配对 {len(original.phones)} 台手机。原权限将继续生效。",
        ]
        if original.phones:
            details.append("已授权范围包括" + rights(original.grants) + "。")
            if len(original.phones) == 1:
                details.append("手机标识末六位  " + original.phones[0][0][-6:])
        if settings.projects:
            details.append("已授权项目  " + "、".join(settings.projects))
        if original.invites:
            pending = {g for _, grants in original.invites for g in grants}
            details.append(f"还有 {len(original.invites)} 个有效配对码，可授权" + rights(pending) + "。")
        if settings.capture:
            details.append("由此窗口启动时只使用本版本的录屏组件，系统可能需要重新授权。")
        details.append("仅打开本机可信的原目录。若服务未运行，确认后将启动服务。")
        keep = False

        def remember_choice(checked):
            # QMessageBox owns its checkbox and can destroy it as soon as exec returns.
            nonlocal keep
            keep = checked

        remember = None
        if not saved:
            remember = QCheckBox("记住此目录，下次打开时核对" if not self.saved else "用此目录替换上次记住的目录")
            remember.toggled.connect(remember_choice)
        breakdown = []
        if len(original.phones) > 1:
            details.append("展开详情可按手机标识末六位核对每台手机的权限。")
            breakdown.extend(f"手机  {cid[-6:]}    {rights(grants)}" for cid, grants in original.phones)
        if self.confirm(
            "核对原设备和手机权限", "\n\n".join(details), checkbox=remember, breakdown="\n".join(breakdown)
        ):
            self.node = DesktopNode(original.home)

            def connect():
                if saved and self.recent.load() != self.saved:
                    raise SetupError("已记住的目录发生变化。请重新打开窗口。")
                self.node.start(original=original)

            self.run(connect, lambda _: self.original_connected(original if keep else None))

    def original_connected(self, remember):
        self.permissions()
        self.show_clients()
        if remember:
            try:
                self.saved = self.recent.save(remember, self.saved)
            except SetupError as exc:
                self.notice.setText(str(exc))

    def pick_project(self):
        if self.project:
            self.project = None
            self.project_button.setText("选择项目")
            self.project_name.setText("可选。选定目录后，可单独授权发现、查看回复和接续。")
            return
        value = QFileDialog.getExistingDirectory(self, "选择一个项目目录")
        if value:
            self.project = Path(value)
            self.project_button.setText("移除项目")
            self.project_name.setText(
                self.project_name.fontMetrics().elidedText(
                    str(self.project), Qt.TextElideMode.ElideMiddle, 430
                )
            )

    def permissions_page(self):
        page, layout = card()
        self.pages.addWidget(page)
        self.summary = text("", "step")
        layout.addWidget(self.summary)
        layout.addWidget(text("允许这台手机做什么？", "title"))
        self.explanation = text("", wrap=True)
        layout.addWidget(self.explanation)
        row = stack(True)
        self.add_folder = button("添加项目", self.add_first_project)
        self.project_list = button("已登记项目", self.show_projects)
        self.more_projects = button("添加其他项目", self.add_another_project)
        self.folder_hint = text("添加后，可单独授权发现会话、查看回复和接续。", wrap=True)
        self.add_folder.hide()
        self.folder_hint.hide()
        row.addWidget(self.add_folder)
        row.addWidget(self.project_list)
        row.addWidget(self.more_projects)
        row.addWidget(self.folder_hint, 1)
        layout.addLayout(row)
        self.options = {}
        self.notes = {}
        self.resume_ready = False
        for key, note in {
            "files": "可读取交付目录中的普通文件",
            "upload": "可向交付目录添加文件，需要同时允许下载",
            "sessions": "可查看已登记项目里的 Agent 会话和状态",
            "replies": "可查看已登记项目的最近公开答复，可能含有项目信息",
            "resume": "允许 Agent 执行命令、修改文件并使用模型额度",
            "screen": "可看到所选显示器上的全部内容",
            "terminal": "可用当前系统账号执行任意命令，包括删除文件",
        }.items():
            option = QCheckBox(LABELS[key])
            self.options[key] = option
            self.notes[key] = text(note, wrap=True)
            row = stack(True, 16)
            option.setMinimumWidth(168)
            row.addWidget(option)
            row.addWidget(self.notes[key], 1)
            layout.addLayout(row)
        self.options["files"].toggled.connect(self.toggle_upload)
        self.options["sessions"].toggled.connect(self.toggle_replies)
        self.details = text("", wrap=True)
        layout.addWidget(self.details)
        layout.addStretch()
        row = stack(True)
        self.open_folder = button("打开交付目录", self.reveal)
        row.addWidget(self.open_folder)
        self.request = button("确认录屏权限", self.request_capture)
        row.addWidget(self.request)
        row.addStretch()
        self.make = button("生成配对码", self.issue, "primary")
        row.addWidget(self.make)
        layout.addLayout(row)

    def scan_page(self):
        page, layout = card()
        self.pages.addWidget(page)
        middle = stack(True, 20)
        self.qr = text()
        self.qr.setFixedSize(320, 320)
        self.qr.setAlignment(Qt.AlignmentFlag.AlignCenter)
        middle.addWidget(self.qr)
        side = stack(gap=16)
        side.addStretch()
        side.addWidget(text("03   /   iPhone 配对", "step"))
        side.addWidget(text("用 iPhone 扫码", "title"))
        side.addWidget(text("在 Workspace 里点「添加设备」，扫描左侧二维码并核对权限。", "muted", True))
        self.granted = text("", "section", True)
        side.addWidget(self.granted)
        self.fingerprint = text("", "muted", True)
        side.addWidget(self.fingerprint)
        self.countdown = text("", "step")
        side.addWidget(self.countdown)
        side.addWidget(text("二维码仅可使用一次。请勿截图或转发。", wrap=True))
        side.addStretch()
        middle.addLayout(side, 1)
        layout.addLayout(middle, 1)
        self.cancel = button("取消配对码并返回", self.dismiss)
        layout.addWidget(self.cancel)

    def clients_page(self):
        page, layout = card()
        self.pages.addWidget(page)
        self.result = text("已配对的手机", "title")
        layout.addWidget(self.result)
        self.phones = QListWidget()
        layout.addWidget(self.phones, 1)
        self.phones.currentRowChanged.connect(self.selection)
        self.client_details = text("", wrap=True)
        layout.addWidget(self.client_details)
        row = stack(True)
        self.revoke = button("撤销所选手机", self.forget, "danger")
        row.addWidget(self.revoke)
        self.edit = button("调整权限", self.edit_phone)
        row.addWidget(self.edit)
        self.manage_links = button("设备互联", self.open_links)
        row.addWidget(self.manage_links)
        row.addWidget(button("刷新列表", self.show_clients))
        row.addStretch()
        self.back = button("返回权限选择", self.permissions, "primary")
        row.addWidget(self.back)
        layout.addLayout(row)

    def run(self, task, callback):
        if self.job or self.closing:
            return
        self.notice.setText("")
        self.setEnabled(False)
        self.badge.setText("正在处理…")
        self.job = self.pool.submit(task)
        self.callback = callback
        self.work.start(50)

    def finish(self):
        if not self.job.done():
            return
        self.work.stop()
        job, self.job = self.job, None
        self.setEnabled(True)
        self.badge.setText("已连接" if self.node.store else "电脑端")
        try:
            self.callback(job.result())
        except Exception as exc:
            self.notice.setText(
                str(exc) if isinstance(exc, SetupError) else "操作未完成，请检查本机服务和配置后重试。"
            )
        self.idle.refresh()

    def start(self):
        self.node = self.default_node
        options = (
            {}
            if self.existing
            else dict(
                name=self.name.text(),
                role=self.role.currentData(),
                project=self.project,
                screen=self.screen.isChecked(),
                terminal=self.shell.isChecked(),
            )
        )
        self.run(lambda: self.node.start(**options), self.permissions)

    def edit_phone(self):
        row = self.phones.currentRow()
        if row >= 0:
            self.permissions(record=self.clients[row])

    def permissions(self, *_, record=None):
        self.pages.setCurrentIndex(1)
        self.paired.show()
        self.editing = record
        self.make.setText("保存权限" if record else "生成配对码")
        self.paired.setText("取消修改" if record else "已配对的手机")
        self.explanation.setText(
            f"正在调整尾号 {record['id'][-6:]} 的手机。未列出的权限保持不变，无需重新扫码。"
            if record
            else "下方勾选项决定新手机的权限。不勾选时，手机只能查看设备状态。"
        )
        node = self.node
        role = {"primary": "主设备", "secondary": "副设备", "host": "智能体主机"}[node.settings.role]
        self.summary.setText(
            self.summary.fontMetrics().elidedText(
                f"02   /   {role}   ·   {node.settings.name}", Qt.TextElideMode.ElideRight, 550
            )
        )
        allowed = node.available(record)
        self.fields = allowed
        self.add_folder.setVisible(node.can_add_project())
        self.folder_hint.setVisible(node.can_add_project())
        count = len(node.settings.projects)
        self.project_list.setVisible(bool(count))
        self.project_list.setText(f"查看项目 · {count}")
        self.more_projects.setVisible(node.can_extend_projects())
        if len(node.settings.projects) == 1:
            project = next(iter(node.settings.projects))
            short = self.summary.fontMetrics().elidedText(project, Qt.TextElideMode.ElideMiddle, 220)
            self.notes["sessions"].setText(f"可查看「{short}」的 Agent 会话和状态")
        elif count:
            self.notes["sessions"].setText(f"可查看全部 {count} 个已登记项目的 Agent 会话和状态")
        previous = set(record["grants"]) if record else set()
        self.resume_ready = False
        if "resume" in allowed:
            ready, info = node.resume_status()
            self.resume_ready = ready or "resume" in previous
            description = "可执行命令、修改文件并使用模型额度。" if ready else ""
            self.notes["resume"].setText(description + info)
        for key, option in self.options.items():
            option.setChecked(key in allowed and key in previous)
            option.setVisible(key in allowed)
            self.notes[key].setVisible(key in allowed)
        self.toggle_upload(self.options["files"].isChecked())
        self.toggle_replies(self.options["sessions"].isChecked())
        self.open_folder.setVisible("files" in allowed)
        self.request.setVisible(
            sys.platform == "darwin"
            and "screen" in allowed
            and node.settings.capture == capture_helper()
        )
        hint = (
            "窗口可以最小化。退出会停止本次启动的服务。"
            if node.owned
            else "本机服务已在运行。退出窗口不会停止该服务。"
        )
        self.details.setText(hint)
        self.notice.setText("")

    def add_first_project(self):
        value = QFileDialog.getExistingDirectory(self, "选择一个项目目录")
        if not value:
            return
        try:
            folder = project_folder(self.node.home, value)
        except SetupError as exc:
            self.notice.setText(str(exc))
            return
        if not self.confirm(
            f"在这台电脑上添加「{folder.name}」？",
            f"{folder}\n\n这会保存电脑的第一个项目。已获终端权限的手机能看到项目名，"
            "并能在该目录打开终端。发现会话、查看回复和接续仍须单独授权。"
            "取消后续手机配对或权限修改不会移除该项目。",
        ):
            return
        self.save_project(lambda: self.node.add_project(folder))

    def project_details(self):
        return "\n\n".join(f"{name}\n{folder}" for name, folder in self.node.settings.projects.items())

    def show_projects(self):
        box = QMessageBox(self)
        box.setWindowTitle("已登记项目")
        box.setTextFormat(Qt.TextFormat.PlainText)
        box.setText("这台电脑的项目权限适用于全部已登记项目。")
        box.setInformativeText(self.project_details())
        box.exec()

    def add_another_project(self):
        value = QFileDialog.getExistingDirectory(self, "选择另一个独立的项目目录")
        if not value:
            return
        try:
            folder = project_folder(self.node.home, value)
        except SetupError as exc:
            self.notice.setText(str(exc))
            return
        name, accepted = QInputDialog.getText(
            self, "添加其他项目", "手机上显示的项目名（不会重命名文件夹）", text=folder.name
        )
        if accepted:
            self.run(lambda: self.node.preview_project(folder, name), self.confirm_project)

    def confirm_project(self, review):
        phones = []
        for client, grants in review.phones:
            label = rights(grants)
            if "resume" in grants and not review.resume:
                label += "（本机接续未开启）"
            phones.append(f"尾号 {client[-6:]}  ·  {label}")
        scope = (
            f"以下 {len(phones)} 台手机的现有权限会覆盖新项目。\n" + "\n".join(phones[:4])
            if phones else "目前没有手机持有项目或终端权限。"
        )
        if len(phones) > 4:
            scope += f"\n另有 {len(phones) - 4} 台，请展开详细信息核对。"
        if self.confirm(
            f"在这台电脑上添加「{review.name}」？",
            f"{review.folder}\n\n{scope}\n\n"
            "保存后立即生效。已获接续权限的手机可让 Agent 执行命令和修改文件。"
            "不会安装项目回调。取消后续配对或权限修改不会移除此项目。",
            breakdown="\n".join(phones) if len(phones) > 4 else "",
        ):
            self.save_project(lambda: self.node.add_reviewed_project(review))

    def save_project(self, save):
        selected = {key for key in self.fields if self.options[key].isChecked()}
        record = self.editing

        def refresh(_):
            self.permissions(record=record)
            for key in self.options:
                self.options[key].setChecked(key in selected)

        self.run(save, refresh)

    def toggle_upload(self, enabled):
        if not enabled:
            self.options["upload"].setChecked(False)
        self.options["upload"].setEnabled(enabled)

    def toggle_replies(self, enabled):
        if not enabled:
            self.options["replies"].setChecked(False)
            self.options["resume"].setChecked(False)
        self.options["replies"].setEnabled(enabled)
        self.options["resume"].setEnabled(enabled and self.resume_ready)

    def request_capture(self):
        self.run(
            lambda: ask_for_mac_screen(self.node.settings),
            lambda _: self.details.setText("已确认本机屏幕录制权限。"),
        )

    def reveal(self):
        if "files" not in self.node.available() or not QDesktopServices.openUrl(
            QUrl.fromLocalFile(str(self.node.settings.directory))
        ):
            self.notice.setText("无法打开交付目录，请核对本机目录权限。")

    def confirm(self, title, details, *, checkbox=None, breakdown=""):
        box = QMessageBox(self)
        box.setTextFormat(Qt.TextFormat.PlainText)
        box.setWindowTitle("Workspace")
        box.setText(title)
        box.setInformativeText(details)
        if breakdown:
            box.setDetailedText(breakdown)
        if checkbox is not None:
            box.setCheckBox(checkbox)
        accept = box.addButton("确认", QMessageBox.ButtonRole.AcceptRole)
        cancel = box.addButton("取消", QMessageBox.ButtonRole.RejectRole)
        box.setDefaultButton(cancel)
        box.exec()
        return box.clickedButton() == accept

    def issue(self):
        grants = {key for key, control in self.options.items() if control.isChecked()}
        record = self.editing
        previous = set(record["grants"]) if record else set()
        warnings = []
        projects = self.node.settings.projects
        breakdown = ""
        if len(projects) > 1 and (grants - previous) & {"sessions", "replies", "resume", "terminal"}:
            warnings.append(f"项目权限适用于这台电脑上全部 {len(projects)} 个已登记项目。")
            if len(projects) <= 3:
                warnings.append(self.project_details())
            else:
                warnings.append("请展开详细信息核对全部名称和目录。")
                breakdown = self.project_details()
        if "terminal" in grants - previous:
            warnings.append("终端允许手机以当前系统账号执行任意命令，包括修改和删除文件。")
        if "screen" in grants - previous:
            warnings.append("手机能看到所选显示器上的全部内容。")
        if "replies" in grants - previous:
            warnings.append("手机能读取已登记项目中的最近公开回复，可能包含代码和私人信息。")
        if "resume" in grants - previous:
            if not projects or "sessions" not in grants or "resume" not in self.fields:
                self.notice.setText("请先授权发现会话，并核对项目和服务状态。")
                return
            if len(projects) == 1:
                name, folder = next(iter(projects.items()))
                warnings.append(f"允许手机接续项目「{name}」的 Agent 会话？\n{folder}")
            else:
                warnings.append("允许手机接续这些项目的 Agent 会话？")
            warnings.append(
                "Agent 可按电脑账号和工具本身的权限读取或修改文件、执行命令并使用模型额度。"
                "项目目录仅用于筛选会话，无法限制工具访问其他位置。"
            )
            if not self.node.settings.resume:
                warnings.append("确认会同时在本机开启接续功能。其他手机仍须单独授权。")
        if record:
            fields = self.fields
            effective = (previous - fields) | grants
            if effective == previous:
                self.show_clients()
                return
            warnings.insert(0, "保存后的权限为" + rights(effective) + "。")
            if self.confirm(
                "修改尾号 " + record["id"][-6:] + " 的手机权限？", "\n".join(warnings), breakdown=breakdown
            ):
                self.run(
                    lambda: self.node.change_permissions(record, fields, grants),
                    lambda _: self.show_clients(),
                )
            return
        if warnings and not self.confirm("确认授予敏感权限？", "\n".join(warnings), breakdown=breakdown):
            return
        self.run(lambda: self.node.invite(grants), self.show_invite)

    def show_invite(self, invite):
        self.qr.setPixmap(invitation_image(invite))
        self.granted.setText(rights(invite["grants"]))
        pin = invite["pin"]
        self.fingerprint.setText(f"指纹  {pin[:12]}…{pin[-12:]}")
        self.paired.hide()
        self.pages.setCurrentIndex(2)
        self.tick()

    def tick(self):
        if not self.closing:
            self.idle.refresh()
            if not self.job and self.node.owned and not self.node.serving:
                self.badge.setText("服务已停止")
        if self.pages.currentIndex() != 2 or self.job or self.closing:
            return
        try:
            seconds = self.node.remaining()
        except Exception:
            self.qr.clear()
            self.notice.setText("配对状态暂不可用。请取消配对码后重试。")
            return
        if seconds:
            self.countdown.setText(f"剩余 {seconds // 60:02d}:{seconds % 60:02d}")
        else:
            self.qr.clear()
            if self.node.expired:
                self.permissions()
                self.notice.setText("配对码已过期。请核对权限后重新生成。")
            else:
                self.show_clients()

    def dismiss(self):
        self.qr.clear()
        self.run(self.node.cancel, self.permissions)

    def show_clients(self):
        self.run(self.node.store.clients, self.list_clients)

    def list_clients(self, clients):
        self.pages.setCurrentIndex(3)
        self.manage_links.setVisible(self.node.links is not None)
        self.paired.hide()
        self.clients = clients
        self.phones.clear()
        for record in clients:
            name = "".join(c for c in record["name"] if c.isprintable()).strip() or "iPhone"
            self.phones.addItem(f"{name}     ·     {record['id'][-6:]}")
        self.phones.setCurrentRow(0 if clients else -1)
        self.selection(self.phones.currentRow())

    def open_links(self):
        row = self.phones.currentRow()
        phone = self.clients[row] if row >= 0 else None

        def present(_):
            if self.node.links is None:
                raise SetupError("本机服务已停止。")
            dialog = PeerDialog(self, phone)
            dialog.exec()
            dialog.deleteLater()
            self.show_clients()

        if self.node.links is not None:
            self.run(self.node.verify_owned, present)

    def selection(self, row):
        self.revoke.setEnabled(row >= 0)
        self.edit.setEnabled(row >= 0)
        self.client_details.setText(
            rights(self.clients[row]["grants"]) if row >= 0 else "暂无已配对的手机。"
        )

    def forget(self):
        row = self.phones.currentRow()
        if row < 0 or not self.confirm(
            "撤销这台手机的访问权限？", self.phones.currentItem().text() + "\n恢复访问需要重新扫码。"
        ):
            return
        key = self.clients[row]["id"]
        self.run(lambda: self.node.store.revoke(key), lambda _: self.show_clients())

    def shutdown(self):
        if self.closing:
            return
        self.closing = True
        self.timer.stop()
        self.work.stop()
        self.idle.stop()
        self.qr.clear()
        self.pool.shutdown(wait=True)
        self.node.close()

    def closeEvent(self, event):
        self.shutdown()
        event.accept()


def main(*, locate=""):
    os.umask(0o077)
    app = QApplication(sys.argv[:1])
    app.setApplicationName("Workspace")
    window = Window(DesktopNode(Path.home() / ".paw"))
    app.aboutToQuit.connect(window.shutdown)
    window.show()
    if locate:
        QTimer.singleShot(0, lambda: window.pick_original(initial=locate))
    return app.exec()


if __name__ == "__main__":
    sys.exit(main())
