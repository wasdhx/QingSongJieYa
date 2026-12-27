"""Windows desktop interface. Work is performed exclusively by Worker."""

from __future__ import annotations

from dataclasses import replace
from pathlib import Path

from PySide6.QtCore import Qt, QTimer, QUrl
from PySide6.QtGui import QColor, QDesktopServices, QKeySequence, QShortcut
from PySide6.QtWidgets import (
    QApplication,
    QButtonGroup,
    QFileDialog,
    QGridLayout,
    QInputDialog,
    QLineEdit,
    QMainWindow,
    QProgressBar,
    QSizePolicy,
    QStackedWidget,
    QTreeWidgetItem,
    QVBoxLayout,
    QWidget,
)

from . import __version__
from .passwords import Book, valid
from .preferences import Options, user_folder
from .widgets import (
    BookEditor,
    Browser,
    Filters,
    btn,
    card,
    check,
    fmt,
    label,
    notice,
    row,
    table,
)
from .worker import Worker
from .workflow import Job, safe_name

YES = Qt.CheckState.Checked
NO = Qt.CheckState.Unchecked
STATES = {"成功": "#087451", "未完成": "#b73326", "需检查": "#a85d00", "已取消": "#586d82"}


def compact(w, text):
    w.setToolTip(text)
    w.setText(w.fontMetrics().elidedText(text, Qt.TextElideMode.ElideMiddle, max(140, w.width() - 3)))


def fit_label(name=""):
    w = label("", name)
    w.setSizePolicy(QSizePolicy.Policy.Expanding, QSizePolicy.Policy.Preferred)
    w.setMinimumWidth(1)
    return w


