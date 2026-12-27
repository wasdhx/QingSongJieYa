"""Create disposable Mac extraction fixtures using only synthetic input.

Run python3 tests/fixtures.py /path/to/a/NEW/directory after fetching 7zz.
Needs ffmpeg (libx264), Info-ZIP zip and Python 3.9+. No existing tree is reused.
"""
import argparse
from datetime import datetime
import io
import os
from pathlib import Path
import random
import shutil
import stat
import struct
import subprocess
import tempfile
import tarfile
import zipfile
import zlib

SEVEN = Path(__file__).resolve().parents[1] / "vendor/bin/7zz"


def varint(n):
    return bytes([n]) if n < 128 else bytes([128 | (n & 127)]) + varint(n >> 7)


def numbers(*ns):
    return b"".join(varint(n) for n in ns)


def crc(data):
    return struct.pack("<I", zlib.crc32(data))


def block(body):
    header = varint(len(body)) + body
    return crc(header) + header


def rar5_archive(entries, mtime=None):
    """Uncompressed RAR5 files, optionally recording a Unix time in seconds."""
    archive = b"Rar!\x1a\x07\x01\x00" + block(numbers(1, 0, 0))
    stamp = b"" if mtime is None else struct.pack("<I", int(mtime))
    for name, data in entries:
        name = name.encode("utf-8")
        file_header = numbers(2, 2, len(data), 6 if stamp else 4, len(data), 32) + stamp + crc(data)
        file_header += numbers(0, 0, len(name)) + name
        archive += block(file_header) + data
    return archive + block(numbers(5, 0, 0))


def rar5_stored(name, data):
    return rar5_archive([(name, data)])


def zip_bytes(entries):
    stream = io.BytesIO()
    with zipfile.ZipFile(stream, "w", compression=zipfile.ZIP_DEFLATED) as archive:
        for name, content in entries:
            archive.writestr(name, content)
    return stream.getvalue()


def run(*args, cwd):
    subprocess.run(args, cwd=cwd, check=True, stdin=subprocess.DEVNULL,
                   stdout=subprocess.DEVNULL, timeout=45)


