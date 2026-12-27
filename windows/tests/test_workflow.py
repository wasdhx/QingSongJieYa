"""Run the real batch workflow exclusively on short-lived, synthetic archives."""

import hashlib
import io
import os
import shutil
import struct
import subprocess
import tempfile
import unittest
import zipfile
from dataclasses import replace
from pathlib import Path

from jieya.engine import Control
from jieya.passwords import Book
from jieya.preferences import Options
from jieya.scan import scan
from jieya.workflow import Batch, Job, plan_files

SEVEN = os.environ.get("JIEYA_7Z") or shutil.which("7zz") or shutil.which("7z")


def zipped(entries):
    data = io.BytesIO()
    with zipfile.ZipFile(data, "w") as archive:
        for name, payload in entries.items():
            archive.writestr(name, payload)
    return data.getvalue()


def snapshot(folder):
    files = {}
    for path in folder.rglob("*"):
        if path.is_file():
            info = path.stat()
            files[path.relative_to(folder)] = (
                info.st_dev,
                info.st_ino,
                info.st_mtime_ns,
                hashlib.sha256(path.read_bytes()).digest(),
            )
    return files


def contents(folder):
    return {p.relative_to(folder).as_posix(): p.read_bytes() for p in folder.rglob("*") if p.is_file()}


