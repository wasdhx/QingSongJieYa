"""A foreground queue with only one active 7-Zip process and one input request."""

from __future__ import annotations

import threading
import time

from PySide6.QtCore import QThread, Signal

from .engine import Cancelled, Control
from .scan import scan
from .workflow import Batch, explain, plan_files


class Worker(QThread):
    progress = Signal(str, int, str, object, object)
    question = Signal(str, str, str, int)
    advanced = Signal(int)

    def __init__(self, mode, items, engine, options, output, secret, book):
        super().__init__()
        self.mode = mode
        self.items = items
        self.options = options
        self.control = Control()
        self.reply = threading.Event()
        self.answer = None
        self.data = None
        self.error = ""
        self.started_at = time.monotonic()
        self.hold = None
        self.inactive = 0
        self.batch = Batch(
            engine,
            options,
            control=self.control,
            book=book,
            output=output,
            batch_password=secret,
            ask=self.ask,
            status=self.progress.emit,
            clock=self.elapsed,
        )

    def freeze(self, value):
        if value and self.hold is None:
            self.hold = time.monotonic()
        elif not value and self.hold is not None:
            self.inactive += time.monotonic() - self.hold
            self.hold = None

    def elapsed(self):
        return (self.hold or time.monotonic()) - self.started_at - self.inactive

    def ask(self, mode, name, message, level):
        self.answer = None
        self.reply.clear()
        self.freeze(True)
        self.question.emit(mode, name, message, level)
        try:
            while not self.reply.wait(0.1):
                self.control.check()
            return self.answer
        finally:
            self.freeze(False)

    def run(self):
        try:
            if self.mode == "scan":
                self.data = scan(
                    self.items,
                    recursive=self.options.subfolders,
                    cross=self.options.cross,
                    embedded=self.options.embedded,
                    check=self.control.check,
                )
            elif self.mode == "plan":
                self.data = plan_files(self.items, self.options.subfolders, self.control.check)
            elif self.mode == "preview":
                self.data = self.batch.preview(self.items[0])
            else:
                self.data = []
                self.batch.run(self.items, self.complete_item)
        except Cancelled:
            self.error = "任务已取消，原件已保留。"
        except Exception as exc:  # noqa: BLE001 - the UI must receive worker errors across the thread boundary
            self.error = explain(exc)
        finally:
            self.batch.recent = self.batch.password = ""
            self.answer = None

    def complete_item(self, result):
        self.data.append(result)
        self.advanced.emit(len(self.data))
