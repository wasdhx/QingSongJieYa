"""Temporary inputs only. Set JIEYA_7Z for the optional real-engine checks."""

import io
import os
import random
import shutil
import struct
import subprocess
import tempfile
import unittest
import zipfile
import zlib
from pathlib import Path

from jieya.scan import prepare, scan
from jieya.volumes import CHUNK, RAR, SEVEN

SEVEN_ZIP = os.environ.get("JIEYA_7Z") or shutil.which("7zz") or shutil.which("7z")
if SEVEN_ZIP:
    SEVEN_ZIP = os.path.abspath(SEVEN_ZIP)


def zip_data(size=1000):
    stream = io.BytesIO()
    with zipfile.ZipFile(stream, "w") as z:
        z.writestr("内层/照片.jpg", random.Random(73).randbytes(size))
        z.comment = b"not an end: PK\x05\x06"
    return stream.getvalue()


def rar_block(*data):
    body = bytes([len(data), *data])
    return struct.pack("<I", zlib.crc32(body)) + body


def rar4_block(kind, flags=0, extra=b""):
    block = struct.pack("<BHH", kind, flags, 7 + len(extra)) + extra
    return struct.pack("<H", zlib.crc32(block) & 65535) + block


def rar5(index=None):
    main = (1, 0, 0) if not index else (1, 0, 1) if index == 1 else (1, 0, 3, index - 1)
    return RAR + b"\x01\x00" + rar_block(*main) + rar_block(5, 0, 0)


def seven(data):
    fields = struct.pack("<QQI", len(data), 0, 0)
    return SEVEN + b"\0\4" + struct.pack("<I", zlib.crc32(fields)) + fields + data


def chunks(data, n=256):
    return [data[i : i + n] for i in range(0, len(data), n)]


