"""Exercise the Qt event loop and actual worker. All user data goes in a new directory."""

import os
import shutil
import subprocess
import tempfile
import time
import unittest
import zipfile
from pathlib import Path

from PySide6.QtCore import QTimer
from PySide6.QtWidgets import QApplication

from jieya.passwords import Book, Record
from jieya.preferences import Options
from jieya.widgets import BookEditor, Browser, Filters, theme
from jieya.window import YES, Window

SEVEN = os.environ.get("JIEYA_7Z") or shutil.which("7zz") or shutil.which("7z")
SHOTS = os.environ.get("JIEYA_TEST_SHOTS")
APP = QApplication.instance() or QApplication([])
theme(APP)


def wait(condition, timeout=25):
    end = time.monotonic() + timeout
    while not condition():
        if time.monotonic() > end:
            raise AssertionError("Qt event timeout")
        APP.processEvents()
        time.sleep(0.01)
    APP.processEvents()


def snap(widget, name):
    if SHOTS:
        folder = Path(SHOTS)
        folder.mkdir(parents=True, exist_ok=True)
        APP.processEvents()
        assert widget.grab().save(str(folder / (name + ".png")))


@unittest.skipUnless(SEVEN, "Set JIEYA_7Z to the engine executable.")
class WindowTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory(prefix="jieya-ui-")
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name)
        self.w = Window(SEVEN, self.root / "设置")
        self.w.show()
        APP.processEvents()
        self.addCleanup(self.cleanup)
        self.notes = []
        import jieya.window

        previous = jieya.window.notice
        self.addCleanup(setattr, jieya.window, "notice", previous)
        jieya.window.notice = lambda parent, title, text: self.notes.append((title, text))

    def cleanup(self):
        self.w.close()
        wait(lambda: self.w.worker is None)
        self.assertFalse(self.notes)
        self.assertEqual([], list(self.root.rglob(".jieya-*")))

    def idle(self):
        wait(lambda: self.w.worker is None)

    def archive(self, name, entries):
        file = self.root / name
        with zipfile.ZipFile(file, "w") as z:
            for path, data in entries.items():
                z.writestr(path, data)
        return file

    def encrypted(self):
        file = self.root / "加密 演示.7z"
        (self.root / "测试.txt").write_bytes(b"abc")
        subprocess.run(
            [SEVEN, "a", "-p2468", "-mhe=on", file.name, "测试.txt"],
            cwd=self.root,
            check=True,
            stdout=subprocess.DEVNULL,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )
        return file

    def test_home_batch_filter_and_retry(self):
        w = self.w
        snap(w, "home")
        self.assertFalse(w.primary.isEnabled())
        self.assertTrue(w.primary.isVisible())
        first = self.archive("剧集.S03.删掉我zip", {"视频/01.mp4": b"media", "说明.txt": b"skip"})
        second = self.archive("说明书.zip", {"说明.txt": b"keep"})
        w.add([first, second, first])
        self.idle()
        self.assertEqual(len(w.archives), 2)
        w.search.setText("剧集")
        self.assertEqual(len(w.chosen()), 2)
        w.select_matches.click()
        self.assertEqual(len(w.chosen()), 1)
        w.search.clear()
        w.select_all.click()
        w.filter.click()
        self.assertTrue(w.opts.filtering)
        snap(w, "queue")
        w.primary.click()
        self.idle()
        self.assertEqual([r.state for r in w.reports], ["成功", "未完成"])
        output = w.reports[0].output
        self.assertEqual((output / "视频/01.mp4").read_bytes(), b"media")
        self.assertFalse((output / "说明.txt").exists())
        w.problems.click()
        self.assertEqual(w.report().job.archive.source, second)
        snap(w, "retry")
        w.filter.click()
        w.primary.click()
        self.idle()
        self.assertEqual([r.state for r in w.reports], ["成功", "成功"])
        self.assertFalse((self.root / "剧集.S03 (2)").exists())
        self.assertEqual((self.root / "说明书/说明.txt").read_bytes(), b"keep")
        self.assertTrue(first.is_file() and second.is_file())
        snap(w, "done")
        w.reset.click()
        self.assertFalse(w.paths)
        self.assertFalse(w.primary.isEnabled())

    def test_browser_selection_preserves_structure(self):
        w = self.w
        source = self.archive(
            "浏览.zip",
            {"目录/": b"", "目录/01.txt": b"a", "目录/02.txt": b"b", "图片/01.jpg": b"img", "空文件夹/": b""},
        )
        w.add([source])
        self.idle()
        w.filter.setChecked(True)
        errors = []

        def choose():
            dialog = APP.activeModalWidget()
            if not isinstance(dialog, Browser):
                if w.worker:
                    QTimer.singleShot(25, choose)
                return
            try:
                dialog.nodes["目录"].setCheckState(0, YES)
                dialog.nodes["空文件夹"].setCheckState(0, YES)
                APP.processEvents()
                self.assertEqual(set(dialog.selected), {"目录", "目录/01.txt", "目录/02.txt", "空文件夹"})
                snap(dialog, "preview")
                dialog.search.setText("图片")
                self.assertTrue(dialog.nodes["目录"].isHidden())
                self.assertEqual(len(dialog.selected), 4)
                dialog.extract_button.click()
            except Exception as e:  # noqa: BLE001 - pass Qt callback failures back to unittest
                errors.append(e)
                dialog.reject()

        w.inspect.click()
        QTimer.singleShot(1, choose)
        self.idle()
        if errors:
            raise errors[0]
        self.assertEqual(w.reports[0].state, "成功", w.reports)
        folder = w.reports[0].output
        self.assertTrue((folder / "空文件夹").is_dir())
        self.assertEqual((folder / "目录/01.txt").read_bytes(), b"a")
        self.assertEqual((folder / "目录/02.txt").read_bytes(), b"b")
        self.assertFalse((folder / "图片").exists())

    def test_password_cancel_and_retry(self):
        file = self.encrypted()
        w = self.w
        w.add([file])
        self.idle()
        w.primary.click()
        wait(lambda: w.request.isVisible() or not w.worker)
        self.assertTrue(w.request.isVisible(), w.reports)
        snap(w, "prompt")
        w.cancel.click()
        self.idle()
        self.assertEqual(w.reports[0].state, "已取消")
        self.assertFalse((self.root / file.stem).exists())
        w.primary.click()
        wait(lambda: w.request.isVisible())
        w.input.setText("2468")
        if os.name == "nt":
            w.store.setChecked(True)
        w.input.returnPressed.emit()
        self.idle()
        self.assertEqual(w.reports[0].state, "成功", w.reports)
        self.assertEqual((w.reports[0].output / "测试.txt").read_bytes(), b"abc")
        self.assertEqual(w.input.text(), "")
        if os.name == "nt":
            fresh = Book(w.folder)
            self.assertEqual(fresh.records[0].value, "2468")
            self.assertTrue(fresh.records[0].favorite)
            self.assertNotIn(b"2468", fresh.file.read_bytes())

    def test_plan_switch_and_preferences(self):
        w = self.w
        file = self.archive("资料.zip", {"1.txt": b"abc"})
        w.add([file])
        self.idle()
        w.secret.setText("secret")
        w.extract_mode.click()
        self.assertEqual(w.secret.text(), "secret")
        w.switches["embedded"].click()
        self.assertFalse(Options.load(w.folder).embedded)
        self.assertTrue(w.dirty)
        w.pack_mode.click()
        self.assertEqual(w.secret.text(), "")
        self.assertEqual(len(w.paths), 1)
        w.primary.click()
        self.idle()
        self.assertIn("1 个文件", w.plan_summary.text())
        self.assertFalse((self.root / "资料").exists())
        self.assertNotIn("secret", (w.folder / "settings.json").read_text(encoding="utf-8"))
        snap(w, "plan")
        w.extract_mode.click()
        self.idle()
        self.assertEqual(len(w.archives), 1)
        for dialog in (Filters(w, w.opts), BookEditor(w, w.opts, w.book)):
            dialog.show()
            APP.processEvents()
            snap(dialog, type(dialog).__name__)
            dialog.reject()

    def test_same_title_and_retry_inner_from_result_page(self):
        w = self.w
        locked = self.encrypted().read_bytes()
        source = self.archive("资料.zip", {"加密.7z": locked, "同级.txt": b"side"})
        prior = self.root / "资料"
        prior.mkdir()
        (prior / "同级.txt").write_bytes(b"prior")
        w.add([source])
        self.idle()
        w.primary.click()
        wait(lambda: w.request.isVisible() or not w.worker)
        self.assertTrue(w.request.isVisible())
        w.skip()
        self.idle()
        self.assertTrue(w.inner.isVisible())
        self.assertEqual(w.reports[0].state, "需检查")
        self.assertEqual(w.reports[0].output.name, "资料 (2)")
        w.inner.click()
        wait(lambda: w.request.isVisible() or not w.worker)
        self.assertTrue(w.request.isVisible())
        w.input.setText("2468")
        w.submit()
        self.idle()
        self.assertEqual(w.reports[1].state, "成功")
        self.assertEqual(w.reports[1].output.parent, w.reports[0].output)
        self.assertEqual((w.reports[1].output / "测试.txt").read_bytes(), b"abc")
        self.assertEqual((w.reports[0].output / "同级.txt").read_bytes(), b"side")
        self.assertEqual((w.reports[0].output / "加密.7z").read_bytes(), locked)
        self.assertEqual((prior / "同级.txt").read_bytes(), b"prior")
        self.assertFalse(w.inner.isVisible())

    @unittest.skipUnless(os.name == "nt", "Windows DPAPI")
    def test_password_book(self):
        w = self.w
        d = BookEditor(w, w.opts, w.book)
        d.name.setText("本机记录")
        d.secret.setText("sample-123")
        d.favorite.setChecked(True)
        d.store_button.click()
        self.assertEqual(d.table.topLevelItemCount(), 1)
        d.table.setCurrentItem(d.table.topLevelItem(0))
        self.assertEqual(d.secret.text(), "sample-123")
        d.name.setText("修改后")
        d.store()
        self.assertEqual(Book(w.folder).records, [Record("修改后", "sample-123", True)])
        d.close()


if __name__ == "__main__":
    unittest.main()
