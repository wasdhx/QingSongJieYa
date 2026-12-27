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

from jieya.preferences import Options
from jieya.scan import scan
from jieya.workflow import Batch, Job

SEVEN_ZIP = os.environ.get("JIEYA_7Z") or shutil.which("7zz") or shutil.which("7z")
if SEVEN_ZIP:
    SEVEN_ZIP = os.path.abspath(SEVEN_ZIP)


def rar_block(*data):
    body = bytes([len(data), *data])
    return struct.pack("<I", zlib.crc32(body)) + body


def rar5_stored(name, content):
    def vint(n):
        return bytes([n]) if n < 128 else bytes([128 | (n & 127)]) + vint(n >> 7)

    size = vint(len(content))
    label = name.encode("utf8")
    body = bytes([2, 2]) + size + bytes([4]) + size + bytes([32])
    body += struct.pack("<I", zlib.crc32(content)) + bytes([0, 0, len(label)]) + label
    return (
        b"Rar!\x1a\x07" + b"\x01\x00" + rar_block(1, 0, 0) + rar_block(*body) + content + rar_block(5, 0, 0)
    )


class ChainTests(unittest.TestCase):
    @unittest.skipUnless(SEVEN_ZIP, "Set JIEYA_7Z to check against a real 7-Zip")
    def test_five_encrypted_volumes_with_video_rar_renamed_zip(self):
        tmp = tempfile.TemporaryDirectory()
        self.addCleanup(tmp.cleanup)
        root = Path(tmp.name).resolve()

        zipped = io.BytesIO()
        with zipfile.ZipFile(zipped, "w") as z:
            z.writestr("第一套/01.txt", b"one")
            z.writestr("第二套/01.txt", b"two")
        # Synthetic ISO media prefix. The actual payload starts after 272 KiB.
        video = b"\0\0\0\x10ftypisom\0\0\0\0" + random.Random(1).randbytes(272 * 1024)
        video += rar5_stored("内包.假后缀", zipped.getvalue())
        movie = root / "视频套压缩包.mp4"
        movie.write_bytes(video)
        subprocess.run(
            [SEVEN_ZIP, "a", "-t7z", "-mx=0", "-mhe=on", "-p2468", "-v64k", "test.7z", movie.name],
            cwd=root,
            stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE,
            stderr=subprocess.STDOUT,
            timeout=20,
            check=True,
        )
        originals = {}
        for i in range(1, 6):
            data = (root / f"test.7z.{i:03}").read_bytes()
            p = root / f"压缩 资源/卷 {i}/第 1 季.7z.{i:03}杂字{i}"
            p.parent.mkdir(parents=True)
            p.write_bytes(data)
            originals[p] = data
        folder = root / "压缩 资源"
        (item,) = scan([folder])
        self.assertEqual(item.parts, tuple(originals))
        (report,) = Batch(Path(SEVEN_ZIP), Options(), batch_password="2468").run([Job(item)])
        self.assertEqual(report.state, "成功", report.message)
        self.assertEqual(report.output.name, "第 1 季")
        self.assertEqual((report.output / movie.name).read_bytes(), video)
        self.assertEqual(sum(p.is_file() for p in report.output.rglob("*")), 3)
        files = sorted(p for p in report.output.rglob("01.txt"))
        self.assertEqual(
            [(p.parent.name, p.read_bytes()) for p in files], [("第一套", b"one"), ("第二套", b"two")]
        )
        self.assertEqual({p: p.read_bytes() for p in originals}, originals)


if __name__ == "__main__":
    unittest.main()