class ScanTests(unittest.TestCase):
    def setUp(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        self.root = Path(tmp.name).resolve()
        self.work = self.root / "staging"

    def put(self, name, data):
        path = self.root / name
        path.parent.mkdir(parents=True, exist_ok=True)
        path.write_bytes(data)
        return path

    def test_literal_names(self):
        for name, expected in (
            ("样例·旅行.删掉我zip", "样例·旅行"),
            ("旅行.2026.ZiP", "旅行.2026"),
            (" 旅.行.S03E02 .zip", " 旅.行.S03E02 "),
            ("原名.zip.zip", "原名.zip"),
            ("解压结果.zip", "解压结果"),
            ("剧集.S03E02", "剧集.S03E02"),
            ("旅行.2026", "旅行.2026"),
            ("旅行.2026.zip.伪装", "旅行.2026"),
            ("剧集.S03.其他", "剧集.S03"),
            ("作品.mp4", "作品"),
            ("资料.tar.gz", "资料"),
        ):
            with self.subTest(name=name):
                path = self.put(name, zip_data())
                (item,) = scan([path])
                self.assertEqual((item.stem, item.source, item.kind), (expected, path, "zip"))
                self.assertEqual(prepare(item, self.work), path)
        self.assertFalse(self.work.exists())

    def test_batch_scope_containers_and_unknown_files(self):
        first = self.put("a/片段.jpg", zip_data())
        nested = self.put("a/b/资源.改后缀", rar5())
        self.put("a/.hidden/extra.zip", zip_data())
        doc = self.put("a/b/表格.xlsx", zip_data())
        plain = self.put("a/说明.txt", b"plain")
        self.put("a/正常.mp4", b"media")
        self.assertEqual([x.source for x in scan([first.parent], recursive=False)], [first])
        self.assertEqual({x.source for x in scan([first.parent, first, first])}, {first, nested})
        self.assertEqual(scan([doc])[0].kind, "zip")
        self.assertTrue(scan([plain])[0].error)
        self.assertTrue(scan([self.root / "missing.zip"])[0].error)

    def test_link_skipped(self):
        original = self.put("outside/file.zip", zip_data())
        link = self.root / "in/link.zip"
        link.parent.mkdir()
        try:
            link.symlink_to(original)
            (link.parent / "dir").symlink_to(original.parent, target_is_directory=True)
        except OSError as e:
            self.skipTest(str(e))
        self.assertEqual(scan([link.parent]), [])
        self.assertTrue(scan([link])[0].error)

    def test_selected_volume_and_duplicates(self):
        payload = seven(b"x" * 500)
        parts = [self.put(f"Show.Part02.7z.{i:03}删除", data) for i, data in enumerate(chunks(payload), 1)]
        self.put("别的包.zip", zip_data())
        (a,) = scan([parts[1], parts[0], parts[1]])
        self.assertEqual(
            (a.source, a.parts, a.stem, a.size), (parts[1], tuple(parts), "Show.Part02", len(payload))
        )
        first = prepare(a, self.work)
        self.assertEqual(first.name, "data.7z.001")
        self.assertEqual(b"".join(p.read_bytes() for p in sorted(self.work.iterdir())), payload)
        self.assertEqual(b"".join(p.read_bytes() for p in parts), payload)
        parts[1].unlink()
        self.assertIn("002", scan([parts[2]])[0].error)
        self.put("Show.Part02.7z.001再来", parts[0].read_bytes())
        self.assertIn("重复", scan([parts[2]])[0].error)

    def test_renamed_cross_folder_sets(self):
        for count, style in enumerate((".zip.{:03}中文x", ".zip{:02}", ".zip.{:02}", ".{:03}.奇怪")):
            with self.subTest(style=style):
                payload = zip_data()
                files = [
                    self.put(f"{count}/卷{i}/作品" + style.format(i), data)
                    for i, data in enumerate(chunks(payload), 1)
                ]
                root = self.root / str(count)
                (a,) = scan([root, files[1]])
                self.assertEqual((a.source, a.parts, a.parent), (files[1], tuple(files), root))
                first = prepare(a, self.work / str(count))
                self.assertEqual(first.name, "data.zip.001")
                self.assertEqual(b"".join(p.read_bytes() for p in sorted(first.parent.iterdir())), payload)
                self.assertNotEqual(scan([files[1]])[0].parts, tuple(files))
                self.assertFalse(any(len(x.parts) > 1 for x in scan([root], cross=False)))

    def test_independent_local_sets(self):
        for directory in ("a", "b"):
            for i, data in enumerate(chunks(zip_data()), 1):
                self.put(f"{directory}/作品.zip.{i:03}", data)
        tasks = scan([self.root])
        self.assertEqual([a.parent.name for a in tasks], ["a", "b"])
        for task in tasks:
            self.assertFalse(task.error)
            self.assertEqual({p.parent for p in task.parts}, {task.parent})

    def test_standalone_with_same_title_as_other_volumes(self):
        plain = self.put("甲/作品.zip", zip_data())
        parts = [self.put(f"乙/作品.zip.{i:02}", data) for i, data in enumerate(chunks(zip_data()), 1)]
        extra = self.put("丙/作品.001.jpg", zip_data())
        self.put("丙/作品.002.jpg", b"other")
        regular = self.put("独立/剧集.rar", rar5())
        rar_parts = [self.put(f"分卷/剧集.{name}", rar5(n)) for n, name in enumerate(("rar", "r00"), 1)]
        by_path = {a.source: a for a in scan([self.root])}
        self.assertEqual(set(by_path), {plain, parts[0], extra, regular, rar_parts[0]})
        self.assertEqual(by_path[parts[0]].parts, tuple(parts))
        self.assertEqual(by_path[parts[0]].style, "num")
        self.assertEqual(by_path[rar_parts[0]].parts, tuple(rar_parts))
        for p in (plain, extra, regular):
            self.assertEqual(by_path[p].parts, (p,))
        self.assertFalse(any(a.error for a in by_path.values()))

    def test_classic_and_part_volumes(self):
        for i, (title, suffixes, entry) in enumerate(
            (
                ("剧集.S03", (".part01.rar", ".part02.rar"), "data.part001.rar"),
                ("旅行.S02", (".rar", ".r00"), "data.rar"),
                ("作品.2026", (".zip", ".z01"), "data.zip"),
                ("作品.2026.另", (".zip", ".zip.01"), "data.zip"),
            )
        ):
            with self.subTest(title=title):
                files = [
                    self.put(title + suffix, rar5(j) if "r" in suffix else b"part")
                    for j, suffix in enumerate(suffixes, 1)
                ]
                (task,) = scan([files[-1]])
                self.assertFalse(task.error)
                self.assertEqual((task.source, task.parts, task.stem), (files[1], tuple(files), title))
                self.assertEqual(prepare(task, self.work / str(i)).name, entry)

    def test_unnumbered_order_by_folder_and_metadata(self):
        for i, body in enumerate((zip_data(), seven(b"x" * 1000))):
            parts = [
                self.put(f"{i}/卷{n}/旅行.2026.7z.假后缀{n}", data) for n, data in enumerate(chunks(body), 1)
            ]
            (task,) = scan([parts[1], self.root / str(i)])
            self.assertEqual((task.source, task.parts, task.stem), (parts[1], tuple(parts), "旅行.2026"))
            self.assertFalse(task.uncertain)
            prepare(task, self.work / str(i))
        rar_files = [
            self.put(f"rar/{folder}/资料.未知", rar5(n)) for n, folder in enumerate(("丙", "甲", "乙"), 1)
        ]
        self.assertEqual(scan([self.root / "rar"])[0].parts, tuple(rar_files))

    def test_uncertain_order_requires_unique_verification(self):
        payload = zip_data()
        for name, part in zip(("冬至", "白露", "小满", "春分", "立秋"), chunks(payload), strict=True):
            self.put(f"in/{name}/资源.未知", part)
        (item,) = scan([self.root / "in"])
        self.assertEqual(len(item.uncertain), 3)
        with self.assertRaisesRegex(OSError, "顺序"):
            prepare(item, self.work / "no-verify")
        with self.assertRaisesRegex(OSError, "多种"):
            prepare(item, self.work / "ambiguous", verify=lambda _: True)

        def verify(first):
            return b"".join(p.read_bytes() for p in sorted(first.parent.iterdir())) == payload

        self.assertTrue(verify(prepare(item, self.work / "success", verify=verify)))

    def test_embedded_order_integrity_and_boundaries(self):
        prefix = b"x" * (CHUNK - 3)
        rar4 = RAR + b"\0" + rar4_block(0x73, extra=b"\0" * 6) + rar4_block(0x7B)
        for i, (kind, payload, trailing) in enumerate(
            (
                ("zip", zip_data(), b""),
                ("7z", seven(b"good"), b"trailing"),
                ("rar", rar5(), b"trailing"),
                ("rar", rar4, b"trailing"),
            )
        ):
            with self.subTest(i=i):
                path = self.put(f"媒体{i}.mp4", prefix + payload + trailing)
                (item,) = scan([path])
                self.assertEqual((item.kind, item.offset, item.length), (kind, len(prefix), len(payload)))
                self.assertTrue(scan([path], embedded=False)[0].error)
                self.assertEqual(prepare(item, self.work / str(i)).read_bytes(), payload)
                self.assertEqual(path.read_bytes(), prefix + payload + trailing)
        self.put("bad/a.mp4", b"f" + RAR + bytes(42) + SEVEN + bytes(42) + b"PK\x03\x04")
        self.put("bad/b.mp4", b"media" + zip_data()[:-5])
        self.put("bad/c.mp4", b"media" + seven(b"a")[:-1])
        self.assertEqual(scan([self.root / "bad"]), [])

    def test_no_overwrite_and_changed_sources(self):
        path = self.put("a.mp4", b"abc" + zip_data())
        (item,) = scan([path])
        existing = self.put("staging/data.zip", b"old")
        with self.assertRaises(FileExistsError):
            prepare(item, self.work)
        self.assertEqual(existing.read_bytes(), b"old")
        path.write_bytes(b"new")
        with self.assertRaises(OSError):
            prepare(item, self.work / "second")

    def test_cancel(self):
        def stop():
            raise InterruptedError

        path = self.put("a.mp4", b"abc" + zip_data())
        with self.assertRaises(InterruptedError):
            scan([path], check=stop)
        with self.assertRaises(InterruptedError):
            prepare(scan([path])[0], self.work, stop)
        self.assertFalse(self.work.exists())

    @unittest.skipUnless(SEVEN_ZIP, "Set JIEYA_7Z to check against a real 7-Zip")
    def test_real_engine(self):
        def run(*args):
            return subprocess.run(
                [SEVEN_ZIP, *args],
                cwd=self.root,
                stdin=subprocess.DEVNULL,
                stdout=subprocess.PIPE,
                stderr=subprocess.STDOUT,
                timeout=20,
                check=True,
            )

        data = random.Random(44).randbytes(160 * 1024)
        self.put("input.dat", data)
        for kind in ("zip", "7z"):
            run("a", "-t" + kind, "-mx=0", "-v64k", "set." + kind, "input.dat")
            pieces = []
            for i in (1, 2, 3):
                blob = (self.root / f"set.{kind}.{i:03}").read_bytes()
                pieces.append(self.put(f"{kind}/{i}/中文.{kind}.{i:03}伪装", blob))
            (item,) = scan([self.root / kind, pieces[1]])
            entry = prepare(item, self.work / kind)
            self.assertEqual(run("x", "-so", str(entry)).stdout, data)
            self.assertEqual(item.source, pieces[1])
        if shutil.which("zip") and os.name != "nt":
            subprocess.run(
                ["zip", "-q", "-0", "-s", "64k", "real.zip", "input.dat"],
                cwd=self.root,
                check=True,
                timeout=20,
            )
            (item,) = scan([self.root / "real.z02"])
            entry = prepare(item, self.work / "real")
            self.assertEqual(run("x", "-so", str(entry)).stdout, data)


if __name__ == "__main__":
    unittest.main()
