"""Qt controls shared by the main window, archive browser and password book."""

from __future__ import annotations

from dataclasses import replace
from pathlib import Path

from PySide6.QtCore import QEvent, QLibraryInfo, Qt, QTimer, QTranslator
from PySide6.QtGui import QColor, QIcon, QPalette
from PySide6.QtWidgets import (
    QAbstractItemView,
    QCheckBox,
    QDialog,
    QFileDialog,
    QFormLayout,
    QFrame,
    QHBoxLayout,
    QHeaderView,
    QLabel,
    QLineEdit,
    QMessageBox,
    QPushButton,
    QSizePolicy,
    QTreeWidget,
    QTreeWidgetItem,
    QVBoxLayout,
)

from . import passwords

STYLE = """
QWidget { color: #1b2e44; font-size: 14px; }
QMainWindow, QDialog { background: #f4f7fb; }
QLabel { background: transparent; }
QLabel#large { font-size: 21px; font-weight: 600; letter-spacing: 0.4px; }
QLabel#section { font-size: 15px; font-weight: 600; }
QLabel#hint { color: #566b82; font-size: 13px; }
QLabel#status { color: #125eac; font-weight: 600; }
QFrame#card, QTreeWidget { background: white; border: 1px solid #d9e2ed; border-radius: 10px; }
QFrame#drop { border: 1px dashed #78aee3; border-radius: 12px; background: #f1f8ff; }
QFrame#drop[drag="true"] { border: 2px solid #0967c5; background: #deefff; }
QLineEdit { border: 1px solid #c9d5e3; border-radius: 6px; background: white; padding: 6px 8px; }
QLineEdit:focus { border: 1px solid #1979d4; border-bottom: 2px solid #1267bf; }
QLineEdit:disabled { color: #78879b; background: #eef2f7; }
QPushButton { padding: 6px 13px; min-height: 19px; border-radius: 6px; border: 1px solid #c8d5e1; background: white; }
QPushButton:hover { background: #eaf3ff; border-color: #98b7db; }
QPushButton:pressed { background: #d5e6fc; }
QPushButton#primary, QPushButton:checked { color: white; background: #0969c3; border-color: #0969c3; font-weight: 600; }
QPushButton#primary:hover, QPushButton:checked:hover { background: #07589f; }
QPushButton#link { color: #0a60af; border: none; padding: 4px 6px; background: transparent; }
QPushButton#link:hover { background: #e5effb; }
QPushButton:disabled, QPushButton#primary:disabled { color: #77899d; background: #e5ebf2; border-color: #dae2eb; }
QPushButton#link:disabled { color: #8999ab; }
QPushButton:focus { border-color: #1a6ec8; }
QCheckBox { spacing: 6px; min-height: 22px; }
QCheckBox:disabled { color: #8595a6; }
QTreeWidget { outline: 0; padding: 3px; alternate-background-color: #f7faff; }
QTreeWidget::item { padding: 6px 2px; }
QTreeWidget::item:selected { background: #deefff; color: #163d65; }
QHeaderView::section { background: white; padding: 7px 5px; color: #566b82; font-size: 13px; border: none; border-bottom: 1px solid #e1e8f0; }
QProgressBar { background: #dce6f2; border: none; border-radius: 4px; max-height: 9px; min-height: 9px; }
QProgressBar::chunk { border-radius: 4px; background: #0871ce; }
QToolTip { background: white; border: 1px solid #adbdcf; padding: 6px; }
"""


def theme(app):
    translator = QTranslator(app)
    if translator.load("qtbase_zh_CN", QLibraryInfo.path(QLibraryInfo.LibraryPath.TranslationsPath)):
        app.installTranslator(translator)
    app.setStyle("Fusion")
    app.styleHints().setColorScheme(Qt.ColorScheme.Light)
    palette = app.palette()
    for role, color in [
        ("Window", "#f4f7fb"),
        ("WindowText", "#1b2e44"),
        ("Text", "#1b2e44"),
        ("Base", "white"),
        ("Button", "white"),
        ("ButtonText", "#1b2e44"),
        ("Highlight", "#076bc6"),
        ("HighlightedText", "white"),
        ("PlaceholderText", "#687e95"),
        ("ToolTipBase", "white"),
        ("ToolTipText", "#1b2e44"),
        ("Light", "white"),
        ("Dark", "#b1bfd1"),
    ]:
        palette.setColor(getattr(QPalette.ColorRole, role), QColor(color))
    app.setPalette(palette)
    app.setStyleSheet(STYLE)
    root = Path(__file__).resolve().parent.parent
    app.setWindowIcon(
        QIcon(str(root / "app.ico" if (root / "app.ico").exists() else root / "launcher/app.ico"))
    )