@unittest.skipUnless(SEVEN, "set JIEYA_7Z")
class WorkflowTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory(prefix="jieya-workflow-")
        self.addCleanup(temp.cleanup)
        self.root = Path(temp.name)
        self.src = self.root / "原件"
        self.out = self.root / "单独输出"
        self.src.mkdir()
        self.out.mkdir()
        self.originals = {}
        self.engine = Path(SEVEN).absolute()

    def tearDown(self):
        self.assertEqual(snapshot(self.src), self.originals, "原件或同目录文件发生变化")
        self.assertEqual(list(self.root.rglob(".jieya-*")), [], "残留未交付的临时文件")

    def put(self, name, payload):
        path = self.src / name
        path.parent.mkdir(parents=True, exist_ok=True)
        with path.open("xb") as output:
            output.write(payload)
        self.originals = snapshot(self.src)
        return path

    def job(self, name, payload):
        path = self.put(name, payload)
        (archive,) = scan([path])
        self.assertFalse(archive.error)
        return Job(archive)

    def batch(self, options=None, **kwargs):
        kwargs.setdefault("output", self.out)
        return Batch(self.engine, options or Options(), **kwargs)

    def locked(self, kind="7z", secret="2468"):
        with tempfile.TemporaryDirectory(dir=self.root) as work:
            folder = Path(work)
            (folder / "正文.txt").write_bytes(b"private")
            name = "sample." + kind
            encryption = "-mhe=on" if kind == "7z" else "-mem=AES256"
            subprocess.run(
                [self.engine, "a", "-p" + secret, encryption, name, "正文.txt"],
                cwd=folder,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL,
                timeout=30,
                check=True,
                creationflags=getattr(subprocess, "CREATE_NO_WINDOW", 0),
            )
            return (folder / name).read_bytes()

    def test_two_same_stems_existing_folder_and_file(self):
        base = "旅行.S03"
        (self.out / base).mkdir()
        (self.out / base / "原本就有.txt").write_bytes(b"keep folder")
        (self.out / f"{base} (2)").write_bytes(b"keep file")
        sentinel = snapshot(self.out)
        jobs = [
            self.job(f"{group}/{base}.{suffix}", zipped({"解压结果.E02.MKV": payload}))
            for group, suffix, payload in [("甲", "删掉我zip", b"A"), ("乙", "zip", b"B")]
        ]
        results = self.batch().run(jobs)
        self.assertEqual([r.state for r in results], ["成功", "成功"])
        self.assertEqual([r.output.name for r in results], [base + " (3)", base + " (4)"])
        self.assertEqual(
            [contents(r.output) for r in results], [{"解压结果.E02.MKV": b"A"}, {"解压结果.E02.MKV": b"B"}]
        )
        after = snapshot(self.out)
        self.assertEqual({p: after[p] for p in sentinel}, sentinel)

    def test_rename_only_output_directory(self):
        job = self.job(".隐藏名称.zip", zipped({"解压结果.txt": b"do not rename"}))
        answers = iter(["NUL.txt", "不合法?", "改名.第 2 集"])

        def rename(kind, name, text, level):
            self.assertEqual((kind, name), ("name", ".隐藏名称.zip"))
            return next(answers), False

        (result,) = self.batch(ask=rename).run([job])
        self.assertEqual(result.state, "成功", result.message)
        self.assertEqual(result.output.name, "改名.第 2 集")
        self.assertEqual(contents(result.output), {"解压结果.txt": b"do not rename"})

    def test_same_named_split_sets_not_mixed(self):
        for group, marker in [("A", b"A"), ("B", b"B")]:
            raw = zipped({"内容.bin": marker * 90000})
            for number, chunk in enumerate((raw[:65536], raw[65536:]), 1):
                self.put(f"{group}/同名.zip.{number:03}", chunk)
        jobs = [Job(archive) for archive in scan([self.src])]
        self.assertEqual(len(jobs), 2)
        reports = self.batch().run(jobs)
        self.assertEqual({r.state for r in reports}, {"成功"})
        self.assertEqual({r.output.name for r in reports}, {"同名", "同名 (2)"})
        for report in reports:
            group = report.job.archive.source.parent.name
            self.assertEqual({p.parent.name for p in report.job.archive.parts}, {group})
            self.assertEqual(contents(report.output), {"内容.bin": group.encode() * 90000})

    def test_nested_merge_keeps_user_names_and_extensions(self):
        deepest = zipped({"图集/01.jpg": b"image", "内层记录.txt": b"three"})
        inner = zipped({"说明.txt": b"two", "内包.伪装": deepest})
        job = self.job(
            "原名.去掉我zip",
            zipped(
                {
                    "说明.txt": b"one",
                    "说明 (2).txt": b"reserved",
                    "第二层.其他": inner,
                }
            ),
        )
        (result,) = self.batch().run([job])
        self.assertEqual(result.state, "成功", result.message)
        self.assertEqual(result.output.name, "原名")
        self.assertEqual(
            contents(result.output),
            {
                "图集/01.jpg": b"image",
                "内层记录.txt": b"three",
                "说明.txt": b"one",
                "说明 (2).txt": b"reserved",
                "说明 (3).txt": b"two",
            },
        )

    def test_preview_and_exact_selection_bypass_nested_filter_and_tidy(self):
        inner = zipped({"不提前解开.txt": b"inner"})
        job = self.job(
            "选择.zip",
            zipped(
                {
                    "甲/分类/内包.zip": inner,
                    "甲/分类/说明.txt": b"keep",
                    "甲/分类/空目录/": b"",
                    "甲/分类/不选.jpg": b"omit",
                }
            ),
        )
        batch = self.batch(Options(filtering=True, combine=True))
        entries = batch.preview(job)
        self.assertEqual(len(entries), 4)
        self.assertFalse(list(self.out.iterdir()))
        keep = frozenset(e.path for e in entries if not e.path.endswith(".jpg"))
        (result,) = batch.run([replace(job, selected=keep)])
        self.assertEqual(result.state, "成功", result.message)
        self.assertTrue((result.output / "甲/分类/空目录").is_dir())
        self.assertEqual(contents(result.output), {"甲/分类/内包.zip": inner, "甲/分类/说明.txt": b"keep"})

    def test_no_media_match_then_retry_only_failed_at_different_location(self):
        image = self.job("相片.zip", zipped({"相片.JPG": b"photo"}))
        text = self.job("资料.zip", zipped({"材料.txt": b"notes"}))
        success, failed = self.batch(Options(filtering=True)).run([image, text])
        self.assertEqual((success.state, failed.state), ("成功", "未完成"))
        self.assertIn("筛选", failed.message)
        self.assertEqual(list(self.out.iterdir()), [success.output])
        prior = snapshot(self.out)
        alternate = self.root / "另存"
        alternate.mkdir()
        (retry,) = self.batch(output=alternate).run([failed.job])
        self.assertEqual(retry.output, alternate / "资料")
        self.assertEqual(contents(retry.output), {"材料.txt": b"notes"})
        self.assertEqual(snapshot(self.out), prior)

    def test_aggregate_filter_reserves_original_suffixed_names(self):
        png = b"\x89PNG\r\n\x1a\n"
        job = self.job(
            "图片.zip",
            zipped(
                {
                    "a/海边.png": b"first",
                    "b/海边.png": b"second",
                    "c/海边 (2).png": b"reserved",
                    "d/无后缀": png,
                    "e/字幕.SRT": b"text",
                    "f/视频.jpg": b"\0\0\0\x10ftypisom",
                    "g/杂项.txt": b"skip",
                }
            ),
        )
        opts = Options(filtering=True, combine=True, recognize=True, videos=False, other=".srt")
        (result,) = self.batch(opts).run([job])
        self.assertEqual(result.state, "成功", result.message)
        self.assertEqual(
            contents(result.output),
            {
                "海边.png": b"first",
                "海边 (2).png": b"reserved",
                "海边 (3).png": b"second",
                "无后缀": png,
                "字幕.SRT": b"text",
            },
        )

    def test_password_retry_then_reuse_only_in_current_batch(self):
        payload = self.locked()
        jobs = [self.job(name, payload) for name in ["第一份.7z", "另一份.7z"]]
        prompts = []
        answers = iter(["wrong", "2468"])

        def ask(kind, name, text, level):
            prompts.append((kind, name, text, level))
            return next(answers), False

        book = Book(self.root / "测试密码本")
        batch = self.batch(batch_password="outdated", ask=ask, book=book)
        results = batch.run(jobs)
        self.assertEqual([r.state for r in results], ["成功", "成功"])
        self.assertEqual(
            prompts,
            [
                ("password", "第一份.7z", "已有密码不适用，请输入其他密码", 1),
                ("password", "第一份.7z", "密码错误，请重新输入", 1),
            ],
        )
        self.assertEqual((batch.password, batch.recent), ("", ""))
        self.assertFalse(book.file.exists())
        self.assertEqual([contents(r.output) for r in results], [{"正文.txt": b"private"}] * 2)

    def test_encrypted_preview_does_not_save_or_reuse_secret(self):
        job = self.job("预览.7z", self.locked())
        book = Book(self.root / "预览密码本")
        prompts = []

        def answer(kind, name, text, level):
            prompts.append(kind)
            if kind == "preview":
                return "2468", True

        batch = self.batch(ask=answer, book=book)
        self.assertEqual([e.path for e in batch.preview(job)], ["正文.txt"])
        self.assertEqual((book.records, batch.recent), ([], ""))
        self.assertFalse(book.file.exists())
        (skipped,) = batch.run([job])
        self.assertEqual(prompts, ["preview", "password"])
        self.assertEqual(skipped.state, "未完成")
        self.assertFalse(list(self.out.iterdir()))

    def test_independent_password_hints_and_no_automatic_persistence(self):
        payload = self.locked()
        first = self.job("标注/归档【解压密码=2468】.7z", payload)
        second = self.job("说明/笔记.7z", payload)
        self.put("说明/password.txt", b"unrelated")
        self.put("说明/笔记.密码.txt", "提示\n解压密码为：2468\n".encode("gb18030"))
        outer = self.job("多层.zip", zipped({"内层.7z": payload, "解压密码.txt": b"2468"}))
        book = Book(self.root / "提示测试")
        results = self.batch(book=book).run([first, second, outer])
        for result in results:
            self.assertEqual(result.state, "成功", result.message)
            self.assertEqual((result.output / "正文.txt").read_bytes(), b"private")
        self.assertFalse(book.file.exists())

    def test_zip_comment_hint_not_part_of_inventory(self):
        raw = self.locked("zip")
        self.assertEqual(raw[-2:], b"\0\0")
        comment = "解压密码：2468\n----------\nPath = ../伪造\nSize = 666".encode()
        job = self.job("注释.zip", raw[:-2] + struct.pack("<H", len(comment)) + comment)
        (no_hint,) = self.batch(Options(comments=False)).run([job])
        self.assertEqual(no_hint.state, "未完成")
        self.assertFalse(list(self.out.iterdir()))
        (result,) = self.batch().run([job])
        self.assertEqual(result.state, "成功", result.message)
        self.assertEqual(contents(result.output), {"正文.txt": b"private"})

    def test_failed_third_layer_resume_keeps_sibling_and_original(self):
        secret = self.locked()
        middle = zipped({"分类/第三层.7z": secret, "同级.txt": b"sibling"})
        job = self.job("剧集.S03.zip", zipped({"第二层.zip": middle, "封面.jpg": b"image"}))
        (partial,) = self.batch(Options(filtering=True)).run([job])
        self.assertEqual(partial.state, "需检查", partial.message)
        self.assertEqual(
            contents(partial.output),
            {
                "分类/第三层.7z": secret,
                "同级.txt": b"sibling",
                "封面.jpg": b"image",
            },
        )
        (child,) = partial.inner
        self.assertEqual(child.archive.source, partial.output / "分类/第三层.7z")
        unchanged = snapshot(partial.output)
        (result,) = self.batch(output=None, batch_password="2468").run([child])
        self.assertEqual(result.state, "成功", result.message)
        self.assertEqual(result.output, partial.output / "分类/剧集.S03")
        self.assertEqual(contents(result.output), {"正文.txt": b"private"})
        after = snapshot(partial.output)
        self.assertEqual({p: after[p] for p in unchanged}, unchanged)

    def test_replaced_inner_file_cannot_be_resumed(self):
        job = self.job("原名.zip", zipped({"未完成.7z": self.locked()}))
        (partial,) = self.batch().run([job])
        (child,) = partial.inner
        source = child.archive.source
        # Preserve the old bytes, size and timestamp but replace the file identity.
        source.rename(self.root / "before.7z")
        shutil.copy2(self.root / "before.7z", source)
        before = snapshot(partial.output)
        (retry,) = self.batch(output=None, batch_password="2468").run([child])
        self.assertEqual(retry.state, "未完成")
        self.assertIn("变动", retry.message)
        self.assertEqual(snapshot(partial.output), before)

    def test_inner_split_volumes_missing_piece_then_resume(self):
        payload = self.locked()
        size = (len(payload) + 2) // 3
        pieces = {f"卷{i + 1}/内包.7z.{i + 1:03d}": payload[i * size : (i + 1) * size] for i in range(3)}
        job = self.job("外层.zip", zipped({"分类/中层.zip": zipped(pieces), "已完成.txt": b"keep"}))
        (partial,) = self.batch().run([job])
        self.assertEqual(partial.state, "需检查", partial.message)
        (child,) = partial.inner
        self.assertEqual(len(child.archive.parts), 3)
        self.assertTrue(all(p.is_relative_to(partial.output) for p in child.archive.parts))
        before = snapshot(partial.output)
        second = child.archive.parts[1]
        saved = second.rename(self.root / "临时移开的第二卷")
        (missing,) = self.batch(output=None, batch_password="2468").run([child])
        self.assertEqual(missing.state, "未完成")
        saved.rename(second)
        self.assertEqual(snapshot(partial.output), before)
        (resumed,) = self.batch(output=None, batch_password="2468").run([child])
        self.assertEqual(resumed.state, "成功", resumed.message)
        self.assertEqual(contents(resumed.output), {"正文.txt": b"private"})
        after = snapshot(partial.output)
        self.assertEqual({p: after[p] for p in before}, before)

    def test_source_changes_before_publish(self):
        job = self.job("变更.zip", zipped({"原件.txt": b"original"}))

        def change(name, level, phase, size, percent):
            if phase == "整理与交付":
                job.archive.source.rename(self.src / "保留旧文件.zip")
                self.put("变更.zip", zipped({"另一个.txt": b"changed"}))

        (result,) = self.batch(status=change).run([job])
        self.assertEqual(result.state, "未完成")
        self.assertIn("变动", result.message)
        self.assertFalse(list(self.out.iterdir()))

    def test_unsafe_path_does_not_block_other_jobs(self):
        unsafe = self.job("拒绝.zip", zipped({"../越界.txt": b"escape"}))
        good = self.job("安全.zip", zipped({"正常.txt": b"ok"}))
        rejected, ok = self.batch().run([unsafe, good])
        self.assertEqual((rejected.state, ok.state), ("未完成", "成功"))
        self.assertFalse(list(self.root.rglob("越界.txt")))
        self.assertEqual(contents(self.out), {"安全/正常.txt": b"ok"})

    def test_cancel_mid_batch_keeps_completed_only(self):
        jobs = [
            self.job(name + ".zip", zipped({name + ".txt": name.encode()}))
            for name in ("one", "two", "three")
        ]
        control = Control()

        def stop(name, level, phase, size, percent):
            if name == "two.zip" and percent is not None:
                control.cancel()

        results = self.batch(control=control, status=stop).run(jobs)
        self.assertEqual([r.state for r in results], ["成功", "已取消", "已取消"])
        self.assertEqual(contents(self.out), {"one/one.txt": b"one"})

    def test_cancel_during_input_cleans_staging(self):
        job = self.job("密码.7z", self.locked())
        control = Control()

        def cancel(*args):
            control.cancel()

        (result,) = self.batch(control=control, ask=cancel).run([job])
        self.assertEqual(result.state, "已取消")
        self.assertFalse(list(self.out.iterdir()))

    def test_preparation_deduplicates_inputs_without_creating_archives(self):
        one = self.put("甲/原文件.txt", b"a")
        self.put("甲/子目录/其他.txt", b"bc")
        self.assertEqual(plan_files([one, self.src / "甲"], True, lambda: None), (2, 2, 3, 0))
        self.assertEqual(plan_files([one, self.src / "甲"], False, lambda: None), (1, 1, 1, 1))
        self.assertFalse(list(self.out.iterdir()))


if __name__ == "__main__":
    unittest.main()
