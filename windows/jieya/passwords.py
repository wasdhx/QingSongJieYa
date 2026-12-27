"""Explicit per-archive hints and an opt-in Windows account password book."""

from __future__ import annotations

import ctypes
import json
import os
import re
import struct
from dataclasses import asdict, dataclass, field
from pathlib import Path

from .preferences import atomic_write, regular

_LABEL = re.compile(
    r"(?i)(?:解压密码|解压口令|解压码|密码|password|pwd)\s*(?:[:：=＝]|[是为]\s*[:：=＝]?)\s*(.+)|解压密码([0-9]+)|(?:解压密码|解压口令|解压码|password|pwd)\s+([^\s:：=＝].*)"
)
_BRACKETS = re.compile(r"【([^】]+)】|\[([^\]]+)]|（([^）]+)）|\(([^)]+)\)")
_NOTE = re.compile(r"(?i)(?:解压密码|解压口令|密码|密码说明|解压密码说明|password|pwd)\.txt")


def valid(value):
    return isinstance(value, str) and 0 < len(value.encode()) < 4096 and not any(ord(c) < 32 for c in value)


def one(values):
    found = {v for v in values if valid(v)}
    return found.pop() if len(found) == 1 else None


def label(text):
    text = text.strip()
    match = _LABEL.fullmatch(text)
    if match and text.casefold() != "password hint":
        yield match[match.lastindex]
    elif any(token in text for token in "【[（("):
        for block in _BRACKETS.finditer(text):
            match = _LABEL.fullmatch(block[block.lastindex].strip())
            if match:
                yield match[match.lastindex]


def named(stem, entries):
    def values():
        yield from label(stem)
        for item in entries:
            *parts, name = item.path.split("/")
            for part in parts:
                yield from label(part)
            if not item.is_dir and re.search(r"(?i)\.[^.]*?(?:zip|7z|rar|tar)(?:\.\d+)?$", name):
                continue
            yield from label(name[:-4] if name.casefold().endswith(".txt") else name)

    return one(values())


def read_note(file):
    with file.open("rb") as stream:
        data = stream.read(65537)
    if len(data) > 65536:
        return
    encodings = ["utf-16"] if data.startswith((b"\xff\xfe", b"\xfe\xff")) else ["utf-8-sig", "gb18030"]
    for encoding in encodings:
        try:
            lines = [s.strip() for s in data.decode(encoding).splitlines() if s.strip()]
            break
        except UnicodeError:
            pass
    else:
        return
    hints = [v for line in lines for v in label(line)]
    yield from hints or (lines if len(lines) == 1 and not re.search(r"\s", lines[0]) else [])


def beside(archive, check):
    first = archive.parts[0]
    prefixes = (first.name.casefold() + ".", archive.stem.casefold() + ".")
    own, general = [], []
    total = 0
    try:
        for item in first.parent.iterdir():
            check()
            name = item.name.casefold()
            specific = any(name.startswith(p) and _NOTE.fullmatch(name[len(p) :]) for p in prefixes)
            note = specific or _NOTE.fullmatch(name)
            hints = list(label(item.stem if name.endswith(".txt") else item.name))
            if not (note or hints) or item in archive.parts:
                continue
            total += 1
            if total > 32:
                return None
            if regular(item):
                if note:
                    (own if specific else general).extend(read_note(item))
                elif item.stat().st_size == 0:
                    general.extend(hints)
    except OSError:
        return None
    return one(own or general)


def zip_comment(path):
    # Only the final EOCD comment. Never read entry comments as passwords.
    try:
        with path.open("rb") as f:
            f.seek(max(0, f.seek(0, 2) - 65557))
            tail = f.read()
        pos = tail.rfind(b"PK\x05\x06")
        if (
            pos < 0
            or pos + 22 > len(tail)
            or struct.unpack_from("<H", tail, pos + 20)[0] != len(tail) - pos - 22
        ):
            return None
        comment = tail[pos + 22 :].decode("utf-8-sig")
        return one(p for line in comment.splitlines() for p in label(line))
    except (OSError, UnicodeError):
        return None


def protect(data: bytes, *, decrypt=False) -> bytes:
    if os.name != "nt":
        raise OSError("只有 Windows 账户可以使用本机密码本。")
    from ctypes import wintypes as w

    class Blob(ctypes.Structure):
        _fields_ = [("length", w.DWORD), ("value", ctypes.c_void_p)]

    buffer = ctypes.create_string_buffer(data)
    source, output = Blob(len(data), ctypes.addressof(buffer)), Blob()
    api = ctypes.WinDLL("crypt32", use_last_error=True)
    fn = api.CryptUnprotectData if decrypt else api.CryptProtectData
    fn.argtypes = [
        ctypes.POINTER(Blob),
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        ctypes.c_void_p,
        w.DWORD,
        ctypes.POINTER(Blob),
    ]
    fn.restype = w.BOOL
    if not fn(ctypes.byref(source), None, None, None, None, 1, ctypes.byref(output)):
        raise ctypes.WinError(ctypes.get_last_error())
    try:
        return ctypes.string_at(output.value, output.length)
    finally:
        release = ctypes.WinDLL("kernel32").LocalFree
        release.argtypes = [ctypes.c_void_p]
        release.restype = ctypes.c_void_p
        release(output.value)


@dataclass
class Record:
    name: str
    value: str = field(repr=False)
    favorite: bool = False
    count: int = 0
    folder: str = ""


class Book:
    def __init__(self, folder):
        self.file = folder / "book.dpapi"
        self.records: list[Record] = []
        self.error = ""
        try:
            if self.file.is_file():
                self.records = [
                    Record(**r) for r in json.loads(protect(self.file.read_bytes(), decrypt=True))
                ]
        except (ValueError, OSError, TypeError):
            self.error = "无法读取此账户的密码本。已保留原文件，本次停用保存。"

    def save(self, items):
        if self.error:
            raise OSError(self.error)
        data = json.dumps([asdict(r) for r in items], ensure_ascii=False).encode()
        atomic_write(self.file, protect(data))
        self.records = items

    def ordered(self, parents):
        roots = set(parents)
        return sorted(
            self.records,
            key=lambda r: (not (r.folder and roots == {Path(r.folder)}), not r.favorite, -r.count),
        )