def fmt(size):
    for unit in ("B", "KiB", "MiB", "GiB", "TiB"):
        if size < 1024 or unit == "TiB":
            return f"{size:.0f} B" if unit == "B" else f"{size:.1f} {unit}"
        size /= 1024


def label(text, name="", wrap=False):
    w = QLabel()
    w.setTextFormat(Qt.TextFormat.PlainText)
    w.setText(text)
    w.setObjectName(name)
    w.setWordWrap(wrap)
    return w


def btn(text, callback, name=""):
    w = QPushButton(text)
    w.setSizePolicy(QSizePolicy.Policy.Fixed, QSizePolicy.Policy.Fixed)
    w.setObjectName(name)
    w.setAutoDefault(False)
    w.clicked.connect(callback)
    return w


def check(text, value=False):
    w = QCheckBox(text)
    w.setChecked(value)
    return w


def row(*children, space=9):
    layout = QHBoxLayout()
    layout.setSpacing(space)
    for child in children:
        if child is None:
            layout.addStretch()
        else:
            layout.addWidget(child)
    return layout


def card(name="card", padding=15):
    w = QFrame()
    w.setObjectName(name)
    layout = QVBoxLayout(w)
    layout.setSpacing(10)
    layout.setContentsMargins(padding, padding, padding, padding)
    return w, layout


def table(titles, stretch=0, tree=False):
    w = QTreeWidget()
    w.setColumnCount(len(titles))
    w.setHeaderLabels(titles)
    w.setRootIsDecorated(tree)
    w.setUniformRowHeights(True)
    w.setAlternatingRowColors(True)
    w.setSelectionMode(QAbstractItemView.SelectionMode.SingleSelection)
    w.setTextElideMode(Qt.TextElideMode.ElideMiddle)
    w.header().setStretchLastSection(False)
    w.header().setSectionResizeMode(stretch, QHeaderView.ResizeMode.Stretch)
    return w


def notice(parent, title, text):
    d = QMessageBox(parent)
    d.setWindowTitle(title)
    d.setTextFormat(Qt.TextFormat.PlainText)
    d.setText(text)
    d.addButton("知道了", QMessageBox.ButtonRole.AcceptRole)
    d.exec()


class Filters(QDialog):
    def __init__(self, parent, opts):
        super().__init__(parent)
        self.setWindowTitle("选择保留类型")
        self.setMinimumWidth(440)
        self.opts = opts
        layout = QVBoxLayout(self)
        layout.setContentsMargins(22, 20, 22, 20)
        layout.setSpacing(12)
        layout.addWidget(label("只保留指定类型", "large"))
        layout.addWidget(label("完整解压并核对后再筛选。内包有异常时保留全部文件。", "hint"))
        self.videos = check("视频", opts.videos)
        self.images = check("图片", opts.images)
        layout.addLayout(row(self.videos, self.images, None, space=22))
        self.other = QLineEdit(opts.other)
        self.other.setPlaceholderText("其他扩展名，例如 srt, ass, mp3, pdf")
        layout.addWidget(self.other)
        self.recognize = check("根据文件内容识别常见视频和图片", opts.recognize)
        self.combine = check("同一个包的文件集中存放，重名自动编号", opts.combine)
        layout.addWidget(self.recognize)
        layout.addWidget(self.combine)
        layout.addLayout(row(None, btn("取消", self.reject), btn("应用并开启", self.apply, "primary")))

    def apply(self):
        options = replace(
            self.opts,
            videos=self.videos.isChecked(),
            images=self.images.isChecked(),
            recognize=self.recognize.isChecked(),
            combine=self.combine.isChecked(),
            other=self.other.text().strip(),
            filtering=True,
        )
        try:
            options.extensions()
        except ValueError as e:
            notice(self, "请检查类型", str(e))
            return
        self.opts = options
        self.accept()


