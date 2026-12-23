"""Native Qt controls and in-memory QR rendering. No embedded browser."""

import json

import qrcode
from PySide6.QtCore import Qt
from PySide6.QtGui import QColor, QPainter, QPainterPath, QPixmap
from PySide6.QtWidgets import QHBoxLayout, QLabel, QPushButton, QVBoxLayout, QWidget

from desktop.node import ROOT

STYLE = """
QWidget { color: #182b32; font-size: 14px; }
QWidget#window { background: #f5f7f9; }
QWidget#card { background: white; border-radius: 18px; border: 1px solid #e2e8ec; }
QLabel#brand { font-size: 19px; font-weight: 700; }
QLabel#title { font-size: 26px; font-weight: 700; }
QLabel#section { font-size: 15px; font-weight: 600; }
QLabel#muted { color: #576871; font-size: 13px; }
QLabel#step { color: #086a5c; font-size: 13px; font-weight: 600; }
QLabel#error { color: #ac352c; font-size: 13px; }
QLabel#badge { background: #e0f3eb; color: #10614c; border-radius: 13px; padding: 6px 13px; font-size: 13px; }
QLineEdit, QComboBox, QListWidget { background: #f9fbfc; border-radius: 8px; border: 1px solid #cfd9de; padding: 8px 10px; }
QListWidget::item { padding: 11px; border-radius: 6px; }
QListWidget::item:selected { background: #def2ed; color: #173731; }
QLineEdit:focus, QComboBox:focus, QListWidget:focus { border-color: #068572; }
QComboBox::drop-down { border: none; width: 28px; }
QPushButton { background: #eef2f4; border: 1px solid transparent; padding: 10px 16px; border-radius: 10px; font-weight: 600; }
QPushButton:hover { background: #e1e9ed; }
QPushButton#primary { background: #096b5d; color: white; }
QPushButton#primary:hover { background: #045448; }
QPushButton#danger { color: #a83022; }
QPushButton:focus { border: 1px solid #4d9d92; }
QPushButton:disabled, QPushButton#primary:disabled, QPushButton#danger:disabled { background: #edf0f2; color: #76868d; }
QTabBar#linkPurpose::tab { padding: 9px 15px; background: #eef2f4; margin-left: 4px; border-radius: 9px; }
QTabBar#linkPurpose::tab:selected { background: #096b5d; color: white; font-weight: 600; }
QTabBar#linkPurpose::tab:disabled:!selected { color: #76868d; }
QMenu#idleMenu { background: white; border: 1px solid #d7dfe3; padding: 6px; }
QMenu#idleMenu::separator { height: 1px; background: #e2e8ec; margin: 6px 10px; }
QMenu#idleMenu::item { padding: 8px 12px; border-radius: 5px; }
QMenu#idleMenu::item:disabled { padding: 3px 12px; color: #576871; }
QMenu#idleMenu::item:selected:enabled { color: #10614c; background: #e0f3eb; }
QCheckBox { spacing: 9px; font-size: 15px; padding: 3px 0; }
QCheckBox:disabled { color: #78878f; }
QCheckBox::indicator { width: 18px; height: 18px; }
"""


def text(value="", style="muted", wrap=False):
    label = QLabel()
    label.setTextFormat(Qt.TextFormat.PlainText)
    label.setText(value)
    label.setObjectName(style)
    label.setWordWrap(wrap)
    return label


def button(title, handler, style=""):
    control = QPushButton(title)
    control.setObjectName(style)
    control.clicked.connect(handler)
    return control


def stack(horizontal=False, gap=12):
    layout = QHBoxLayout() if horizontal else QVBoxLayout()
    layout.setContentsMargins(0, 0, 0, 0)
    layout.setSpacing(gap)
    return layout


def card():
    panel = QWidget()
    panel.setObjectName("card")
    layout = QVBoxLayout(panel)
    layout.setContentsMargins(26, 25, 26, 25)
    layout.setSpacing(12)
    return panel, layout


def brand():
    logo = ROOT / "ios/Workspace/Assets.xcassets/AppIcon.appiconset/AppIcon-Dark-1024.png"
    icon = QPixmap(str(logo)).scaled(
        84, 84, Qt.AspectRatioMode.KeepAspectRatio, Qt.TransformationMode.SmoothTransformation
    )
    canvas = QPixmap(84, 84)
    canvas.fill(Qt.GlobalColor.transparent)
    with QPainter(canvas) as brush:
        brush.setRenderHint(QPainter.RenderHint.Antialiasing)
        path = QPainterPath()
        path.addRoundedRect(0, 0, 84, 84, 19, 19)
        brush.setClipPath(path)
        brush.drawPixmap(0, 0, icon)
    canvas.setDevicePixelRatio(2)
    return canvas


def invitation_image(invite):
    data = json.dumps(invite, ensure_ascii=False, separators=(",", ":"))
    qr = qrcode.QRCode(border=4, error_correction=qrcode.constants.ERROR_CORRECT_M)
    qr.add_data(data.encode("utf-8"))
    grid = qr.get_matrix()
    scale = 640 // len(grid)
    size = len(grid) * scale
    image = QPixmap(size, size)
    image.fill(Qt.GlobalColor.white)
    with QPainter(image) as brush:
        ink = QColor("#0b1b20")
        for y, row in enumerate(grid):
            for x, dark in enumerate(row):
                if dark:
                    brush.fillRect(x * scale, y * scale, scale, scale, ink)
    image.setDevicePixelRatio(2)
    return image
