"""Set JIEYA_7Z to the Windows 7z.exe or macOS 7zz executable."""

from __future__ import annotations

import bz2
import os
import random
import shutil
import stat
import subprocess
import sys
import tempfile
import time
import unittest
import zipfile
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
from unittest.mock import patch

from jieya import runner
from jieya.engine import Cancelled, Control, Engine, Entry, Failure, NeedPassword
from jieya.scan import prepare, scan

SEVEN = os.environ.get("JIEYA_7Z") or shutil.which("7zz") or shutil.which("7z")


class EngineTests(unittest.TestCase):
    def setUp(self):
        self.tmp = tempfile.TemporaryDirectory(prefix="jieya-engine-")
        self.addCleanup(self.tmp.cleanup)
        self.root = Path(self.tmp.name)
        self.dest = self.root / "解压 位置"
        self.dest.mkdir()
        self.control = Control()
        self.progress = []
        self.engine = Engine(Path(SEVEN or "unused"), self.control, self.progress.append)

    def zip(self, names):
        path = self.root / "新文件.zip"
        with zipfile.ZipFile(path, "w") as z:
            z.comment = "密码=示例\n----------\nPath = 假文件\nSize = 1".encode()
            for name in names:
                z.writestr(name, b"" if isinstance(name, str) and name.endswith("/") else b"abc")
        return path

    def add(self, *args):
        subprocess.run(
            [str(self.engine.executable), "a", *args],
            cwd=self.root,
            timeout=30,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.DEVNULL,
            check=True,
            creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
        )

    def test_preflight_forbidden_names(self):
        for name in (
            "dir/../abc",
            "x/./abc",
            "/abs",
            "a:b",
            r"c:\x",
            "//UNC/share",
            "aux.txt",
            "con .mp4",
            "lPt²",
            "COM8",
            "CONIN$",
            "x./y",
            "no ",
            "A/B?",
            "a//b",
            "file:stream",
            "x\nx",
            "a" * 256,
        ):
            with self.subTest(name=name), self.assertRaises(Failure):
                self.engine.extract(self.root / "unused", self.dest, [Entry(name, 1)])
        self.assertFalse(list(self.dest.iterdir()))

    def test_cancel_wakes_pause(self):
        self.control.pause()
        with ThreadPoolExecutor(max_workers=1) as pool:
            task = pool.submit(self.control.check)
            self.control.cancel()
            with self.assertRaises(Cancelled):
                task.result(timeout=3)
        self.assertFalse(self.control.paused)
        self.assertTrue(self.control.cancelled)

    def test_live_child_pause_resume_and_cancel(self):
        # The marker is written by a real child with the same process and
        # pipe lifecycle as 7-Zip, without a large or timing-sensitive fixture.
        script = (
            "import time\n"
            "with open('marker', 'wb', buffering=0) as f:\n"
            " for i in range(600):\n"
            "  f.write(b'x'); time.sleep(.02)\n"
        )
        marker = self.dest / "marker"

        def wait_until(condition):
            until = time.monotonic() + 5
            while not condition():
                if time.monotonic() >= until:
                    self.fail("child state did not change")
                time.sleep(0.02)

        with ThreadPoolExecutor(max_workers=1) as pool:
            task = pool.submit(
                runner.run,
                Path(sys.executable),
                self.control,
                ["-c", script],
                self.root / "unused",
                dest=self.dest,
            )
            try:
                wait_until(lambda: marker.exists() and marker.stat().st_size > 1)
                self.control.pause()
                time.sleep(0.32)
                size = marker.stat().st_size
                time.sleep(0.18)
                self.assertEqual(marker.stat().st_size, size)
                self.control.resume()
                wait_until(lambda: marker.stat().st_size > size)
                self.control.pause()
                time.sleep(0.2)
            finally:
                self.control.cancel()
            with self.assertRaises(Cancelled):
                task.result(timeout=4)
        marker.unlink()

    @unittest.skipUnless(SEVEN, "set JIEYA_7Z")
    def test_select_with_comment_and_literal_names(self):
        names = [
            "甲/报告 [1].txt",
            "甲/报告 [2].txt",
            "乙/报告 [1].txt",
            "@注.txt",
            "-参数.txt",
            "空目录/",
            "两  端.txt",
            "目录/",
        ]
        path = self.zip(names)
        entries = self.engine.list(path)
        self.assertEqual({e.path for e in entries}, {n.rstrip("/") for n in names})
        selected = {"甲/报告 [1].txt", "@注.txt", "-参数.txt", "空目录", "两  端.txt"}
        self.engine.extract(path, self.dest, entries, selected=selected)
        files = {p.relative_to(self.dest).as_posix() for p in self.dest.rglob("*")}
        self.assertEqual(files, selected | {"甲"})
        self.assertEqual(self.progress[-1], 100)
        self.assertEqual(self.progress, sorted(self.progress))
        with self.assertRaisesRegex(Failure, "必须为空"):
            self.engine.extract(path, self.dest, entries)

    @unittest.skipUnless(SEVEN, "set JIEYA_7Z")
    def test_unsafe_list_rejected_before_extract(self):
        link = zipfile.ZipInfo("example-link")
        link.create_system = 3
        link.external_attr = (stat.S_IFLNK | 0o777) << 16
        for names in (
            ["../escape"],
            ["x", "x/inside"],
            ["a.txt", "A.txt"],
            ["x/1", "X/2"],
            ["x.txt:ads"],
            ["NUL.txt"],
            [link],
        ):
            with self.subTest(names=names), self.assertRaises(Failure):
                self.engine.list(self.zip(names))
        self.assertFalse(list(self.dest.iterdir()))

    @unittest.skipUnless(SEVEN, "set JIEYA_7Z")
    def test_correct_path_and_size_required(self):
        path = self.zip(["right.txt"])
        with self.assertRaisesRegex(Failure, "路径、数量或大小"):
            self.engine.extract(path, self.dest, [Entry("wrong.txt", 3)])
        self.assertNotIn(100, self.progress)
        with self.assertRaisesRegex(Failure, "所选路径"):
            self.engine.extract(path, self.dest, [Entry("right.txt", 3)], selected={"missing"})

    @unittest.skipUnless(SEVEN, "set JIEYA_7Z")
    def test_disk_margin_source_kept(self):
        path = self.zip(["a.txt"])
        original = path.read_bytes()
        entries = self.engine.list(path)
        with patch("jieya.runner.shutil.disk_usage") as disk:
            disk.return_value.free = 64 * 1024**2 + 2
            with self.assertRaisesRegex(Failure, "空间不足"):
                self.engine.extract(path, self.dest, entries)
        self.assertFalse(list(self.dest.iterdir()))
        self.assertEqual(path.read_bytes(), original)

    def test_watcher_aborts_when_space_drops(self):
        with patch("jieya.runner.shutil.disk_usage") as disk:
            disk.return_value.free = 63 * 1024**2
            with self.assertRaisesRegex(Failure, "空间不足"):
                runner.run(
                    Path(sys.executable),
                    self.control,
                    ["-c", "import time; time.sleep(3)"],
                    self.root / "unused",
                    dest=self.dest,
                )

    @unittest.skipUnless(SEVEN, "set JIEYA_7Z")
    def test_listing_limit(self):
        with patch("jieya.runner._LIST_LIMIT", 64), self.assertRaisesRegex(Failure, "清单超过"):
            self.engine.list(self.zip(["a.txt"]))

    @unittest.skipUnless(SEVEN, "set JIEYA_7Z")
    def test_encrypted_header_and_utf8_secret(self):
        path = self.root / "加密.7z"
        (self.root / "测试.txt").write_bytes(b"secret payload")
        password = "示例 2468!"
        self.add("-mhe=on", "-p" + password, path.name, "测试.txt")
        with self.assertRaises(NeedPassword):
            self.engine.list(path)
        with self.assertRaises(NeedPassword):
            self.engine.list(path, "not-correct")
        with patch("jieya.runner.subprocess.Popen", wraps=subprocess.Popen) as popen:
            entries = self.engine.list(path, password)
            self.assertTrue(entries[0].encrypted)
            self.engine.extract(path, self.dest, entries, password)
            self.assertNotIn(password, repr(popen.call_args_list))
        self.assertEqual((self.dest / "测试.txt").read_bytes(), b"secret payload")

    @unittest.skipUnless(SEVEN, "set JIEYA_7Z")
    def test_encrypted_zip_visible_list(self):
        path = self.root / "公开清单.zip"
        (self.root / "测试.txt").write_bytes(b"secret payload")
        self.add("-mem=AES256", "-psecret", path.name, "测试.txt")
        entries = self.engine.list(path)
        self.assertTrue(entries[0].encrypted)
        for password in (None, "not-correct"):
            with tempfile.TemporaryDirectory(dir=self.root) as folder, self.assertRaises(NeedPassword):
                self.engine.extract(path, Path(folder), entries, password)
        self.engine.extract(path, self.dest, entries, "secret")
        self.assertEqual((self.dest / "测试.txt").read_bytes(), b"secret payload")

    @unittest.skipUnless(SEVEN, "set JIEYA_7Z")
    def test_different_folders_and_volume_count(self):
        payload = random.Random(7).randbytes(150 * 1024)
        (self.root / "payload.bin").write_bytes(payload)
        self.add("-v64k", "-mx=0", "剧集.S03.7z", "payload.bin")
        for number in range(1, 4):
            folder = self.root / "原件" / f"文件夹 {number}"
            folder.mkdir(parents=True)
            first = self.root / f"剧集.S03.7z.{number:03d}"
            first.rename(folder / (first.name + "删掉我"))
        (group,) = scan([self.root / "原件"])
        self.assertEqual(len(group.parts), 3)
        stage = self.root / "暂存"
        stage.mkdir()
        path = prepare(group, stage)
        with self.assertRaisesRegex(Failure, "分卷数量"):
            self.engine.list(path, volumes=2)
        self.assertTrue(self.engine.verify(path))
        entries = self.engine.list(path, volumes=3)
        self.engine.extract(path, self.dest, entries)
        self.assertEqual((self.dest / "payload.bin").read_bytes(), payload)
        group.validate()

    @unittest.skipUnless(SEVEN, "set JIEYA_7Z")
    def test_stream_without_declared_size(self):
        path = self.root / "样例.txt.bz2"
        path.write_bytes(bz2.compress(b"stream"))
        entries = self.engine.list(path)
        self.assertEqual(entries, [Entry("样例.txt", 6)])
        self.engine.extract(path, self.dest, entries)
        self.assertEqual((self.dest / "样例.txt").read_bytes(), b"stream")


if __name__ == "__main__":
    unittest.main()