class Browser(QDialog):
    def __init__(self, parent, job, entries, destination):
        super().__init__(parent)
        self.setWindowTitle("预览包内文件")
        self.resize(770, 560)
        self.selected = set()
        self.nodes = {}
        layout = QVBoxLayout(self)
        layout.setContentsMargins(18, 18, 18, 18)
        layout.setSpacing(11)
        title = label(job.archive.source.name, "section", True)
        layout.addWidget(title)
        layout.addWidget(label("仅解出勾选内容，保留相对路径。此次跳过连续解压、整理和筛选。", "hint"))
        self.search = QLineEdit()
        self.search.setClearButtonEnabled(True)
        self.search.setPlaceholderText("搜索包内路径")
        self.search.textChanged.connect(self.search_paths)
        layout.addLayout(
            row(self.search, btn("全选", lambda: self.mark(True)), btn("全不选", lambda: self.mark(False)))
        )
        self.tree = table(["名称", "大小", "内容"], tree=True)
        layout.addWidget(self.tree)
        self.entries = {e.path: e for e in entries}
        for path, entry in self.entries.items():
            parent_node = self.tree.invisibleRootItem()
            current = ""
            for component in path.split("/"):
                current = current + "/" + component if current else component
                if current not in self.nodes:
                    node = QTreeWidgetItem(parent_node, [component, "", "目录"])
                    node.setFlags(
                        node.flags() | Qt.ItemFlag.ItemIsAutoTristate | Qt.ItemFlag.ItemIsUserCheckable
                    )
                    node.setCheckState(0, Qt.CheckState.Unchecked)
                    node.setToolTip(0, current)
                    self.nodes[current] = node
                parent_node = self.nodes[current]
            if not entry.is_dir:
                parent_node.setText(1, fmt(entry.size))
                parent_node.setText(2, "加密文件" if entry.encrypted else "文件")
        self.tree.expandToDepth(0)
        # A directory toggle may emit a signal for every descendant. Count once
        # when control returns to the event loop, including for large archives.
        self.recount = QTimer(self)
        self.recount.setSingleShot(True)
        self.recount.timeout.connect(self.count)
        self.tree.itemChanged.connect(lambda: self.recount.start(0))
        self.summary = label("", "status")
        self.extract_button = btn("解压所选", self.accept, "primary")
        self.count()
        dest = label(f"保存到  {destination}", "hint", True)
        layout.addWidget(dest)
        layout.addLayout(row(self.summary, None, btn("关闭预览", self.reject), self.extract_button))

    def search_paths(self, text):
        query = text.strip().casefold()
        # Keep all ancestors of a match visible, including implicit directories.
        for path, node in reversed(self.nodes.items()):
            show = query in path.casefold() or any(
                not node.child(i).isHidden() for i in range(node.childCount())
            )
            node.setHidden(not show)
            if show and query:
                node.setExpanded(True)

    def mark(self, value):
        self.tree.blockSignals(True)
        for i in range(self.tree.topLevelItemCount()):
            self.tree.topLevelItem(i).setCheckState(
                0, Qt.CheckState.Checked if value else Qt.CheckState.Unchecked
            )
        self.tree.blockSignals(False)
        self.count()

    def count(self):
        self.selected = {k for k in self.entries if self.nodes[k].checkState(0) == Qt.CheckState.Checked}
        size = sum(self.entries[k].size for k in self.selected)
        self.summary.setText(f"已选 {len(self.selected)} / {len(self.entries)} 项　{fmt(size)}")
        self.extract_button.setEnabled(bool(self.selected))

    def accept(self):
        self.count()
        if self.selected:
            super().accept()