def create(root):
    if not SEVEN.is_file() or not all(shutil.which(cmd) for cmd in ("ffmpeg", "zip")):
        raise SystemExit("需要 vendor/bin/7zz、ffmpeg 和 zip。")
    root.mkdir(mode=0o700, exist_ok=False)

    def put(relative, data):
        dest = root / relative
        dest.parent.mkdir(parents=True, exist_ok=True)
        with dest.open("xb") as output:
            output.write(data)

    # Identical file names across distinct categories must remain distinct.
    nested = zip_bytes([("资源分享/解压后/第一套/01.txt", b"first\n"),
                        ("资源分享/解压后/第二套/01.txt", b"second\n")])
    put("nested/分类.zip", nested)
    photo = zip_bytes([("照片.jpg", b"inside")])
    put("naming/collision.zip", photo)
    put("naming/long.zip", zip_bytes([("a" * 251 + ".jpg", b"long name")]))
    for fixture, child in [("nested", "第一季.S01.zip"), ("unsafe", "危险.app.zip")]:
        put(f"naming/{fixture}.zip", zip_bytes([(child, photo), ("解压结果.txt", b"note")]))
    # A disguised TAR containing two ZIPs. One includes a third archive.
    layers = io.BytesIO()
    middle = zip_bytes([("中层说明.txt", b"two"), ("另一个名字.zip", photo)])
    with tarfile.open(mode="w", fileobj=layers, format=tarfile.PAX_FORMAT) as archive:
        for file_name, payload in [("A.删掉我zip", middle), ("B.zip", photo), ("外层说明.txt", b"one")]:
            entry = tarfile.TarInfo(file_name)
            entry.size = len(payload)
            archive.addfile(entry, io.BytesIO(payload))
    put("naming/样例·旅行.删掉我tar", layers.getvalue())
    innermost = zip_bytes([("照片.jpg", b"pic"), ("说明.txt", b"inner"),
                           ("原始分类/保留.txt", b"keep")])
    middle = zip_bytes([("说明.txt", b"middle"), ("内包.删掉我zip", innermost)])
    put("naming/旅行.zip", zip_bytes([("说明.txt", b"outer"), ("中层.zip", middle),
                                    ("说明 (2).txt", b"reserved")]))
    put("naming/原始.zip", zip_bytes([("原始/说明.txt", b"user"),
                                    ("同名/同名/分类.txt", b"nested"), ("内包.zip", photo)]))
    put("rar/资源.改后缀", rar5_stored("结果.txt", b"RAR5 OK\n"))
    put("rar/plain.rar", rar5_stored("plain.txt", b"RAR5 OK\n"))
    put("rar/album.rar", rar5_archive([("图片一.txt", b"one\n"), ("图片二.txt", b"two\n")]))
    put("plain/照片.zip", zip_bytes([("相册/照片/图片一.txt", b"one\n"),
                                  ("相册/照片/图片二.txt", b"two\n")]))
    put("plain/普通.txt", b"Just text.\n")
    put("conflict/新文件.zip", zip_bytes([("结果.txt", b"new\n")]))
    put("conflict/结果.txt", b"original\n")
    (root / "empty").mkdir()
    put("reject/parent.zip", zip_bytes([("../fixture-escape-sentinel.txt", b"test")]))
    link = zipfile.ZipInfo("example-link")
    link.create_system = 3
    link.external_attr = (stat.S_IFLNK | 0o777) << 16
    put("reject/link.zip", zip_bytes([(link, "fixture-only.txt")]))

    with tempfile.TemporaryDirectory(dir=root) as temp:
        tmp = Path(temp)
        run("ffmpeg", "-nostdin", "-v", "error", "-f", "lavfi", "-i",
            "testsrc2=size=640x360:rate=24", "-t", "4", "-c:v", "libx264",
            "-threads", "2", "-preset", "ultrafast", "-crf", "12",
            "-pix_fmt", "yuv420p", "-movflags", "+faststart", "clip.mp4", cwd=tmp)
        video = (tmp / "clip.mp4").read_bytes()
        if len(video) < 1048576:
            raise ValueError("视频不足 1 MiB，请检查 ffmpeg。")
        put("video/普通.mp4", video)
        put("video/演示.mp4", video + rar5_stored("内层.其他", nested))
        put("video/已经改名.rar", video + rar5_stored("内层.其他", nested))

        # The same local time just before midnight across three ZIP time
        # formats. Only DOS lacks a timezone and rounds down to even seconds.
        put("time/sample.txt", b"midnight\n")
        clock = root / "time"
        sample = clock / "sample.txt"
        stamp = datetime(2025, 12, 31, 23, 59, 59, 375000).timestamp()
        os.utime(sample, (stamp, stamp))
        with zipfile.ZipFile(clock / "dos.zip", "x") as archive:
            archive.write(sample, sample.name)
        run("zip", "-q", "unix.zip", sample.name, cwd=clock)
        run(SEVEN, "a", "ntfs.zip", sample.name, cwd=clock)
        run(SEVEN, "a", "-p2468", "-mem=AES256", "locked.zip", sample.name, cwd=clock)
        run(SEVEN, "a", "control.7z", sample.name, cwd=clock)
        put("time/control.rar", rar5_archive([(sample.name, sample.read_bytes())], stamp))
        put("time/video.mp4", video + (clock / "ntfs.zip").read_bytes())
        put("time/nested.zip", zip_bytes([("内层.zip", (clock / "dos.zip").read_bytes())]))

        # A 160 KiB payload ensures three 64 KiB volumes in each format.
        payload = random.Random(71).randbytes(160 * 1024)
        (tmp / "payload.bin").write_bytes(payload)
        run(SEVEN, "a", "-t7z", "-v64k", "-mx=0", "set.7z", "payload.bin", cwd=tmp)
        run(SEVEN, "a", "-tzip", "-v64k", "-mx=0", "set.zip", "payload.bin", cwd=tmp)
        run("zip", "-q", "-0", "-s", "64k", "standard.zip", "payload.bin", cwd=tmp)
        for i in (1, 2, 3):
            seven = (tmp / f"set.7z.{i:03}").read_bytes()
            part = (tmp / f"set.zip.{i:03}").read_bytes()
            put(f"split7/包.7z.{i:03}", seven)
            put(f"renamed/包.7z.{i:03}删除", seven)
            put(f"splitzip/包.zip.{i:03}", part)
            put(f"compact/包.zip{i:02}", part)
            put(f"short/包.zip.{i:02}", part)
            if i != 2:
                put(f"missing/包.zip.{i:03}", part)
        for ext in ("z01", "z02", "zip"):
            put("z01/包." + ext, (tmp / ("standard." + ext)).read_bytes())
        (tmp / "answer.txt").write_text("secret test\n")
        run(SEVEN, "a", "-t7z", "-p2468", "-mhe=on", "protected.7z",
            "answer.txt", cwd=tmp)
        put("password/保密.7z", (tmp / "protected.7z").read_bytes())
        run(SEVEN, "a", "-p1357", "-mem=AES256", "outer.zip", "protected.7z", cwd=tmp)
        put("password/外层.zip", (tmp / "outer.zip").read_bytes())
        hints = tmp / "hints"
        hints.mkdir()
        (hints / "正文.txt").write_bytes(b"payload")
        (hints / "解压密码：Tea 42!A.txt").write_bytes(b"label")
        run(SEVEN, "a", "-tzip", "-mem=AES256", "-pTea 42!A", "visible.zip",
            "解压密码：Tea 42!A.txt", "正文.txt", cwd=hints)
        put("hints/可见.zip", (hints / "visible.zip").read_bytes())
        (hints / "密码=inner.9").mkdir()
        (hints / "密码=inner.9" / "样例.txt").write_bytes(b"inner")
        run(SEVEN, "a", "-t7z", "-mhe=off", "-pinner.9", "inside.7z",
            "密码=inner.9", cwd=hints)
        (hints / "【解压密码：Outside9】.txt").write_bytes(b"outer")
        run(SEVEN, "a", "-tzip", "-mem=AES256", "-pOutside9", "nested.zip",
            "【解压密码：Outside9】.txt", "inside.7z", cwd=hints)
        put("hints/多层.zip", (hints / "nested.zip").read_bytes())
        put("hints/文件名【解压密码：2468】.7z", (tmp / "protected.7z").read_bytes())
        (hints / "password=obsolete.txt").write_bytes(b"old")
        run(SEVEN, "a", "-tzip", "-mem=AES256", "-p2468", "stale.zip",
            "password=obsolete.txt", cwd=hints)
        put("hints/旧提示.zip", (hints / "stale.zip").read_bytes())

        # Encrypted inner content. Only an outer note supplies the label.
        media = tmp / "media"
        media.mkdir()
        (media / "片段.MP4").write_bytes(video)
        (media / "字幕.srt").write_bytes(b"subtitle")
        (media / "忽略.txt").write_bytes(b"not a password")
        run("ffmpeg", "-nostdin", "-v", "error", "-i", "片段.MP4", "-frames:v", "1",
            "-update", "1", "海边.png", cwd=media)
        run(SEVEN, "a", "-t7z", "-pMovie 42!", "-mhe=on", "内层.7z",
            "片段.MP4", "字幕.srt", "忽略.txt", "海边.png", cwd=media)
        protected = (media / "内层.7z").read_bytes()
        put("filter/作品.zip", zip_bytes([
            ("内层.7z", protected), ("解压密码.txt", "使用说明\n解压密码：Movie 42!\n"),
            ("说明/广告.txt", b"omit"), ("海边.png", b"outer"),
            ("海边 (2).png", b"reserved"), ("原始分类/字幕.SRT", b"alt"),
            ("原始分类/海边.png", b"another"), ("原始分类/介绍.pdf", b"pdf")]))
        put("filter/仅有说明.zip", zip_bytes([("介绍.txt", b"txt")]))
        put("filter/未完成.zip", zip_bytes([("内层.7z", protected), ("封面.jpg", b"jpg"), ("介绍.txt", b"txt")]))
        put("note/资料.7z", protected)
        put("note/解压密码 Movie 42!.txt", b"")
        put("note-text/资料.7z", protected)
        put("note-text/密码说明.txt", "说明\r\n解压密码为Movie 42!\r\n".encode("gb18030"))
        # Selective extraction, nested recovery and archive-level comments.
        put("stage2/选择.zip", zip_bytes([
            ("甲/报告 [1]*?.txt", b"right"), ("甲/报告 [1]XY.txt", b"other"),
            ("乙/报告 [1]*?.txt", b"same leaf"), ("@注.txt", b"at"), ("-参数.txt", b"minus"),
            ("空目录/", b""), ("分类/内包.zip", nested)]))
        put("stage2/重名.zip", zip_bytes([("A.txt", b"one"), ("a.txt", b"two")]))
        put("stage2/三层.zip", zip_bytes([
            ("分类/第二层.zip", zip_bytes([("第三层.7z", (tmp / "protected.7z").read_bytes())])),
            ("已完成.zip", zip_bytes([("同级.txt", b"keep")]))]))
        put("stage2/识别.zip", zip_bytes([
            ("无后缀", (media / "海边.png").read_bytes()), ("视频.jpg", video),
            ("原视频.mp4", video + nested), ("伪装.jpg", nested), ("字面.srt", b"subtitle")]))
        run(SEVEN, "a", "-tzip", "-p2468", "-mem=AES256", "comment.zip",
            "answer.txt", "payload.bin", cwd=tmp)
        for label, comment in [("注释", "解压密码：2468\n----------\nPath = 假路径\nSize = 888"),
                               ("冲突", "密码=2468\n密码=1357"), ("条目", "")]:
            # Keep the file data encrypted. Edit only the comment in the
            # end record, leaving all central and local file data unchanged.
            body = (tmp / "comment.zip").read_bytes()
            encoded = comment.encode("utf8")
            if label == "条目":
                central = body.index(b"PK\x01\x02")
                length, extra = struct.unpack_from("<HH",body,central+28)
                end = central + 46 + length + extra
                field = b"password=2468"
                raw = bytearray(body)
                struct.pack_into("<H",raw,central+32,len(field))
                struct.pack_into("<I",raw,len(raw)-10,struct.unpack_from("<I",raw,len(raw)-10)[0]+len(field))
                body = bytes(raw[:end]) + field + bytes(raw[end:])
            put(f"stage2/{label}.zip",body[:-2] + struct.pack("<H",len(encoded)) + encoded)
        run(SEVEN, "a", "-t7z", "-p2468", "-mhe=on", "-mx=0", "-v64k", "secret.7z",
            "answer.txt", "payload.bin", cwd=tmp)
        for part in tmp.glob("secret.7z.*"):
            put("stage2/vol/" + part.name, part.read_bytes())
        put("stage2/三层分卷.zip", zip_bytes([("第二层.zip", zip_bytes([
            (part.name,part.read_bytes()) for part in tmp.glob("secret.7z.*")]))]))
    print(root)


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("directory", type=Path)
    args = parser.parse_args()
    create(args.directory.expanduser().absolute())
