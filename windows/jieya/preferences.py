"""User-scoped preferences. Source paths and one-off secrets do not belong here."""

from __future__ import annotations

import json
import os
import re
import stat
import tempfile
from dataclasses import asdict, dataclass, fields
from pathlib import Path

VIDEO = {
    "mp4",
    "m4v",
    "mov",
    "mkv",
    "webm",
    "avi",
    "wmv",
    "asf",
    "mpg",
    "mpeg",
    "mpe",
    "m2v",
    "m1v",
    "ts",
    "mts",
    "m2ts",
    "mxf",
    "vob",
    "flv",
    "f4v",
    "3gp",
    "3g2",
    "rm",
    "rmvb",
    "ogv",
    "divx",
    "dv",
}
IMAGE = {
    "jpg",
    "jpeg",
    "jpe",
    "jfif",
    "png",
    "apng",
    "gif",
    "bmp",
    "webp",
    "heic",
    "heif",
    "avif",
    "tif",
    "tiff",
    "ico",
    "svg",
    "jxl",
    "jp2",
    "jpf",
    "jpx",
    "dng",
    "raw",
    "arw",
    "cr2",
    "cr3",
    "nef",
    "orf",
    "raf",
    "rw2",
    "srw",
}


def user_folder() -> Path:
    if os.name == "nt":
        return Path(os.environ["LOCALAPPDATA"]) / "JieYaWin"
    return Path.home() / ".config" / "jieya-win-development"


def atomic_write(path: Path, payload: bytes) -> None:
    path.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile(dir=path.parent, delete=False) as file:
        temp = Path(file.name)
        try:
            file.write(payload)
        except BaseException:
            file.close()
            temp.unlink(missing_ok=True)
            raise
    try:
        temp.replace(path)
    finally:
        temp.unlink(missing_ok=True)


def regular(path: Path) -> bool:
    info = path.lstat()
    return (
        stat.S_ISREG(info.st_mode)
        and not getattr(info, "st_file_attributes", 0) & stat.FILE_ATTRIBUTE_REPARSE_POINT
    )


def content_type(path: Path) -> str | None:
    with path.open("rb") as f:
        b = f.read(48)
    if b.startswith((b"PK\x03\x04", b"7z\xbc\xaf\x27\x1c", b"Rar!\x1a\x07")):
        return "archive"
    if b.startswith((b"\xff\xd8\xff", b"\x89PNG\r\n\x1a\n", b"GIF87a", b"GIF89a", b"II*\0", b"MM\0*", b"BM")):
        return "image"
    if b[4:8] == b"ftyp":
        if b[8:12] in (b"heic", b"heix", b"mif1", b"avif", b"avis", b"hevc", b"heis"):
            return "image"
        if b[8:12] in (
            b"isom",
            b"iso2",
            b"iso4",
            b"iso5",
            b"iso6",
            b"avc1",
            b"mp41",
            b"mp42",
            b"qt  ",
            b"M4V ",
            b"3gp4",
            b"3gp5",
            b"dash",
        ):
            return "video"
    if b.startswith(b"RIFF"):
        return {b"WEBP": "image", b"AVI ": "video"}.get(b[8:12])
    if b.startswith((b"\x1a\x45\xdf\xa3", b"FLV\x01", b"\x00\x00\x01\xba")):
        return "video"
    return None


@dataclass
class Options:
    subfolders: bool = True
    cross: bool = True
    embedded: bool = True
    nested: bool = True
    tidy: bool = True
    merge: bool = True
    filtering: bool = False
    videos: bool = True
    images: bool = True
    other: str = ""
    combine: bool = False
    recognize: bool = False
    labels: bool = True
    notes: bool = True
    comments: bool = True
    autofill: bool = True

    def extensions(self) -> set[str]:
        names = {a.removeprefix(".").casefold() for a in re.split(r"[\s,，、;；]+", self.other) if a}
        if len(self.other) > 2048 or any(not re.fullmatch(r"[\w-]{1,32}", a) for a in names):
            raise ValueError("扩展名请用逗号分隔，例如 srt, ass, pdf。")
        if self.filtering and not (self.videos or self.images or names):
            raise ValueError("请至少选择一种要保留的文件类型。")
        return names

    def matches(self, path: Path, other: set[str]) -> bool:
        ext = path.suffix[1:].casefold()
        if ext in other:
            return True
        if self.recognize:
            kind = content_type(path)
            if kind:
                return (kind == "image" and self.images) or (kind == "video" and self.videos)
        return (self.videos and ext in VIDEO) or (self.images and ext in IMAGE)

    @classmethod
    def load(cls, folder: Path) -> Options:
        try:
            values = json.loads((folder / "settings.json").read_text(encoding="utf-8"))
            settings = cls(
                **{
                    f.name: values[f.name]
                    for f in fields(cls)
                    if f.name in values and type(values[f.name]) is type(f.default)
                }
            )
            settings.extensions()
            return settings
        except (OSError, ValueError, TypeError):
            return cls()

    def save(self, folder: Path) -> None:
        self.extensions()
        atomic_write(
            folder / "settings.json", json.dumps(asdict(self), ensure_ascii=False, indent=2).encode()
        )
