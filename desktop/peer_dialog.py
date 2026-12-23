"""Explicit local decisions on server identities supplied by one paired phone."""

import sqlite3

from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QDialog, QListWidget, QTabBar, QVBoxLayout

from desktop.peer_setup import SCOPES, CachePeer
from desktop.recovery import SetupError
from desktop.view import button, card, stack, text

LABELS = {"cache": "文件暂存", "coordinator": "协作调度"}
HINTS = {
    "cache": "允许把选中的文件暂存到这台服务器。每次传输仍需手机选择文件与目标。",
    "coordinator": "允许主机接收计划标题、项目名、工具和进度，放行或取消手机已登记的步骤。",
}
REMOVAL = {
    "cache": "这台电脑会停止向该目标续传。服务器已收到的副本仍按保留期处理。",
    "coordinator": "将停止与该主机协调，未结束的调度可能被取消。建议先用手机结束计划。",
}


def summary(peer):
    return f"{peer.address}:{peer.port}     ·     指纹  {peer.pin[:12]}…{peer.pin[-12:]}"


class PeerDialog(QDialog):
    def __init__(self, window, phone):
        super().__init__(window)
        self.owner = window
        self.phone = phone
        self.inbox = window.node.links
        self.proposal = None
        self.setWindowTitle("Workspace · 设备互联")
        self.setObjectName("window")
        self.resize(620, 540)
        body = QVBoxLayout(self)
        body.setContentsMargins(18, 18, 18, 18)
        panel, form = card()
        body.addWidget(panel)
        header = stack(True)
        header.addWidget(text("设备互联", "title"))
        header.addStretch()
        self.purpose = QTabBar()
        self.purpose.setDrawBase(False)
        self.purpose.setObjectName("linkPurpose")
        for kind, name in LABELS.items():
            self.purpose.setTabData(self.purpose.addTab(name), kind)
        if phone and "files" not in phone["grants"] and "resume" in phone["grants"]:
            self.purpose.setCurrentIndex(1)
        header.addWidget(self.purpose)
        form.addLayout(header)
        self.hint = text("", wrap=True)
        form.addWidget(self.hint)
        row = stack(True)
        row.addWidget(text("这台电脑已允许的服务器", "section"))
        row.addStretch()
        self.remove = button("移除关联", self.forget, "danger")
        row.addWidget(self.remove)
        form.addLayout(row)
        self.servers = QListWidget()
        form.addWidget(self.servers, 1)
        self.servers.currentRowChanged.connect(self.select)
        self.phone_label = text("", "section", True)
        self.progress = text("", "step", True)
        self.details = text("", wrap=True)
        self.message = text("", "error", True)
        for label in (self.phone_label, self.progress, self.details, self.message):
            form.addWidget(label)
        actions = stack(True)
        self.back = button("关闭", self.reject)
        self.stop = button("取消接收", self.cancel)
        self.start = button("开始接收", self.begin, "primary")
        self.accept_peer = button("核对并添加", self.approve, "primary")
        actions.addWidget(self.back)
        actions.addStretch()
        for control in (self.stop, self.start, self.accept_peer):
            actions.addWidget(control)
        form.addLayout(actions)
        self.timer = QTimer(self)
        self.timer.timeout.connect(self.tick)
        self.purpose.currentChanged.connect(self.refresh)
        self.finished.connect(self.shutdown)
        self.refresh()

    @property
    def kind(self):
        return self.purpose.tabData(self.purpose.currentIndex())

    def select(self, row):
        self.remove.setEnabled(0 <= row < len(self.entries) and not self.timer.isActive())

    def refresh(self):
        self.proposal = None
        self.message.clear()
        self.timer.stop()
        self.purpose.setEnabled(True)
        self.start.show()
        self.stop.hide()
        self.accept_peer.hide()
        self.progress.clear()
        self.hint.setText(HINTS[self.kind] + " 关联对本机生效，两种用途分别确认。")
        try:
            self.entries = self.inbox.entries(self.kind)
        except (OSError, sqlite3.Error):
            self.entries = []
            self.servers.clear()
            self.start.setEnabled(False)
            self.remove.setEnabled(False)
            self.details.clear()
            self.message.setText("无法读取关联。请检查本机数据目录后重新打开。")
            return
        self.servers.clear()
        for item in self.entries:
            peer = item.peer
            self.servers.addItem(summary(peer) if peer else "身份已过期或无效 · " + item.identifier[-12:])
        if not self.entries:
            self.servers.addItem("尚未添加服务器")
        self.servers.setEnabled(bool(self.entries))
        self.select(-1)
        eligible = self.phone and SCOPES[self.kind].issubset(self.phone["grants"])
        self.start.setEnabled(bool(eligible))
        if self.phone:
            self.phone_label.setText("通过配对尾号 " + self.phone["id"][-6:] + " 的手机添加")
        else:
            self.phone_label.setText("请先配对一部 iPhone")
        if eligible:
            self.details.setText("点「开始接收」后，在手机上打开「设备 → 这台电脑 → 设备互联」。")
        else:
            need = "浏览与下载" if self.kind == "cache" else "发现项目会话和接续工作"
            self.details.setText(f"请返回选择已授权「{need}」的手机。")

    def begin(self):
        try:
            if not self.phone or self.inbox is not self.owner.node.links:
                raise SetupError("本机服务已停止。")
            self.inbox.begin(self.phone["id"], self.kind)
        except (SetupError, sqlite3.Error, OSError) as exc:
            self.message.setText(str(exc) if isinstance(exc, SetupError) else "无法开始接收。")
            return
        self.message.clear()
        self.purpose.setEnabled(False)
        self.remove.setEnabled(False)
        self.start.hide()
        self.stop.show()
        self.details.setText("在手机上选择服务器并发送公开身份。收到后，仍需在这台电脑上确认。")
        self.timer.start(1000)
        self.tick()

    def tick(self):
        try:
            item = self.inbox.current() if self.owner.node.links is self.inbox else None
            if not item or not item.seconds:
                self.cancel()
                self.message.setText("等待已结束或配对已变化。没有添加服务器。")
                return
            left = item.seconds
            status = "请与手机核对" if item.profile else "等待手机发送"
            self.progress.setText(f"{status}    ·    剩余 {left // 60:02d}:{left % 60:02d}")
            if item.profile and self.proposal is not item:
                self.details.setText(summary(CachePeer.model_validate_json(item.profile)))
                self.proposal = item
                self.accept_peer.show()
        except (OSError, ValueError, sqlite3.Error):
            self.cancel()
            self.message.setText("无法核对身份，请重试。")

    def approve(self):
        item = self.proposal
        if not item:
            return
        try:
            peer = CachePeer.model_validate_json(item.profile)
            if not self.owner.confirm(
                f"允许此服务器用于{LABELS[item.purpose]}？",
                summary(peer) + "\n\n" + HINTS[item.purpose] +
                "\n这项关联对本机所有具备相应权限的配对生效。请逐项对照手机上的地址和指纹。",
            ):
                self.cancel()
                return
            if self.owner.node.links is not self.inbox:
                raise SetupError("本机服务已停止。")
            self.inbox.approve(item)
        except (SetupError, ValueError, OSError, sqlite3.Error) as exc:
            self.cancel()
            self.message.setText(str(exc) if isinstance(exc, SetupError) else "未能添加，请重新核对。")
            return
        self.refresh()
        self.progress.setText(f"已添加{LABELS[item.purpose]}关联。")

    def forget(self):
        row = self.servers.currentRow()
        if not 0 <= row < len(self.entries) or self.timer.isActive():
            return
        entry = self.entries[row]
        if self.owner.confirm(
            f"移除{LABELS[entry.purpose]}关联？",
            self.servers.currentItem().text() + "\n\n" + REMOVAL[entry.purpose] +
            "\n只移除此用途，不会取消手机配对。",
        ):
            try:
                self.inbox.remove(entry)
                self.refresh()
            except (SetupError, OSError, sqlite3.Error):
                self.message.setText("关联已变化或暂时无法移除，请重新核对。")

    def cancel(self):
        self.shutdown()
        self.refresh()

    def shutdown(self):
        self.timer.stop()
        self.proposal = None
        try:
            self.inbox.cancel()
        except (OSError, sqlite3.Error):
            # cancel drops the in-memory proposal before clearing the disk marker.
            self.message.setText("接收已停止。请检查本机数据目录。")