class Window(QMainWindow):
    def __init__(self, engine, settings=None):
        super().__init__()
        self.setWindowTitle(f"轻松解压 {__version__}  ·  Windows 11")
        self.setAcceptDrops(True)
        self.engine = Path(engine)
        self.folder = settings or user_folder()
        self.opts = Options.load(self.folder)
        self.book = Book(self.folder)
        self.paths = []
        self.archives = []
        self.reports = []
        self.output = None
        self.worker = None
        self.packing = False
        self.closing = False
        self.dirty = False
        self.retry_indexes = []
        self.timer = QTimer(self)
        self.timer.setInterval(300)
        self.timer.timeout.connect(self.tick)
        self.resize(822, 680)
        self.setMinimumSize(720, 580)
        center = QWidget()
        self.setCentralWidget(center)
        main = QVBoxLayout(center)
        main.setContentsMargins(22, 15, 22, 16)
        main.setSpacing(13)
        self.header(main)
        self.stack = QStackedWidget()
        main.addWidget(self.stack, 1)
        self.welcome()
        self.queue()
        self.results()
        self.running()
        self.settings_panel(main)
        self.footer(main)
        self.hotkeys = []
        for key, fn in [("Ctrl+O", self.files), ("Ctrl+Shift+O", self.directory), ("Esc", self.escape)]:
            shortcut = QShortcut(QKeySequence(key), self)
            shortcut.activated.connect(fn)
            self.hotkeys.append(shortcut)
        self.refresh()

    def header(self, main):
        self.extract_mode = btn("解压", lambda: self.change_mode(False))
        self.pack_mode = btn("压缩准备", lambda: self.change_mode(True))
        self.mode_buttons = QButtonGroup(self)
        for w in (self.extract_mode, self.pack_mode):
            w.setCheckable(True)
            w.setMinimumWidth(96)
            self.mode_buttons.addButton(w)
        self.extract_mode.setChecked(True)
        self.book_button = btn("密码本", self.edit_book)
        self.help_button = btn("使用说明", self.help, "link")
        main.addLayout(row(self.extract_mode, self.pack_mode, None, self.help_button, self.book_button))

    def welcome(self):
        self.drop, box = card("drop", 12)
        self.stack.addWidget(self.drop)
        box.addStretch()
        icon = label("")
        icon.setPixmap(QApplication.windowIcon().pixmap(84, 84))
        box.addWidget(icon, 0, Qt.AlignmentFlag.AlignHCenter)
        self.head = label("把文件或文件夹拖到这里", "large")
        self.tip = label("", "hint")
        for w in (self.head, self.tip):
            box.addWidget(w, 0, Qt.AlignmentFlag.AlignHCenter)
        box.addSpacing(7)
        self.pick_files = btn("选择文件", self.files, "primary")
        self.pick_folder = btn("选择文件夹", self.directory)
        for w in (self.pick_files, self.pick_folder):
            w.setMinimumWidth(126)
            w.setMinimumHeight(37)
        box.addLayout(row(None, self.pick_files, self.pick_folder, None, space=12))
        box.addStretch()

    def queue(self):
        self.list_page = QWidget()
        self.stack.addWidget(self.list_page)
        box = QVBoxLayout(self.list_page)
        box.setContentsMargins(0, 0, 0, 0)
        box.setSpacing(8)
        self.search = QLineEdit()
        self.search.setClearButtonEnabled(True)
        self.search.setPlaceholderText("搜索包名、卷名或路径")
        self.search.textChanged.connect(self.search_rows)
        self.again = btn("重新扫描", self.scan, "link")
        box.addLayout(
            row(
                self.search,
                btn("添加文件", self.files),
                btn("添加文件夹", self.directory),
                self.again,
                btn("清空", self.clear, "link"),
            )
        )
        self.items = table(["原件名称", "类型", "大小", "来源文件夹", "输出目录主名"], 0)
        self.items.setColumnWidth(1, 106)
        self.items.setColumnWidth(2, 87)
        self.items.setColumnWidth(3, 172)
        self.items.setColumnWidth(4, 155)
        self.items.itemChanged.connect(self.selection)
        self.items.currentItemChanged.connect(self.selection)
        self.items.itemDoubleClicked.connect(self.details)
        box.addWidget(self.items, 1)
        self.select_all = btn("全选", lambda: self.mark("all"), "link")
        self.select_split = btn("仅选分卷", lambda: self.mark("split"), "link")
        self.select_matches = btn("仅选匹配项", lambda: self.mark("matches"), "link")
        self.inspect = btn("预览包内文件", self.preview)
        self.info = btn("查看原件", self.details)
        self.queue_controls = QWidget()
        controls = row(self.select_all, self.select_split, self.select_matches, None, self.info, self.inspect)
        controls.setContentsMargins(0, 0, 0, 0)
        self.queue_controls.setLayout(controls)
        box.addWidget(self.queue_controls)
        self.plan_summary = label("", "status", True)
        box.addWidget(self.plan_summary)

    def results(self):
        self.result_page, box = card(padding=12)
        self.stack.addWidget(self.result_page)
        self.summary = label("", "section")
        self.problems = check("只看异常")
        self.problems.toggled.connect(self.show_problems)
        box.addLayout(row(self.summary, None, self.problems))
        self.history = table(["原件名称", "状态", "用时", "实际去向"], 3)
        self.history.setColumnWidth(0, 230)
        self.history.setColumnWidth(1, 80)
        self.history.setColumnWidth(2, 83)
        self.history.currentItemChanged.connect(self.result_selected)
        self.history.itemDoubleClicked.connect(self.open_folder)
        box.addWidget(self.history)
        self.detail = fit_label("hint")
        box.addWidget(self.detail)
        self.inner = btn("继续解压内包", self.resume_inner)
        self.locate = btn("查看原件", self.locate_source, "link")
        self.open_output = btn("打开文件夹", self.open_folder)
        box.addLayout(row(self.inner, self.locate, None, btn("详情", self.result_info), self.open_output))

    def running(self):
        self.progress_page, box = card(padding=28)
        self.stack.addWidget(self.progress_page)
        box.addStretch()
        self.current = fit_label("section")
        self.phase = label("", "large")
        self.percent = label("", "status")
        self.bar = QProgressBar()
        self.bar.setTextVisible(False)
        self.stats = label("", "hint")
        box.addWidget(self.current)
        box.addLayout(row(self.phase, None, self.percent))
        box.addSpacing(5)
        box.addWidget(self.bar)
        box.addWidget(self.stats)
        self.request = QWidget()
        form = QVBoxLayout(self.request)
        form.setContentsMargins(0, 15, 0, 0)
        self.input = QLineEdit()
        self.input.returnPressed.connect(self.submit)
        self.store = check("验证成功后保存到本机并设为常用")
        form.addWidget(self.input)
        form.addLayout(row(self.store, None, btn("跳过此项", self.skip), btn("确定", self.submit, "primary")))
        box.addWidget(self.request)
        self.request.hide()
        box.addStretch()

    def settings_panel(self, main):
        self.panel, box = card(padding=14)
        main.addWidget(self.panel)
        self.switches = {}
        grid = QGridLayout()
        grid.setVerticalSpacing(8)
        grid.setHorizontalSpacing(12)
        for i, (key, title) in enumerate(
            [
                ("nested", "连续解压"),
                ("embedded", "识别附加压缩包"),
                ("cross", "跨文件夹查找分卷"),
                ("tidy", "去掉多余文件夹"),
                ("merge", "合并同名文件夹"),
                ("subfolders", "包含子文件夹"),
            ]
        ):
            w = check(title, getattr(self.opts, key))
            w.toggled.connect(lambda v, k=key: self.setting(k, v))
            self.switches[key] = w
            grid.addWidget(w, i // 3, i % 3)
        box.addLayout(grid)
        self.filter = check("只保留指定类型", self.opts.filtering)
        self.filter.toggled.connect(lambda v: self.setting("filtering", v))
        self.types = btn("选择类型…", self.edit_filter, "link")
        self.secret = QLineEdit()
        self.secret.setMaxLength(4095)
        self.secret.setEchoMode(QLineEdit.EchoMode.Password)
        self.secret.setPlaceholderText("本批密码（可选，不保存）")
        self.secret.setMaximumWidth(265)
        box.addLayout(row(self.filter, self.types, None, self.secret))
        self.path = fit_label("hint")
        self.path.setMinimumWidth(120)
        self.default = btn("恢复默认", self.reset_output, "link")
        self.choose = btn("更改位置…", self.destination)
        destination = row(label("解压到"), self.path, self.default, self.choose)
        destination.setStretch(1, 1)
        box.addLayout(destination)
        self.planning, plan = card()
        main.addWidget(self.planning)
        self.plan_recursive = check("包含子文件夹", self.opts.subfolders)
        self.plan_recursive.toggled.connect(lambda value: self.switches["subfolders"].setChecked(value))
        plan.addLayout(row(label("压缩准备", "section"), None, self.plan_recursive))
        plan.addWidget(label("统计文件、文件夹和总大小。当前版本只做准备，不创建压缩包。", "hint"))

    def footer(self, main):
        self.note = fit_label("hint")
        self.reset = btn("新任务", self.clear)
        self.pause = btn("暂停", self.toggle_pause)
        self.cancel = btn("取消本批", self.cancel_task)
        self.primary = btn("开始解压", self.action, "primary")
        self.primary.setMinimumWidth(136)
        self.primary.setMinimumHeight(39)
        main.addLayout(row(self.note, self.reset, self.pause, self.cancel, self.primary))

    def files(self):
        if not self.worker and not self.reports:
            paths, _ = QFileDialog.getOpenFileNames(self, "添加文件", "", "所有文件 (*)")
            self.add(paths)

    def directory(self):
        if not self.worker and not self.reports:
            path = QFileDialog.getExistingDirectory(self, "添加文件夹")
            if path:
                self.add([path])

    def dragEnterEvent(self, event):
        if not self.worker and not self.reports and any(url.isLocalFile() for url in event.mimeData().urls()):
            event.setDropAction(Qt.DropAction.CopyAction)
            event.accept()
            self.drag_style(True)

    def drag_style(self, active):
        self.drop.setProperty("drag", active)
        self.drop.style().unpolish(self.drop)
        self.drop.style().polish(self.drop)
        self.head.setText("松开即可添加" if active else "把文件或文件夹拖到这里")

    def dragLeaveEvent(self, event):
        self.drag_style(False)

    def dropEvent(self, event):
        self.drag_style(False)
        if not self.worker and not self.reports:
            event.setDropAction(Qt.DropAction.CopyAction)
            event.accept()
            self.add([u.toLocalFile() for u in event.mimeData().urls() if u.isLocalFile()])

    def add(self, paths):
        if not paths or self.worker:
            return
        self.paths = list(dict.fromkeys([*self.paths, *(Path(p).absolute() for p in paths)]))
        self.scan()

    def scan(self):
        self.search.clear()
        self.dirty = False
        if self.pack_mode.isChecked():
            self.populate([])
            self.plan_summary.setText("准备就绪，可开始统计。")
            self.refresh()
        elif self.paths:
            self.start("scan", self.paths.copy())

    def populate(self, groups):
        previous = {
            a.parts: self.items.topLevelItem(i).checkState(0) == YES
            for i, a in enumerate(self.archives)
            if self.items.topLevelItem(i)
        }
        self.archives = groups
        self.items.blockSignals(True)
        self.items.clear()
        self.items.setColumnHidden(4, self.pack_mode.isChecked())
        if self.pack_mode.isChecked():
            for path in self.paths:
                QTreeWidgetItem(
                    self.items,
                    [path.name or str(path), "文件夹" if path.is_dir() else "文件", "—", str(path.parent)],
                )
        for group in groups:
            kind = group.kind.upper()
            if group.offset:
                kind += " · 附加包"
            if len(group.parts) > 1:
                kind += f" · {len(group.parts)} 卷"
            name = group.stem if safe_name(group.stem) else "需另取名"
            w = QTreeWidgetItem(
                self.items,
                [
                    group.source.name,
                    "需检查" if group.error else kind,
                    fmt(group.size),
                    str(group.parent),
                    "—" if group.error else name,
                ],
            )
            w.setToolTip(0, group.error or "\n".join(str(p) for p in group.parts[:80]))
            w.setToolTip(3, str(group.parent))
            w.setToolTip(4, group.error or f"{name}（如已存在将自动编号）")
            if group.error:
                w.setForeground(1, QColor("#b73326"))
            else:
                w.setCheckState(0, YES if previous.get(group.parts, True) else NO)
        if self.items.topLevelItemCount():
            self.items.setCurrentItem(self.items.topLevelItem(0))
        self.items.blockSignals(False)
        self.search_rows()

    def search_rows(self):
        query = self.search.text().strip().casefold()
        for i in range(self.items.topLevelItemCount()):
            w = self.items.topLevelItem(i)
            match = (
                any(query in str(p).casefold() for p in self.archives[i].parts)
                if self.archives
                else (query in str(self.paths[i]).casefold())
            )
            w.setHidden(not match)
        current = self.items.currentItem()
        if not current or current.isHidden():
            self.items.setCurrentItem(
                next(
                    (
                        self.items.topLevelItem(i)
                        for i in range(self.items.topLevelItemCount())
                        if not self.items.topLevelItem(i).isHidden()
                    ),
                    None,
                )
            )
        self.selection()

    def mark(self, choice):
        self.items.blockSignals(True)
        for i, group in enumerate(self.archives):
            w = self.items.topLevelItem(i)
            if not group.error:
                take = (
                    choice == "all"
                    or (choice == "split" and len(group.parts) > 1)
                    or (choice == "matches" and not w.isHidden())
                )
                w.setCheckState(0, YES if take else NO)
        self.items.blockSignals(False)
        self.selection()

    def chosen(self):
        return [
            Job(group)
            for i, group in enumerate(self.archives)
            if not group.error and self.items.topLevelItem(i).checkState(0) == YES
        ]

    def highlighted(self):
        i = self.items.indexOfTopLevelItem(self.items.currentItem())
        return self.archives[i] if 0 <= i < len(self.archives) else None

    def selection(self):
        if self.worker or self.reports or self.pack_mode.isChecked():
            return
        chosen = self.chosen()
        current = self.highlighted()
        self.inspect.setEnabled(bool(current and not current.error and not self.dirty))
        self.info.setEnabled(current is not None)
        self.primary.setEnabled(bool(chosen) or self.dirty)
        if self.dirty:
            text = "扫描选项已更改，请重新扫描。"
        elif current and current.error:
            text = current.error
        elif self.archives:
            text = f"已选 {len(chosen)} / {len(self.archives)} 项　{fmt(sum(j.archive.size for j in chosen))}　原件保留"
            errors = sum(bool(a.error) for a in self.archives)
            if errors:
                text += f"　{errors} 项需检查"
        elif self.paths:
            text = "没有找到可解压的文件，可更改选项或添加其他文件。"
        else:
            text = "保留原件，每个压缩包单独存放，重名自动编号。"
        compact(self.note, text)

    def details(self):
        a = self.highlighted()
        if a:
            text = (
                (a.error or f"输出到  {(self.output or a.parent) / a.stem}（如重名则编号）")
                + "\n\n"
                + "\n".join(str(p) for p in a.parts)
            )
            notice(self, "原件与分卷", text)

    def preview(self):
        a = self.highlighted()
        if a and not a.error:
            self.start("preview", [Job(a)])

    def change_mode(self, pack):
        if pack == self.packing:
            return
        self.packing = pack
        self.secret.clear()
        self.output = None
        if self.paths:
            self.scan()
        else:
            self.refresh()

    def setting(self, key, value):
        setattr(self.opts, key, value)
        if key == "subfolders":
            self.plan_recursive.setChecked(value)
        if key in {"subfolders", "cross", "embedded"} and self.paths and not self.reports:
            self.dirty = True
        self.save()
        self.refresh()

    def save(self):
        try:
            self.opts.save(self.folder)
        except (ValueError, OSError) as exc:
            notice(self, "无法保存选项", str(exc))

    def edit_filter(self):
        dialog = Filters(self, self.opts)
        if dialog.exec():
            self.opts = dialog.opts
            self.filter.setChecked(True)
            self.save()
            self.refresh()

    def edit_book(self):
        dialog = BookEditor(self, self.opts, self.book)
        dialog.exec()
        for name in ("labels", "notes", "comments", "autofill"):
            setattr(self.opts, name, getattr(dialog, name).isChecked())
        self.save()

    def destination(self):
        path = QFileDialog.getExistingDirectory(self, "选择解压位置", str(self.output or ""))
        if path:
            self.output = Path(path)
            self.refresh()

    def reset_output(self):
        self.output = None
        self.refresh()

    def help(self):
        notice(
            self,
            f"轻松解压 {__version__}  ·  Windows 11 x64",
            "选择文件或拖入文件夹。自动识别 ZIP、7z、RAR、TAR、部分改后缀和视频附加包。分卷按组计算，双击查看来源。\n\n"
            "勾选决定整包任务，选中行可预览并只解压某些文件。包内路径保留原名。输出目录重名时添加序号，原件不移动。\n\n"
            "扫描或解压中可以暂停和取消。失败项可重试，已完成的输出会保留。密码本使用当前 Windows 账户保存，"
            "本批密码只用于这次任务。\n\n压缩准备仅统计文件。使用说明和第三方许可在程序目录。\n\n问题反馈  cnczmo@gmail.com",
        )

    def refresh(self):
        busy = bool(self.worker)
        finished = bool(self.reports)
        pack = self.pack_mode.isChecked()
        self.stack.setCurrentWidget(
            self.progress_page
            if busy
            else self.result_page
            if finished
            else self.list_page
            if self.paths
            else self.drop
        )
        self.tip.setText(
            "添加要统计的文件或文件夹" if pack else "支持 ZIP、RAR、7z 和分卷，改过后缀也能识别"
        )
        self.secret.setVisible(not pack)
        for w in (self.extract_mode, self.pack_mode):
            w.setEnabled(not busy and not finished)
        self.book_button.setVisible(not pack)
        self.book_button.setEnabled(not busy)
        self.help_button.setEnabled(not busy)
        self.reset.setVisible(finished)
        self.panel.setVisible(
            not busy and not pack and (not finished or any(not r.output for r in self.reports))
        )
        self.planning.setVisible(not busy and pack)
        self.primary.setVisible(not busy)
        self.pause.setVisible(busy)
        self.cancel.setVisible(busy)
        self.again.setVisible(not pack)
        self.plan_summary.setVisible(pack)
        self.queue_controls.setVisible(not pack)
        self.default.setVisible(bool(self.output))
        compact(self.path, str(self.output) if self.output else "原件所在目录")
        self.primary.setText(
            "开始统计" if pack else "重试未完成项" if finished else "重新扫描" if self.dirty else "开始解压"
        )
        self.primary.setEnabled(bool(self.paths))
        if busy:
            return
        if finished:
            pending = sum(not r.output for r in self.reports)
            self.primary.setVisible(pending > 0)
            compact(
                self.note, f"可重试 {pending} 项，已完成的文件夹保持不变。" if pending else "原件已保留。"
            )
        elif pack:
            compact(self.note, f"已添加 {len(self.paths)} 项　只读取文件信息")
        else:
            self.selection()

    def clear(self):
        self.paths = []
        self.archives = []
        self.reports = []
        self.items.clear()
        self.history.clear()
        self.problems.setChecked(False)
        self.dirty = False
        self.secret.clear()
        self.output = None
        self.search.clear()
        self.refresh()

    def action(self):
        if self.worker:
            return
        if self.pack_mode.isChecked():
            self.start("plan", self.paths.copy())
        elif self.reports:
            self.retry_indexes = [i for i, r in enumerate(self.reports) if not r.output]
            self.start("retry", [self.reports[i].job for i in self.retry_indexes])
        elif self.dirty:
            self.scan()
        else:
            self.start("unpack", self.chosen())

    def start(self, mode, items):
        if self.worker or not items:
            return
        if mode not in ("scan", "plan") and not self.engine.is_file():
            notice(self, "无法启动引擎", "请完整解压 Windows 软件包，确保 runtime 文件夹与轻松解压.exe 同级。")
            return
        self.worker = Worker(
            mode,
            items,
            self.engine,
            replace(self.opts),
            None if mode == "inner" else self.output,
            "" if mode in ("scan", "plan") else self.secret.text(),
            self.book,
        )
        if mode not in ("scan", "plan", "preview"):
            self.secret.clear()
        self.completed = 0
        self.paused = False
        self.pause.setEnabled(True)
        self.pause.setText("暂停")
        self.cancel.setEnabled(True)
        self.request.hide()
        self.bar.show()
        self.refresh()
        text = {"scan": "扫描压缩包", "plan": "统计文件", "preview": "预览清单"}.get(mode, "准备解压")
        self.update_status(
            items[0].name if mode in ("scan", "plan") else items[0].archive.source.name, 0, text, 0, None
        )
        self.worker.progress.connect(self.update_status)
        self.worker.question.connect(self.prompt)
        self.worker.advanced.connect(self.next_item)
        self.worker.finished.connect(self.done)
        self.timer.start()
        self.worker.start()

    def next_item(self, n):
        self.completed = n

    def update_status(self, name, level, stage, total, percent):
        if not self.worker:
            return
        if percent is None:
            self.phase_start = self.worker.elapsed()
        self.total = total
        self.amount = percent
        self.stage = stage
        self.phase.setText("已暂停" if self.paused else stage)
        compact(self.current, f"第 {level} 层    {name}" if level else name)
        self.percent.setText(f"{percent}%" if percent is not None else "")
        self.bar.setRange(0, 0 if percent is None else 100)
        self.bar.setValue(percent or 0)
        self.tick()

    def tick(self):
        if not self.worker:
            return
        elapsed = self.worker.elapsed()
        seconds = max(0.001, elapsed - self.phase_start)
        text = f"已用 {elapsed:.1f} 秒"
        if self.amount is not None and self.total:
            done = self.total * self.amount // 100
            text += f"　约 {fmt(done)} / {fmt(self.total)}"
            if done > 0 and seconds > 0.5 and not self.paused:
                rate = done / seconds
                text += f"　{fmt(rate)}/秒　预计还需 {(self.total - done) / rate:.0f} 秒"
        self.stats.setText(text)
        if self.worker.mode in ("unpack", "retry", "inner"):
            compact(self.note, f"整批已处理 {self.completed} / {len(self.worker.items)} 项")
        else:
            compact(self.note, "本次不产生正式输出。")

    def toggle_pause(self):
        if not self.worker:
            return
        self.paused = not self.paused
        self.worker.freeze(self.paused)
        if self.paused:
            self.worker.control.pause()
        else:
            self.worker.control.resume()
        self.pause.setText("继续" if self.paused else "暂停")
        self.phase.setText("已暂停" if self.paused else self.stage)
        self.tick()

    def cancel_task(self):
        if self.worker:
            self.worker.control.cancel()
            self.cancel.setEnabled(False)
            self.pause.setEnabled(False)
            self.request.hide()
            self.input.clear()
            self.phase.setText("正在取消并清理临时文件")

    def escape(self):
        if self.worker:
            self.cancel_task()

    def prompt(self, mode, name, message, level):
        if not self.worker or self.worker.control.cancelled:
            return
        if self.paused:
            self.toggle_pause()
            self.worker.freeze(True)
        self.prompt_mode = mode
        self.phase.setText(message)
        compact(self.current, f"第 {level} 层    {name}")
        self.input.clear()
        self.input.setEchoMode(QLineEdit.EchoMode.Normal if mode == "name" else QLineEdit.EchoMode.Password)
        self.input.setPlaceholderText("文件夹名称" if mode == "name" else "解压密码")
        self.store.setVisible(mode == "password" and not self.book.error)
        self.store.setChecked(False)
        self.bar.hide()
        self.request.show()
        self.pause.setEnabled(False)
        self.input.setFocus()

    def send_reply(self, answer):
        if self.worker:
            self.request.hide()
            self.bar.show()
            self.input.clear()
            self.pause.setEnabled(True)
            self.worker.answer = answer
            self.worker.reply.set()

    def submit(self):
        value = self.input.text()
        if safe_name(value) if self.prompt_mode == "name" else valid(value):
            self.send_reply((value, self.store.isChecked()))
        else:
            self.input.setFocus()
            self.input.selectAll()
            self.phase.setText(
                "名称不可用，请换一个较短的名称" if self.prompt_mode == "name" else "请输入有效密码"
            )

    def skip(self):
        self.send_reply(None)

    def done(self):
        task = self.worker
        task.wait()
        self.timer.stop()
        self.worker = None
        task.deleteLater()
        self.request.hide()
        self.input.clear()
        if self.closing:
            self.close()
            return
        result = task.data
        if task.mode == "scan":
            self.populate(result or [])
            self.dirty = bool(task.error)
        elif task.mode == "plan" and result is not None:
            files, folders, size, skipped = result
            self.plan_summary.setText(
                f"{files} 个文件　{folders} 个文件夹　共 {fmt(size)}　跳过 {skipped} 项"
            )
        elif task.mode == "retry":
            for index, report in zip(self.retry_indexes, result or []):
                self.reports[index] = report
            self.populate_results()
        elif task.mode == "inner":
            if result:
                # The new row now owns the retry, including after cancellation.
                self.reports[self.inner_index].inner.remove(task.items[0])
            self.reports.extend(result or [])
            self.populate_results()
        elif task.mode == "unpack":
            self.reports = result or []
            self.populate_results()
        self.refresh()
        if task.error:
            if task.control.cancelled:
                compact(self.note, task.error)
            else:
                notice(self, "任务未完成", task.error)
        elif task.mode == "preview":
            job = task.items[0]
            dialog = Browser(self, job, result, self.output or job.archive.parent)
            if dialog.exec() and dialog.selected:
                self.start("unpack", [replace(job, selected=frozenset(dialog.selected))])

    def populate_results(self):
        self.history.clear()
        for r in self.reports:
            name = r.job.archive.source.name
            line = QTreeWidgetItem(
                self.history, [name, r.state, f"{r.elapsed:.1f} 秒", str(r.output or r.message)]
            )
            line.setForeground(1, QColor(STATES[r.state]))
            line.setToolTip(0, str(r.job.archive.source))
            line.setToolTip(3, str(r.output or r.message))
        successes = sum(r.state == "成功" for r in self.reports)
        warnings = sum(r.state == "需检查" for r in self.reports)
        self.summary.setText(
            f"共 {len(self.reports)} 项　成功 {successes}　需检查 {warnings}　"
            f"未交付 {len(self.reports) - successes - warnings}"
        )
        if successes == len(self.reports):
            self.problems.setChecked(False)
        self.show_problems()

    def show_problems(self):
        first = None
        for i, r in enumerate(self.reports):
            line = self.history.topLevelItem(i)
            line.setHidden(self.problems.isChecked() and r.state == "成功")
            if first is None and not line.isHidden():
                first = line
        self.history.setCurrentItem(first)
        self.result_selected()

    def report(self):
        index = self.history.indexOfTopLevelItem(self.history.currentItem())
        return self.reports[index] if 0 <= index < len(self.reports) else None

    def result_selected(self):
        r = self.report()
        self.open_output.setEnabled(bool(r and r.output))
        self.inner.setVisible(bool(r and r.inner))
        self.locate.setEnabled(bool(r))
        compact(self.detail, r.message if r else "")

    def result_info(self):
        r = self.report()
        if r:
            text = r.message + "\n\n原件\n" + "\n".join(str(p) for p in r.job.archive.parts)
            if r.output:
                text += "\n\n已交付\n" + str(r.output)
            if r.inner:
                text += "\n\n保留的内包\n" + "\n".join(str(j.archive.source) for j in r.inner)
            notice(self, "任务详情", text)

    def resume_inner(self):
        r = self.report()
        if not r or not r.inner:
            return
        idx = 0
        if len(r.inner) > 1:
            items = [str(j.archive.source) for j in r.inner]
            value, ok = QInputDialog.getItem(self, "继续解压", "选择保留的内包", items, editable=False)
            if not ok:
                return
            idx = items.index(value)
        self.inner_index = self.history.indexOfTopLevelItem(self.history.currentItem())
        self.start("inner", [r.inner[idx]])

    def open_folder(self):
        r = self.report()
        if r and r.output:
            self.open_path(r.output)

    def locate_source(self):
        r = self.report()
        if r:
            self.open_path(r.job.archive.source.parent)

    def open_path(self, path):
        if not path.is_dir() or not QDesktopServices.openUrl(QUrl.fromLocalFile(str(path))):
            notice(self, "无法打开文件夹", str(path))

    def resizeEvent(self, event):
        super().resizeEvent(event)
        if hasattr(self, "note"):
            for w in (self.path, self.current, self.detail, self.note):
                if w.toolTip():
                    compact(w, w.toolTip())

    def closeEvent(self, event):
        if self.worker:
            self.closing = True
            self.cancel_task()
            event.ignore()
        else:
            self.secret.clear()
            super().closeEvent(event)