class BookEditor(QDialog):
    def __init__(self, parent, opts, book):
        super().__init__(parent)
        self.setWindowTitle("密码本")
        self.resize(650, 590)
        self.book = book
        self.opts = opts
        self.index = None
        layout = QVBoxLayout(self)
        layout.setContentsMargins(18, 18, 18, 18)
        layout.setSpacing(10)
        layout.addWidget(label("本机密码本", "large"))
        layout.addWidget(
            label(
                book.error or "手动保存的记录由当前 Windows 账户加密。选中记录可以编辑或查看。", "hint", True
            )
        )
        self.table = table(["名称", "优先", "成功次数", "关联目录"], 3)
        self.table.setColumnWidth(0, 175)
        self.table.setColumnWidth(1, 62)
        self.table.setColumnWidth(2, 85)
        layout.addWidget(self.table)
        self.table.currentItemChanged.connect(self.load)
        self.name = QLineEdit()
        self.secret = QLineEdit()
        self.secret.setEchoMode(QLineEdit.EchoMode.Password)
        self.visible = check("显示")
        self.visible.toggled.connect(
            lambda on: self.secret.setEchoMode(
                QLineEdit.EchoMode.Normal if on else QLineEdit.EchoMode.Password
            )
        )
        self.favorite = check("设为常用")
        self.path = QLineEdit()
        self.path.setReadOnly(True)
        self.path.setPlaceholderText("可选，仅优先匹配此来源文件夹")
        form = QFormLayout()
        form.addRow("名称", self.name)
        form.addRow("密码", row(self.secret, self.visible, self.favorite))
        form.addRow("来源", row(self.path, btn("选择", self.browse), btn("解除", self.path.clear)))
        layout.addLayout(form)
        self.delete_button = btn("删除记录", self.remove)
        self.store_button = btn("保存记录", self.store, "primary")
        self.store_button.setEnabled(not book.error)
        layout.addLayout(row(self.delete_button, None, btn("新增", self.reset), self.store_button))
        self.labels = check("识别文件名中明确标注的密码", opts.labels)
        self.notes = check("读取同目录的密码说明文件", opts.notes)
        self.comments = check("读取 ZIP 归档注释中的密码标注", opts.comments)
        self.autofill = check("自动填写本机记录，复用本批手输成功的密码", opts.autofill)
        layout.addLayout(row(self.labels, None, self.notes))
        layout.addLayout(row(self.comments, None))
        layout.addLayout(row(self.autofill, None, btn("完成", self.accept)))
        self.reload()

    def event(self, event):
        if event.type() == QEvent.Type.WindowDeactivate and hasattr(self, "visible"):
            self.visible.setChecked(False)
        return super().event(event)

    def browse(self):
        value = QFileDialog.getExistingDirectory(self, "关联来源文件夹")
        if value:
            self.path.setText(str(Path(value)))

    def reset(self):
        self.table.setCurrentItem(None)
        self.load(None)
        self.name.setFocus()

    def load(self, current):
        self.index = self.table.indexOfTopLevelItem(current) if current else None
        item = self.book.records[self.index] if current else passwords.Record("", "", not self.book.records)
        self.name.setText(item.name)
        self.visible.setChecked(False)
        self.secret.setText(item.value)
        self.favorite.setChecked(item.favorite)
        self.path.setText(item.folder)
        self.delete_button.setEnabled(current is not None)

    def reload(self):
        self.table.clear()
        for r in self.book.records:
            line = QTreeWidgetItem(self.table, [r.name, "常用" if r.favorite else "", str(r.count), r.folder])
            line.setToolTip(3, r.folder)
        self.reset()

    def store(self):
        name, secret = self.name.text().strip(), self.secret.text()
        if not name or not passwords.valid(secret):
            notice(self, "请检查记录", "请填写名称和有效密码。")
            return
        idx = self.index
        items = self.book.records.copy()
        if self.favorite.isChecked():
            items = [replace(r, favorite=False) for r in items]
        record = passwords.Record(name, secret, self.favorite.isChecked(), 0, self.path.text())
        if idx is None:
            items.append(record)
        else:
            if secret == items[idx].value:
                record.count = items[idx].count
            items[idx] = record
        self.apply(items)

    def apply(self, items):
        try:
            self.book.save(items)
            self.reload()
        except OSError as e:
            notice(self, "无法保存密码本", str(e))

    def remove(self):
        if self.index is None:
            return
        confirm = QMessageBox(self)
        confirm.setWindowTitle("删除密码记录")
        confirm.setText("确定删除所选的本机密码记录？")
        confirm.addButton("取消", QMessageBox.ButtonRole.RejectRole)
        yes = confirm.addButton("删除", QMessageBox.ButtonRole.DestructiveRole)
        confirm.exec()
        if confirm.clickedButton() == yes:
            self.apply([item for i, item in enumerate(self.book.records) if i != self.index])
